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
/// Both passes run in one kernel per plane (AE#1225). A threadgroup owns a tile of the output 64 rows tall (32
/// for a CbCr plane of odd width, `LanczosKernels.Layout`). It runs the row pass for the source rows the tile
/// needs into threadgroup memory (float32, so a 10-bit plane loses nothing between the passes), then the column
/// pass from there. Luma accumulates one lane, CbCr two. No texture holds the rows between the passes, and that
/// traffic was most of the cost (`docs/measurements.md`, Lanczos for 1080p).
///
/// Each thread computes two neighbouring output samples and writes them as one texel of a two-sample view of
/// the output plane (`LanczosKernels.Layout`). Neighbours of an upscale start at the same source sample or
/// the next one, so seven reads serve both, and every sample still sums its own six products in the same
/// order, so the output is the same bit for bit. That took 25 to 31% off the GPU time on an M1 Max
/// (`docs/measurements.md`, Two samples per thread). A CbCr plane of odd width runs one sample per thread.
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
    /// The part of the picture scaled to the target, nil for all of it.
    let window: UpscaleWindow?
    private let queue: MTLCommandQueue
    private let kernels: LanczosKernels
    /// The CbCr kernel for this target width: two samples per thread, or one for an odd CbCr width.
    private let chromaKernel: LanczosKernels.Kernel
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
         targetWidth: Int, targetHeight: Int, window: UpscaleWindow? = nil, io: MetalFrameIO? = nil) throws {
        guard targetWidth % 2 == 0, targetHeight % 2 == 0 else { throw Failure("odd target size") }
        guard let lumaX = LanczosTaps(inputCount: sourceWidth, outputCount: targetWidth,
                                      start: window?.x ?? 0, span: window?.width),
              let lumaY = LanczosTaps(inputCount: sourceHeight, outputCount: targetHeight,
                                      start: window?.y ?? 0, span: window?.height)
        else {
            throw Failure("Lanczos \(sourceWidth)x\(sourceHeight)\(window.map { " window \($0)" } ?? "") -> "
                          + "\(targetWidth)x\(targetHeight) is not an upscale")
        }
        do {
            kernels = try LanczosKernels.shared(for: device)
        } catch {
            throw Failure("Lanczos kernels not built", underlying: error)
        }
        guard let io = io ?? MetalFrameIO(device: device) else { throw Failure("no Metal texture cache") }
        guard Self.fitsTile(lumaY, height: kernels.luma.layout.tileHeight) else { throw Failure("Lanczos luma rows overflow the tile") }
        guard Self.neighboursStepByOne(lumaX) else { throw Failure("Lanczos luma columns step by more than one sample") }
        // The target width is even, so luma always pairs; CbCr pairs when its own width is even.
        chromaKernel = (targetWidth / 2) % 2 == 0 ? kernels.chroma : kernels.chromaOddWidth
        lumaRows = try Self.buffer(device, lumaX)
        lumaColumns = try Self.buffer(device, lumaY)
        self.device = device
        self.queue = queue
        self.io = io
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.window = window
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

    /// The pair kernels read seven source samples for two neighbouring outputs, which holds when each output's
    /// first tap is its left neighbour's or the next one. Every upscale has that (`LanczosTaps` steps its
    /// centre by at most one sample); checked here so a change there cannot read the wrong samples.
    static func neighboursStepByOne(_ rows: LanczosTaps) -> Bool {
        (1..<max(rows.outputCount, 1)).allSatisfy { o in
            (0...1).contains(rows.taps(at: o).first - rows.taps(at: o - 1).first)
        }
    }

    /// The chroma plane is scaled on its own, so its taps carry the siting. Left-sited chroma scaled with
    /// centred taps lands half a target sample to the right at 2x.
    private func chromaTaps(for siting: ChromaSiting) throws -> (rows: MTLBuffer, columns: MTLBuffer) {
        if let taps = chromaTaps[siting] { return taps }
        let offset = siting.chromaOffset
        // A window in luma samples is half as many chroma samples, from half the origin.
        guard let x = LanczosTaps(inputCount: (sourceWidth + 1) / 2, outputCount: targetWidth / 2, offset: offset.x,
                                  start: (window?.x ?? 0) / 2, span: window.map { $0.width / 2 }),
              let y = LanczosTaps(inputCount: (sourceHeight + 1) / 2, outputCount: targetHeight / 2, offset: offset.y,
                                  start: (window?.y ?? 0) / 2, span: window.map { $0.height / 2 })
        else { throw Failure("Lanczos chroma is not an upscale") }
        guard Self.fitsTile(y, height: chromaKernel.layout.tileHeight) else { throw Failure("Lanczos chroma rows overflow the tile") }
        guard Self.neighboursStepByOne(x) else { throw Failure("Lanczos chroma columns step by more than one sample") }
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
        // The outputs as two-sample views: the same bytes at half the width, so a texel is two neighbouring
        // samples (two CbCr pairs).
        let chromaPairs = chromaKernel.layout.samples == 2
        let oy = try planeTexture(output, plane: 0, format: tenBit ? .rg16Unorm : .rg8Unorm, width: targetWidth / 2, lease)
        let oc = chromaPairs
            ? try planeTexture(output, plane: 1, format: tenBit ? .rgba16Unorm : .rgba8Unorm, width: targetWidth / 4, lease)
            : try planeTexture(output, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm, lease)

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
        plane(enc, chromaKernel, rows: chromaTaps.rows, columns: chromaTaps.columns, region: &chroma, from: ic, to: oc)
        enc.endEncoding()
        return (output, EncodedGPUWork(commandBuffer: cb, textures: lease) { status, error in
            Failure("command buffer \(status.rawValue): \(error.map { "\($0)" } ?? "no error")", underlying: error)
        })
    }

    /// One plane, both passes: one threadgroup of `layout.threads` per output tile. Whole groups, so no
    /// non-uniform threadgroup support is needed (A10X), and the kernel skips what lies outside the output.
    private func plane(_ encoder: MTLComputeCommandEncoder, _ kernel: LanczosKernels.Kernel, rows: MTLBuffer,
                       columns: MTLBuffer, region: inout LanczosRegion, from source: MTLTexture,
                       to destination: MTLTexture) {
        encoder.setComputePipelineState(kernel.pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        encoder.setBuffer(rows, offset: 0, index: 0)
        encoder.setBuffer(columns, offset: 0, index: 1)
        encoder.setBytes(&region, length: MemoryLayout<LanczosRegion>.size, index: 2)
        let tileWidth = kernel.layout.columns, tileHeight = kernel.layout.tileHeight
        encoder.dispatchThreadgroups(
            MTLSize(width: (Int(region.outWidth) + tileWidth - 1) / tileWidth,
                    height: (Int(region.outHeight) + tileHeight - 1) / tileHeight, depth: 1),
            threadsPerThreadgroup: kernel.layout.threads)
    }

    private func planeTexture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat, width: Int? = nil,
                              _ lease: MetalTextureLease) throws -> MTLTexture {
        try io.requireTexture(buffer, plane: plane, format: format, width: width, in: lease) { Failure($0) }
    }

    private func makeOutput(format: OSType) throws -> CVPixelBuffer {
        try MetalFrameIO.makePooledOutput(
            pools: &outputPools, width: targetWidth, height: targetHeight, format: format) { Failure($0) }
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

/// The three kernels (luma, CbCr, CbCr of odd width), compiled once per process and device.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class LanczosKernels: @unchecked Sendable {
    /// One kernel ready to dispatch: its pipeline and its threadgroup.
    struct Kernel {
        let pipeline: MTLComputePipelineState
        let layout: Layout
    }

    let luma: Kernel
    let chroma: Kernel
    let chromaOddWidth: Kernel

    /// One kernel's threadgroup: `texels` threads across, each writing one output texel of `samples`
    /// neighbouring samples, and `threadRows` rows of threads, for a tile of `tileHeight` output rows. The tile
    /// holds `tileHeight + 6` rows of `texels` row-pass results of `tileTexelBytes` each. The shader source is
    /// built from these values.
    struct Layout {
        let texels: Int
        let samples: Int
        let threadRows: Int
        let tileHeight: Int
        let tileTexelBytes: Int
        /// Output samples across one tile.
        var columns: Int { texels * samples }
        var threads: MTLSize { MTLSize(width: texels, height: threadRows, depth: 1) }
        var tileBytes: Int { (tileHeight + 6) * texels * tileTexelBytes }
    }

    /// Measured on an M1 Max (`docs/measurements.md`, Two samples per thread): 16 x 16 threads for luma and
    /// 8 x 32 for CbCr, 64 rows, were the fastest shapes; both tiles take 8,960 bytes. The one-sample CbCr kernel
    /// was 5 to 13% faster at 32 rows than at 64 (9,728 bytes). Every tile fits the 16 KB of threadgroup memory
    /// of A8 and A10X GPUs (Apple TV HD, Apple TV 4K 1st generation), so no GPU needs another shape.
    static let lumaLayout = Layout(texels: 16, samples: 2, threadRows: 16, tileHeight: 64, tileTexelBytes: 8)
    static let chromaLayout = Layout(texels: 8, samples: 2, threadRows: 32, tileHeight: 64, tileTexelBytes: 16)
    static let chromaOddWidthLayout = Layout(texels: 32, samples: 1, threadRows: 8, tileHeight: 32, tileTexelBytes: 8)
    static let layouts = [lumaLayout, chromaLayout, chromaOddWidthLayout]

    private static let cache = MetalPipelineCache<LanczosKernels>()

    private init(luma: Kernel, chroma: Kernel, chromaOddWidth: Kernel) {
        self.luma = luma
        self.chroma = chroma
        self.chromaOddWidth = chromaOddWidth
    }

    static func shared(for device: MTLDevice) throws -> LanczosKernels {
        try cache.resolve(device: device) {
            let source = LanczosShaderSource.source(luma: lumaLayout, chroma: chromaLayout,
                                                    chromaOddWidth: chromaOddWidthLayout)
            let library = try device.makeLibrary(source: source, options: nil)
            let names = ["lanczosLuma", "lanczosChroma", "lanczosChromaOddWidth"]
            var kernels: [Kernel] = []
            for (name, layout) in zip(names, layouts) {
                guard let function = library.makeFunction(name: name) else {
                    throw LanczosPlaneScaler.Failure("Lanczos kernel \(name) missing")
                }
                let pipeline = try device.makeComputePipelineState(function: function)
                let needed = layout.texels * layout.threadRows
                guard pipeline.maxTotalThreadsPerThreadgroup >= needed else {
                    throw LanczosPlaneScaler.Failure("\(name) takes fewer than \(needed) threads per group")
                }
                guard pipeline.staticThreadgroupMemoryLength <= device.maxThreadgroupMemoryLength else {
                    throw LanczosPlaneScaler.Failure("\(name) needs \(pipeline.staticThreadgroupMemoryLength) bytes of threadgroup memory, the GPU has \(device.maxThreadgroupMemoryLength)")
                }
                kernels.append(Kernel(pipeline: pipeline, layout: layout))
            }
            return LanczosKernels(luma: kernels[0], chroma: kernels[1], chromaOddWidth: kernels[2])
        }
    }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
enum LanczosShaderSource {
    static func source(luma: LanczosKernels.Layout, chroma: LanczosKernels.Layout,
                       chromaOddWidth: LanczosKernels.Layout) -> String { """
    #include <metal_stdlib>
    using namespace metal;

    // LanczosTaps: the first source index as a float, six weights, one pad.
    struct LanczosTap { float first; float w[6]; float pad; };
    struct LanczosRegion { uint originX; uint originY; uint width; uint height; float codeScale; float maxCode;
                           uint rowsHeight; uint outWidth; uint outHeight; };

    // One lane per channel the plane has: float for luma, float2 for CbCr. Two samples of a plane side by side
    // are one texel of the output's two-sample view: float2 for luma, float4 for CbCr.
    template <typename T> inline T channels(float4 v);
    template <> inline float channels<float>(float4 v) { return v.x; }
    template <> inline float2 channels<float2>(float4 v) { return v.xy; }
    inline float4 widen(float v) { return float4(v, 0, 0, 0); }
    inline float4 widen(float2 v) { return float4(v, 0, 0); }
    inline float4 widen(float4 v) { return v; }
    inline float2 join(float a, float b) { return float2(a, b); }
    inline float4 join(float2 a, float2 b) { return float4(a, b); }

    // Both passes of one plane for a (2 * PW) x TH output tile (TH from LanczosKernels.Layout), PW x PY
    // threads, each thread two neighbouring
    // output samples (a pair) written as one texel of the two-sample view. The row pass runs along the picture
    // region's rows (edges replicated) for the rows the tile's column taps reach, into threadgroup memory;
    // the column pass reads them from there and rounds to the plane's codes. Row r of the row pass is source
    // row min(r, height - 1), with r clamped to [0, rowsHeight - 1], so a clipped chroma plane repeats its last
    // row. The ringing is clamped to the code range only, so video-range footroom and headroom pass as they
    // came. For an upscale the column taps of TH outputs reach at most TH + 6 rows (LanczosPlaneScaler.fitsTile),
    // and the second sample of a pair starts at the first one's first tap or the next
    // (LanczosPlaneScaler.neighboursStepByOne), so seven reads serve both. Each sample sums its own six products
    // in tap order. outWidth is even, so every pair is whole.
    template <typename T, typename P, int PW, int PY, int TH>
    inline void lanczosPairs(constant LanczosTap *rowTaps, constant LanczosTap *colTaps, constant LanczosRegion &r,
                             texture2d<float, access::read> src, texture2d<float, access::write> dst,
                             threadgroup P *tile, uint2 tid, uint2 tg) {
        int y0 = int(tg.y) * TH;
        if (y0 >= int(r.outHeight)) { return; }
        int yEnd = min(y0 + TH, int(r.outHeight)) - 1;
        int tFirst = int(colTaps[y0].first);
        int nRows = int(colTaps[yEnd].first) + 6 - tFirst;
        int p = int(tg.x) * PW + int(tid.x);
        int x = 2 * p;
        int lastX = int(r.width) - 1;
        int lastRow = int(r.rowsHeight) - 1;
        if (x < int(r.outWidth)) {
            int first = int(rowTaps[x].first);
            bool step = int(rowTaps[x + 1].first) != first;
            float wa[6], wb[6];
            for (int k = 0; k < 6; k++) { wa[k] = rowTaps[x].w[k]; wb[k] = rowTaps[x + 1].w[k]; }
            for (int j = int(tid.y); j < nRows; j += PY) {
                uint row = uint(clamp(tFirst + j, 0, lastRow));
                uint y = r.originY + min(row, r.height - 1);
                T s[7];
                for (int k = 0; k < 7; k++) {
                    s[k] = channels<T>(src.read(uint2(r.originX + uint(clamp(first + k, 0, lastX)), y)));
                }
                T a = T(0.0), b = T(0.0);
                for (int k = 0; k < 6; k++) { a += wa[k] * s[k]; }
                for (int k = 0; k < 6; k++) { b += wb[k] * (step ? s[k + 1] : s[k]); }
                tile[j * PW + int(tid.x)] = join(a, b);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (x >= int(r.outWidth)) { return; }
        for (int oy = y0 + int(tid.y); oy <= yEnd; oy += PY) {
            constant LanczosTap &t = colTaps[oy];
            int base = int(t.first) - tFirst;
            P acc = P(0.0);
            for (int k = 0; k < 6; k++) { acc += t.w[k] * tile[(base + k) * PW + int(tid.x)]; }
            dst.write(widen(clamp(rint(acc * r.codeScale), 0.0, r.maxCode) / r.codeScale), uint2(p, oy));
        }
    }

    // The same with one output sample per thread, for a CbCr plane of odd width: a TW x TH tile, TW x TY threads.
    template <typename T, int TW, int TY, int TH>
    inline void lanczosSingles(constant LanczosTap *rowTaps, constant LanczosTap *colTaps, constant LanczosRegion &r,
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
        threadgroup float2 tile[(\(luma.tileHeight) + 6) * \(luma.texels)];
        lanczosPairs<float, float2, \(luma.texels), \(luma.threadRows), \(luma.tileHeight)>(rowTaps, colTaps, r, src, dst, tile,
                                                                                     tid, tg);
    }

    kernel void lanczosChroma(constant LanczosTap *rowTaps [[buffer(0)]], constant LanczosTap *colTaps [[buffer(1)]],
                              constant LanczosRegion &r [[buffer(2)]],
                              texture2d<float, access::read> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              uint2 tid [[thread_position_in_threadgroup]], uint2 tg [[threadgroup_position_in_grid]]) {
        threadgroup float4 tile[(\(chroma.tileHeight) + 6) * \(chroma.texels)];
        lanczosPairs<float2, float4, \(chroma.texels), \(chroma.threadRows), \(chroma.tileHeight)>(rowTaps, colTaps, r, src, dst,
                                                                                            tile, tid, tg);
    }

    kernel void lanczosChromaOddWidth(constant LanczosTap *rowTaps [[buffer(0)]],
                                      constant LanczosTap *colTaps [[buffer(1)]], constant LanczosRegion &r [[buffer(2)]],
                                      texture2d<float, access::read> src [[texture(0)]],
                                      texture2d<float, access::write> dst [[texture(1)]],
                                      uint2 tid [[thread_position_in_threadgroup]],
                                      uint2 tg [[threadgroup_position_in_grid]]) {
        threadgroup float2 tile[(\(chromaOddWidth.tileHeight) + 6) * \(chromaOddWidth.texels)];
        lanczosSingles<float2, \(chromaOddWidth.texels), \(chromaOddWidth.threadRows), \(chromaOddWidth.tileHeight)>(
            rowTaps, colTaps, r, src, dst, tile, tid, tg);
    }
    """ }
}
#endif
