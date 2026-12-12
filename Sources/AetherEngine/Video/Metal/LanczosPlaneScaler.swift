#if !targetEnvironment(simulator)
import CoreVideo
import Foundation
import Metal

/// `UpscaleScaler.lanczos`: Lanczos-3 on the luma and chroma planes of a 4:2:0 frame (8 or 10-bit, video
/// or full range), with no RGB round trip and no colour arithmetic, so the matrix and the range do not
/// matter. Each plane is separable, along the rows and then along the columns, where the samples are
/// rounded to the plane's codes. Six taps per pass and sample (`LanczosTaps`), so 1080p to 2160p reads 12
/// source samples per output sample instead of the 36 of a 2D kernel.
///
/// Both passes run in one kernel per plane (AE#1225). A threadgroup owns a 32 x 64 tile of the output (32 x
/// 32 on a GPU with 16 KB of threadgroup memory, `LanczosKernels.tileHeight`). It runs the row pass for the
/// source rows the tile needs into threadgroup memory (float32, so a 10-bit plane loses nothing between the
/// passes), then the column pass from there. Luma accumulates one lane, CbCr two. No texture holds the rows
/// between the passes, and that traffic was most of the cost (`docs/measurements.md`, Lanczos for 1080p).
///
/// Measured against an Apple TV's own scaling, which is bilinear on both playback paths (A15, tvOS 27.2),
/// over 13 Netflix and SVT scenes brought from 4K to 1080p and back: VMAF NEG 94.0 against 85.5, with
/// MetalFX spatial at 92.1. On that A15 the two-pass kernels read about 8 ms of GPU per frame in playback at
/// 24 fps. The fused kernels have not been timed there yet.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class LanczosPlaneScaler {

    struct Failure: GPUStageFailure, CustomStringConvertible {
        let description: String
        let underlying: Error?
        init(_ description: String, underlying: Error? = nil) {
            self.description = description
            self.underlying = underlying
        }
    }

    let sourceWidth: Int
    let sourceHeight: Int
    let targetWidth: Int
    let targetHeight: Int
    private let queue: MTLCommandQueue
    private let kernels: LanczosKernels
    private let io: MetalFrameIO
    private let device: MTLDevice
    private let lumaColumns: MTLBuffer
    private let lumaRows: MTLBuffer
    /// The chroma taps per siting (`ChromaSiting`), built the first time a frame carries it.
    private var chromaTaps: [ChromaSiting: (rows: MTLBuffer, columns: MTLBuffer)] = [:]
    private var outputPools: [OSType: CVPixelBufferPool] = [:]

    static let supportedFormats = FrameChain.supportedFormats

    private static func isTenBit(_ format: OSType) -> Bool {
        format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    }

    init(device: MTLDevice, queue: MTLCommandQueue, sourceWidth: Int, sourceHeight: Int,
         targetWidth: Int, targetHeight: Int, io: MetalFrameIO? = nil, tileHeight: Int? = nil) throws {
        guard targetWidth % 2 == 0, targetHeight % 2 == 0 else { throw Failure("odd target size") }
        guard let lumaX = LanczosTaps(inputCount: sourceWidth, outputCount: targetWidth),
              let lumaY = LanczosTaps(inputCount: sourceHeight, outputCount: targetHeight)
        else { throw Failure("Lanczos \(sourceWidth)x\(sourceHeight) -> \(targetWidth)x\(targetHeight) is not an upscale") }
        do {
            kernels = try LanczosKernels.shared(for: device, tileHeight: tileHeight)
        } catch {
            throw Failure("Lanczos kernels not built", underlying: error)
        }
        guard let io = io ?? MetalFrameIO(device: device) else { throw Failure("no Metal texture cache") }
        guard Self.fitsTile(lumaY, height: kernels.tileHeight) else { throw Failure("Lanczos luma rows overflow the tile") }
        lumaRows = try Self.buffer(device, lumaX)
        lumaColumns = try Self.buffer(device, lumaY)
        self.device = device
        self.queue = queue
        self.io = io
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        _ = try chromaTaps(for: .left)
    }

    private static func buffer(_ device: MTLDevice, _ taps: LanczosTaps) throws -> MTLBuffer {
        guard let b = taps.table.withUnsafeBytes({
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }) else { throw Failure("tap buffer not allocated") }
        return b
    }

    /// The kernel holds `height + 6` rows of the row pass per tile. That is enough for every upscale, which
    /// `LanczosTaps` already insists on; checked here so a change there cannot write past the tile.
    static func fitsTile(_ columns: LanczosTaps, height: Int) -> Bool {
        stride(from: 0, to: columns.outputCount, by: height).allSatisfy { y0 in
            let yEnd = min(y0 + height, columns.outputCount) - 1
            return columns.taps(at: yEnd).first - columns.taps(at: y0).first <= height
        }
    }

    /// The chroma plane is scaled on its own, so its taps carry the siting. Left-sited chroma scaled with
    /// centred taps lands half a target sample to the right at 2x.
    private func chromaTaps(for siting: ChromaSiting) throws -> (rows: MTLBuffer, columns: MTLBuffer) {
        if let taps = chromaTaps[siting] { return taps }
        let offset = siting.chromaOffset
        guard let x = LanczosTaps(inputCount: (sourceWidth + 1) / 2, outputCount: targetWidth / 2, offset: offset.x),
              let y = LanczosTaps(inputCount: (sourceHeight + 1) / 2, outputCount: targetHeight / 2, offset: offset.y)
        else { throw Failure("Lanczos chroma is not an upscale") }
        guard Self.fitsTile(y, height: kernels.tileHeight) else { throw Failure("Lanczos chroma rows overflow the tile") }
        let taps = (rows: try Self.buffer(device, x), columns: try Self.buffer(device, y))
        chromaTaps[siting] = taps
        return taps
    }

    /// One frame's work, encoded and not committed: the output buffer (input's format unless `outputFormat`
    /// names another of the same depth, target size, no attachments yet) holds the picture once it completed.
    /// `picture` is the region of `input` to scale. The kernels copy codes, so writing 420v from 420f planes
    /// only changes the label, which is how the ML output gets the decoder's format back without a copy.
    func encode(_ input: CVPixelBuffer, picture: FrameUpscaler.PictureRegion, outputFormat: OSType? = nil) throws
        -> (output: CVPixelBuffer, work: EncodedGPUWork) {
        // Only on the encoding thread; a texture an earlier frame still uses stays alive in its lease.
        io.flush()
        let format = CVPixelBufferGetPixelFormatType(input)
        guard Self.supportedFormats.contains(format) else { throw Failure("pixel format \(format) not supported") }
        guard picture.width == sourceWidth, picture.height == sourceHeight else {
            throw Failure("picture \(picture.width)x\(picture.height) is not the scaler's \(sourceWidth)x\(sourceHeight)")
        }
        let tenBit = Self.isTenBit(format)
        let outFormat = outputFormat ?? format
        guard Self.supportedFormats.contains(outFormat), Self.isTenBit(outFormat) == tenBit else {
            throw Failure("output format \(outFormat) does not match the input's depth")
        }
        let chromaTaps = try chromaTaps(for: ChromaSiting.of(input))
        let output = try makeOutput(format: outFormat)
        let lease = io.lease()
        let iy = try planeTexture(input, plane: 0, format: tenBit ? .r16Unorm : .r8Unorm, lease)
        let ic = try planeTexture(input, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm, lease)
        let oy = try planeTexture(output, plane: 0, format: tenBit ? .r16Unorm : .r8Unorm, lease)
        let oc = try planeTexture(output, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm, lease)

        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw Failure("no command buffer")
        }
        // 10-bit planes hold the code in the high bits of 16, so a unorm16 sample is code * 64 / 65535.
        let codeScale: Float = tenBit ? 65535.0 / 64.0 : 255
        let maxCode: Float = tenBit ? 1023 : 255
        let chromaW = min((picture.width + 1) / 2, ic.width - picture.x / 2)
        let chromaH = min((picture.height + 1) / 2, ic.height - picture.y / 2)
        // rowsHeight: the rows the column taps index (the source's, for chroma rounded up), which a clipped
        // chroma plane fills by repeating its last row.
        var luma = LanczosRegion(originX: UInt32(picture.x), originY: UInt32(picture.y), width: UInt32(picture.width),
                                 height: UInt32(picture.height), codeScale: codeScale, maxCode: maxCode,
                                 rowsHeight: UInt32(sourceHeight), outWidth: UInt32(targetWidth),
                                 outHeight: UInt32(targetHeight))
        var chroma = LanczosRegion(originX: UInt32(picture.x / 2), originY: UInt32(picture.y / 2), width: UInt32(chromaW),
                                   height: UInt32(chromaH), codeScale: codeScale, maxCode: maxCode,
                                   rowsHeight: UInt32((sourceHeight + 1) / 2), outWidth: UInt32(targetWidth / 2),
                                   outHeight: UInt32(targetHeight / 2))
        plane(enc, kernels.luma, rows: lumaRows, columns: lumaColumns, region: &luma, from: iy, to: oy)
        plane(enc, kernels.chroma, rows: chromaTaps.rows, columns: chromaTaps.columns, region: &chroma, from: ic, to: oc)
        enc.endEncoding()
        return (output, EncodedGPUWork(commandBuffer: cb, textures: lease) { status, error in
            Failure("command buffer \(status.rawValue): \(error.map { "\($0)" } ?? "no error")", underlying: error)
        })
    }

    /// One plane, both passes: one threadgroup of `LanczosKernels.threads` per output tile. Whole groups, so
    /// no non-uniform threadgroup support is needed (A10X), and the kernel skips what lies outside the output.
    private func plane(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, rows: MTLBuffer,
                       columns: MTLBuffer, region: inout LanczosRegion, from source: MTLTexture, to destination: MTLTexture) {
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        encoder.setBuffer(rows, offset: 0, index: 0)
        encoder.setBuffer(columns, offset: 0, index: 1)
        encoder.setBytes(&region, length: MemoryLayout<LanczosRegion>.size, index: 2)
        let tileWidth = LanczosKernels.tileWidth, tileHeight = kernels.tileHeight
        encoder.dispatchThreadgroups(
            MTLSize(width: (Int(region.outWidth) + tileWidth - 1) / tileWidth,
                    height: (Int(region.outHeight) + tileHeight - 1) / tileHeight, depth: 1),
            threadsPerThreadgroup: LanczosKernels.threads)
    }

    private func planeTexture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat,
                              _ lease: MetalTextureLease) throws -> MTLTexture {
        guard let texture = io.texture(buffer, plane: plane, format: format, in: lease)
        else { throw Failure("no Metal texture for plane \(plane)") }
        return texture
    }

    private func makeOutput(format: OSType) throws -> CVPixelBuffer {
        if outputPools[format] == nil {
            outputPools[format] = try makePool(width: targetWidth, height: targetHeight, format: format)
        }
        return try pooledBuffer(outputPools[format]!)
    }
}

/// Layout matches `LanczosRegion` in `LanczosShaderSource`: the picture's region in the source plane, the
/// plane's code scale for the final rounding, the height of the row pass and the output plane's size.
struct LanczosRegion {
    var originX: UInt32
    var originY: UInt32
    var width: UInt32
    var height: UInt32
    var codeScale: Float
    var maxCode: Float
    var rowsHeight: UInt32
    var outWidth: UInt32
    var outHeight: UInt32
}

/// The two kernels (luma, CbCr), compiled once per process, device and tile height.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class LanczosKernels: @unchecked Sendable {
    let luma: MTLComputePipelineState
    let chroma: MTLComputePipelineState
    /// Output rows per tile. The CbCr kernel holds `(tileHeight + 6) * tileWidth` float2 rows, 17,920 bytes at
    /// 64. A8 and A10X GPUs (Apple TV HD, Apple TV 4K 1st generation) have 16 KB of threadgroup memory, so
    /// they take 32 (9,728 bytes). The output is the same either way.
    let tileHeight: Int

    /// Output columns per tile, and the threads of one group. The shader source is built from these values.
    static let tileWidth = 32
    static let threads = MTLSize(width: tileWidth, height: 8, depth: 1)

    private static let caches = [64: MetalPipelineCache<LanczosKernels>(), 32: MetalPipelineCache<LanczosKernels>()]

    private init(luma: MTLComputePipelineState, chroma: MTLComputePipelineState, tileHeight: Int) {
        self.luma = luma
        self.chroma = chroma
        self.tileHeight = tileHeight
    }

    /// The tallest tile whose CbCr rows fit the device's threadgroup memory.
    static func tileHeight(for device: MTLDevice) -> Int {
        (64 + 6) * tileWidth * MemoryLayout<SIMD2<Float>>.size <= device.maxThreadgroupMemoryLength ? 64 : 32
    }

    /// `tileHeight` overrides the device's pick (tests run the 16 KB tile on a Mac).
    static func shared(for device: MTLDevice, tileHeight: Int? = nil) throws -> LanczosKernels {
        let height = tileHeight ?? Self.tileHeight(for: device)
        guard let cache = caches[height] else { throw LanczosPlaneScaler.Failure("no Lanczos tile height \(height)") }
        return try cache.resolve(device: device) {
            let source = LanczosShaderSource.source(tileWidth: tileWidth, tileHeight: height,
                                                    threadRows: threads.height)
            let library = try device.makeLibrary(source: source, options: nil)
            guard let luma = library.makeFunction(name: "lanczosLuma"),
                  let chroma = library.makeFunction(name: "lanczosChroma")
            else { throw LanczosPlaneScaler.Failure("Lanczos kernels missing") }
            let pipelines = (try device.makeComputePipelineState(function: luma),
                             try device.makeComputePipelineState(function: chroma))
            let needed = threads.width * threads.height
            guard pipelines.0.maxTotalThreadsPerThreadgroup >= needed, pipelines.1.maxTotalThreadsPerThreadgroup >= needed
            else { throw LanczosPlaneScaler.Failure("Lanczos kernels take fewer than \(needed) threads per group") }
            let memory = max(pipelines.0.staticThreadgroupMemoryLength, pipelines.1.staticThreadgroupMemoryLength)
            guard memory <= device.maxThreadgroupMemoryLength else {
                throw LanczosPlaneScaler.Failure("Lanczos kernels need \(memory) bytes of threadgroup memory, the GPU has \(device.maxThreadgroupMemoryLength)")
            }
            return LanczosKernels(luma: pipelines.0, chroma: pipelines.1, tileHeight: height)
        }
    }
}

enum LanczosShaderSource {
    static func source(tileWidth: Int, tileHeight: Int, threadRows: Int) -> String { """
    #include <metal_stdlib>
    using namespace metal;

    // LanczosTaps: the first source index as a float, six weights, one pad.
    struct LanczosTap { float first; float w[6]; float pad; };
    struct LanczosRegion { uint originX; uint originY; uint width; uint height; float codeScale; float maxCode;
                           uint rowsHeight; uint outWidth; uint outHeight; };

    // The output tile of one threadgroup (TW x TH) and its threads (TW x TY), from LanczosKernels.
    constant int TW = \(tileWidth);
    constant int TH = \(tileHeight);
    constant int TY = \(threadRows);

    // One lane per channel the plane has: float for luma, float2 for CbCr.
    template <typename T> inline T channels(float4 v);
    template <> inline float channels<float>(float4 v) { return v.x; }
    template <> inline float2 channels<float2>(float4 v) { return v.xy; }
    inline float4 widen(float v) { return float4(v, 0, 0, 0); }
    inline float4 widen(float2 v) { return float4(v, 0, 0); }

    // Both passes of one plane for a TW x TH output tile. The row pass runs along the picture region's rows
    // (edges replicated) for the rows the tile's column taps reach, into threadgroup memory; the column pass
    // reads them from there and rounds to the plane's codes. Row r of the row pass is source row
    // min(r, height - 1), with r clamped to [0, rowsHeight - 1], so a clipped chroma plane repeats its last row. The
    // ringing is clamped to the code range only, so video-range footroom and headroom pass as they came.
    // For an upscale the column taps of TH outputs reach at most TH + 6 rows (LanczosPlaneScaler.fitsTile).
    template <typename T>
    inline void lanczosPlane(constant LanczosTap *rowTaps, constant LanczosTap *colTaps, constant LanczosRegion &r,
                             texture2d<float, access::read> src, texture2d<float, access::write> dst,
                             threadgroup T *tile, uint2 tid, uint2 tg) {
        int y0 = int(tg.y) * TH;
        if (y0 >= int(r.outHeight)) { return; }
        int yEnd = min(y0 + TH, int(r.outHeight)) - 1;
        int tFirst = int(colTaps[y0].first);
        int nRows = int(colTaps[yEnd].first) + 6 - tFirst;
        int x = int(tg.x) * TW + int(tid.x);
        int lastX = int(r.width) - 1;
        int lastRow = int(r.rowsHeight) - 1;
        if (x < int(r.outWidth)) {
            constant LanczosTap &t = rowTaps[x];
            int first = int(t.first);
            for (int j = int(tid.y); j < nRows; j += TY) {
                uint row = uint(clamp(tFirst + j, 0, lastRow));
                uint y = r.originY + min(row, r.height - 1);
                T acc = T(0.0);
                for (int k = 0; k < 6; k++) {
                    acc += t.w[k] * channels<T>(src.read(uint2(r.originX + uint(clamp(first + k, 0, lastX)), y)));
                }
                tile[j * TW + int(tid.x)] = acc;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (x >= int(r.outWidth)) { return; }
        for (int oy = y0 + int(tid.y); oy <= yEnd; oy += TY) {
            constant LanczosTap &t = colTaps[oy];
            int base = int(t.first) - tFirst;
            T acc = T(0.0);
            for (int k = 0; k < 6; k++) { acc += t.w[k] * tile[(base + k) * TW + int(tid.x)]; }
            dst.write(widen(clamp(rint(acc * r.codeScale), 0.0, r.maxCode) / r.codeScale), uint2(x, oy));
        }
    }

    kernel void lanczosLuma(constant LanczosTap *rowTaps [[buffer(0)]], constant LanczosTap *colTaps [[buffer(1)]],
                            constant LanczosRegion &r [[buffer(2)]],
                            texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            uint2 tid [[thread_position_in_threadgroup]], uint2 tg [[threadgroup_position_in_grid]]) {
        threadgroup float tile[(TH + 6) * TW];
        lanczosPlane<float>(rowTaps, colTaps, r, src, dst, tile, tid, tg);
    }

    kernel void lanczosChroma(constant LanczosTap *rowTaps [[buffer(0)]], constant LanczosTap *colTaps [[buffer(1)]],
                              constant LanczosRegion &r [[buffer(2)]],
                              texture2d<float, access::read> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              uint2 tid [[thread_position_in_threadgroup]], uint2 tg [[threadgroup_position_in_grid]]) {
        threadgroup float2 tile[(TH + 6) * TW];
        lanczosPlane<float2>(rowTaps, colTaps, r, src, dst, tile, tid, tg);
    }
    """ }
}
#endif
