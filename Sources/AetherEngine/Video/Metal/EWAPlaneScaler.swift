// Copyright (c) 2026 Michael Connelly
//
// EWA Lanczos for AetherEngine (`EWATaps`, `EWAPlaneScaler`).
//
// The filters, their parameters and the polar sampling are libplacebo's (src/filters.c,
// src/shaders/sampling.c, src/shaders/colorspace.c; LGPL-2.1-or-later; checked against libplacebo
// 7.387.0 and its history at 7454763c). They are written here from the published math, not copied.
// Credit for them goes to:
//
// - Niklas Haas (haasn) and the libplacebo contributors: the EWA filters, the exact radius and
//   cutoff, the polar sampler and its anti-ringing, the sigmoid stage.
// - Kacper Michajłow: the reproducible blur values of ewa_lanczossharp and ewa_lanczos4sharpest.
// - Bin Jin: the fixes to polar anti-ringing (no negative weights from the table, the safe range).
// - Nicolas Robidoux: the method behind the sharpened blur value, developed for ImageMagick.
// - ImageMagick's documentation: the sigmoidization method and its center and slope.

#if !targetEnvironment(simulator)
import CoreVideo
import Foundation
import Metal

/// `LoadOptions.ewaLanczos`: libplacebo's EWA Lanczos (`EWATaps`) on the luma and chroma planes of a
/// 4:2:0 frame (8 or 10-bit, video or full range). The contract is `LanczosPlaneScaler`'s: no RGB round
/// trip, the picture region only, the chroma siting from the frame, output rounded to the plane's codes
/// and clamped to the code range only.
///
/// One kernel per plane, one pass. A threadgroup reads the source samples it needs into threadgroup
/// memory once (one lane for luma, two for CbCr), and its threads read their taps from there. There are
/// two kernels.
///
/// - **Repeating ratio**, an axis whose positions repeat every 4 outputs or fewer (2x, 3x, 4/3, 3/2, so
///   1920x1080 and 1920x800 to a 4K display). The kernel is generated for the plan, with every tap's
///   weight and offset written into its source, and one thread computes one repeat (a 2x2 quad at 2x).
///   Where a repeat is two outputs wide, the thread writes each row's two samples as one texel of a
///   two-sample view of the plane. The source is read the same way, four luma samples or two CbCr samples
///   per texel, where its width allows (`EWAPeriodicPlan.sourceLanes`). Compiled once per plan and cached
///   for the process.
/// - **Any other ratio** (cropped rips such as 1916x1036, other display sizes). One thread per output.
///   The weights come from a table of the kernel over the squared distance, with linear interpolation,
///   and are normalized by their sum per output, as libplacebo does with its own table. It costs about
///   ten times the repeating kernel, so a target a few samples off a repeating ratio
///   (`EWATaps.snappedSize`) takes the repeating kernel instead, centered, with a black border.
///
/// Both kernels dispatch whole threadgroups, and so does the border fill (through `MetalFrameIO`), so no
/// non-uniform threadgroup support is needed (A10X). A repeating plan whose source tile does not fit the
/// device's threadgroup memory (16 KB on A8 and A10X) runs the any-ratio kernel instead, which holds at most
/// 12 KB (`EWAShaderSource.generalMemory`). Playback never builds this on those GPUs all the same: on an A10X
/// it hung the GPU (`FrameUpscaler.runsEWA`).
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class EWAPlaneScaler {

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
    let settings: EWALanczosSettings
    /// Where the scaled picture sits in the output: all of it, or a snapped size centered (even offsets).
    let picture: (x: Int, y: Int, width: Int, height: Int)
    private let taps: EWATaps
    private let queue: MTLCommandQueue
    private let io: MetalFrameIO
    private let device: MTLDevice
    /// The threadgroup memory a kernel may take: the device's, or less for a test.
    private let memoryLimit: Int
    private let luma: EWAPlanePass
    /// The luma pass that reads one sample per texel, for a picture region the wide view does not line up
    /// with. Built the first time a frame has one.
    private var narrowLuma: EWAPlanePass?
    /// Fills the border around a snapped picture; nil when the picture fills the output.
    private let border: MTLComputePipelineState?
    /// The chroma pass per siting (`ChromaSiting`), built the first time a frame carries it.
    private var chroma: [ChromaSiting: EWAPlanePass] = [:]
    /// As `narrowLuma`, per siting.
    private var narrowChroma: [ChromaSiting: EWAPlanePass] = [:]
    private var outputPools: [OSType: CVPixelBufferPool] = [:]

    static let supportedFormats = FrameChain.supportedFormats

    /// Whether a repeat two outputs wide writes its two samples as one texel (`EWAPlanePass.paired`).
    private let pairedWrites: Bool
    /// Whether the source is read several samples per texel (`EWAPlanePass.sourceLanes`).
    private let wideReads: Bool

    /// `threadgroupMemory` overrides the device's limit (tests run the 16 KB limit on a Mac).
    /// `pairedWrites` false writes one sample per texel everywhere, and `wideReads` false reads one, for the
    /// tests that compare the two.
    init(device: MTLDevice, queue: MTLCommandQueue, sourceWidth: Int, sourceHeight: Int,
         targetWidth: Int, targetHeight: Int, settings: EWALanczosSettings, io: MetalFrameIO? = nil,
         threadgroupMemory: Int? = nil, pairedWrites: Bool = true, wideReads: Bool = true) throws {
        guard targetWidth % 2 == 0, targetHeight % 2 == 0 else { throw Failure("odd target size") }
        guard sourceWidth > 0, sourceHeight > 0, targetWidth >= sourceWidth, targetHeight >= sourceHeight else {
            throw Failure("EWA \(sourceWidth)x\(sourceHeight) -> \(targetWidth)x\(targetHeight) is not an upscale")
        }
        guard let io = io ?? MetalFrameIO(device: device) else { throw Failure("no Metal texture cache") }
        self.device = device
        self.queue = queue
        self.io = io
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.settings = settings
        self.pairedWrites = pairedWrites
        self.wideReads = wideReads
        memoryLimit = min(threadgroupMemory ?? device.maxThreadgroupMemoryLength, device.maxThreadgroupMemoryLength)
        taps = EWATaps(settings)
        if let snapped = EWATaps.snappedSize(inputWidth: sourceWidth, inputHeight: sourceHeight,
                                             outputWidth: targetWidth, outputHeight: targetHeight) {
            picture = (((targetWidth - snapped.width) / 2) & ~1, ((targetHeight - snapped.height) / 2) & ~1,
                       snapped.width, snapped.height)
            EngineLog.emit("[Upscale] EWA Lanczos: \(sourceWidth)x\(sourceHeight) to \(snapped.width)x\(snapped.height), "
                           + "centered in \(targetWidth)x\(targetHeight) (repeating ratio)", category: .swPlayback)
        } else {
            picture = (0, 0, targetWidth, targetHeight)
        }
        border = picture.width == targetWidth && picture.height == targetHeight
            ? nil : try EWAPipelines.shared.border(device: device)
        luma = try EWAPlanePass(device: device, taps: taps, chroma: false, sigmoid: taps.sigmoid,
                                width: sourceWidth, height: sourceHeight,
                                outputWidth: picture.width, outputHeight: picture.height, offset: (0, 0),
                                memoryLimit: memoryLimit, pairable: pairedWrites && picture.x % 2 == 0,
                                wideReads: wideReads)
        _ = try chromaPass(for: .left, x: 0, width: (sourceWidth + 1) / 2)
    }

    /// Which kernel each plane runs, for the log and the tests.
    var kernelDescription: String {
        "luma \(luma.kind), chroma \(chroma[.left]?.kind ?? "-")"
    }

    /// Source samples per texel the last frame's planes were read with, for the tests.
    private(set) var lastSourceLanes = (luma: 0, chroma: 0)

    /// The luma pass for a region of `width` samples starting at column `x`: the wide one where the region
    /// starts and ends on a texel of the wide view.
    private func lumaPass(x: Int, width: Int) throws -> EWAPlanePass {
        if luma.reads(x: x, width: width) { return luma }
        if let pass = narrowLuma { return pass }
        let pass = try EWAPlanePass(device: device, taps: taps, chroma: false, sigmoid: taps.sigmoid,
                                    width: sourceWidth, height: sourceHeight,
                                    outputWidth: picture.width, outputHeight: picture.height, offset: (0, 0),
                                    memoryLimit: memoryLimit, pairable: pairedWrites && picture.x % 2 == 0,
                                    wideReads: false)
        narrowLuma = pass
        return pass
    }

    /// The chroma plane is scaled on its own, so its taps carry the siting. The sigmoid is luma only, as in
    /// the reference measurements: on CbCr it would bend color differences, not light.
    /// `x` and `width` are the region's, as in `lumaPass`.
    private func chromaPass(for siting: ChromaSiting, x: Int, width: Int) throws -> EWAPlanePass {
        func build(wide: Bool) throws -> EWAPlanePass {
            try EWAPlanePass(device: device, taps: taps, chroma: true, sigmoid: false,
                             width: (sourceWidth + 1) / 2, height: (sourceHeight + 1) / 2,
                             outputWidth: picture.width / 2, outputHeight: picture.height / 2,
                             offset: siting.chromaOffset, memoryLimit: memoryLimit,
                             pairable: pairedWrites && (picture.x / 2) % 2 == 0 && (targetWidth / 2) % 2 == 0,
                             wideReads: wide)
        }
        let pass = try chroma[siting] ?? build(wide: wideReads)
        chroma[siting] = pass
        if pass.reads(x: x, width: width) { return pass }
        let narrow = try narrowChroma[siting] ?? build(wide: false)
        narrowChroma[siting] = narrow
        return narrow
    }

    /// One frame's work, encoded and not committed. The output buffer (input's format, target size, no
    /// attachments yet) holds the picture once the work completed. `picture` is the region of `input` to scale.
    func encode(_ input: CVPixelBuffer, picture: FrameUpscaler.PictureRegion) throws
        -> (output: CVPixelBuffer, work: EncodedGPUWork) {
        io.flush()
        let format = CVPixelBufferGetPixelFormatType(input)
        guard Self.supportedFormats.contains(format) else { throw Failure("pixel format \(format) not supported") }
        guard picture.width == sourceWidth, picture.height == sourceHeight else {
            throw Failure("picture \(picture.width)x\(picture.height) is not the scaler's \(sourceWidth)x\(sourceHeight)")
        }
        let tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let videoRange = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let chromaX = picture.x / 2, chromaY = picture.y / 2
        let chromaW = min((picture.width + 1) / 2, CVPixelBufferGetWidthOfPlane(input, 1) - chromaX)
        let chromaH = min((picture.height + 1) / 2, CVPixelBufferGetHeightOfPlane(input, 1) - chromaY)
        let luma = try lumaPass(x: picture.x, width: picture.width)
        let chromaPass = try chromaPass(for: ChromaSiting.of(input), x: chromaX, width: chromaW)
        lastSourceLanes = (luma.sourceLanes, chromaPass.sourceLanes)
        let output = try makeOutput(format: format)
        let lease = io.lease()
        let iy = try sourceTexture(input, plane: 0, samples: luma.sourceLanes, tenBit: tenBit, lease)
        let ic = try sourceTexture(input, plane: 1, samples: chromaPass.sourceLanes, tenBit: tenBit, lease)
        let oy = try planeTexture(output, plane: 0, format: tenBit ? .r16Unorm : .r8Unorm, lease)
        let oc = try planeTexture(output, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm, lease)
        // A paired pass writes two samples per texel: luma through a two-lane view of half the width, CbCr
        // through a four-lane one.
        let oyPass = luma.paired ? try planeTexture(output, plane: 0, format: tenBit ? .rg16Unorm : .rg8Unorm,
                                                    width: targetWidth / 2, lease) : oy
        let ocPass = chromaPass.paired ? try planeTexture(output, plane: 1, format: tenBit ? .rgba16Unorm : .rgba8Unorm,
                                                          width: targetWidth / 4, lease) : oc
        // Concurrent: luma, CbCr and the border write disjoint samples and read only the input, so no
        // dispatch waits for another. The border fill then overlaps the planes.
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder(dispatchType: .concurrent) else {
            throw Failure("no command buffer")
        }
        // 10-bit planes hold the code in the high bits of 16, so a unorm16 sample is code * 64 / 65535.
        let codeScale: Float = tenBit ? 65535.0 / 64.0 : 255
        let maxCode: Float = tenBit ? 1023 : 255
        // The sigmoid works on the video range where the frame has one, as libplacebo's does on its
        // normalized signal; everything else on the whole code range (the anti-ringing's [0, 1]).
        let shift: Float = tenBit ? 4 : 1
        let (low, span) = taps.sigmoid && videoRange ? (16 * shift, 219 * shift) : (0, maxCode)
        let out = self.picture
        var lumaU = EWAUniforms(originX: UInt32(picture.x), originY: UInt32(picture.y), width: UInt32(picture.width),
                                height: UInt32(picture.height), outWidth: UInt32(out.width),
                                outHeight: UInt32(out.height), outX: UInt32(out.x), outY: UInt32(out.y),
                                toWork: codeScale / span, workOffset: -low / span,
                                span: span, low: low, codeScale: codeScale, maxCode: maxCode)
        var chromaU = EWAUniforms(originX: UInt32(chromaX), originY: UInt32(chromaY), width: UInt32(chromaW),
                                  height: UInt32(chromaH), outWidth: UInt32(out.width / 2),
                                  outHeight: UInt32(out.height / 2), outX: UInt32(out.x / 2), outY: UInt32(out.y / 2),
                                  toWork: codeScale / maxCode, workOffset: 0,
                                  span: maxCode, low: 0, codeScale: codeScale, maxCode: maxCode)
        luma.encode(enc, uniforms: &lumaU, from: iy, to: oyPass)
        chromaPass.encode(enc, uniforms: &chromaU, from: ic, to: ocPass)
        if let border {
            // Black: the range's floor for luma, the midpoint for CbCr.
            let black = (videoRange ? 16 * shift : 0) / codeScale, gray = 128 * shift / codeScale
            fillBorder(enc, border, oy, picture: (out.x, out.y, out.width, out.height), value: SIMD4(black, 0, 0, 1))
            fillBorder(enc, border, oc, picture: (out.x / 2, out.y / 2, out.width / 2, out.height / 2),
                       value: SIMD4(gray, gray, 0, 1))
        }
        enc.endEncoding()
        return (output, EncodedGPUWork(commandBuffer: cb, textures: lease) { status, error in
            Failure("command buffer \(status.rawValue): \(error.map { "\($0)" } ?? "no error")", underlying: error)
        })
    }

    private func planeTexture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat, width: Int? = nil,
                              _ lease: MetalTextureLease) throws -> MTLTexture {
        try io.requireTexture(buffer, plane: plane, format: format, width: width, in: lease) { Failure($0) }
    }

    /// A source plane through a view of `samples` neighboring samples per texel: the plane's own view for 1,
    /// else a view that many times narrower. A sample is one lane of luma, two of CbCr.
    private func sourceTexture(_ buffer: CVPixelBuffer, plane: Int, samples: Int, tenBit: Bool,
                               _ lease: MetalTextureLease) throws -> MTLTexture {
        let format: MTLPixelFormat = switch samples * (plane + 1) {
        case 1: tenBit ? .r16Unorm : .r8Unorm
        case 2: tenBit ? .rg16Unorm : .rg8Unorm
        default: tenBit ? .rgba16Unorm : .rgba8Unorm
        }
        return try planeTexture(buffer, plane: plane, format: format,
                                width: samples == 1 ? nil : CVPixelBufferGetWidthOfPlane(buffer, plane) / samples, lease)
    }

    /// The columns left and right of `picture`, then the rows above and below it, the full width. Through
    /// `MetalFrameIO.dispatch`, so a GPU without non-uniform threadgroups gets whole groups, and the kernel
    /// drops the threads past the grid.
    private func fillBorder(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState,
                            _ plane: MTLTexture, picture: (x: Int, y: Int, width: Int, height: Int),
                            value: SIMD4<Float>) {
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(plane, index: 0)
        let sideW = plane.width - picture.width, rowsH = plane.height - picture.height
        for (vertical, grid) in [(false, (width: sideW, height: plane.height)), (true, (width: plane.width, height: rowsH))]
        where grid.width > 0 && grid.height > 0 {
            var params = EWABorderParams(value: value, skipFrom: UInt32(vertical ? picture.y : picture.x),
                                         skip: UInt32(vertical ? picture.height : picture.width),
                                         vertical: vertical ? 1 : 0,
                                         gridWidth: UInt32(grid.width), gridHeight: UInt32(grid.height))
            encoder.setBytes(&params, length: MemoryLayout<EWABorderParams>.size, index: 0)
            let w = min(pipeline.threadExecutionWidth, grid.width)
            io.dispatch(encoder, grid: grid, threadgroup: MTLSize(
                width: w, height: max(1, min(pipeline.maxTotalThreadsPerThreadgroup / w, grid.height)), depth: 1))
        }
    }

    private func makeOutput(format: OSType) throws -> CVPixelBuffer {
        try MetalFrameIO.makePooledOutput(
            pools: &outputPools, width: targetWidth, height: targetHeight, format: format) { Failure($0) }
    }
}

/// Layout matches `EWABorder` in `EWAShaderSource.border`.
struct EWABorderParams {
    var value: SIMD4<Float>
    var skipFrom: UInt32
    var skip: UInt32
    var vertical: UInt32
    var gridWidth: UInt32
    var gridHeight: UInt32
}

/// Layout matches `EWAUniforms` in `EWAShaderSource`. `toWork` and `workOffset` take a unorm sample to the
/// working range ((code - low) / span); the output is `work * span + low`, rounded and clamped to the codes.
struct EWAUniforms {
    var originX: UInt32
    var originY: UInt32
    var width: UInt32
    var height: UInt32
    var outWidth: UInt32
    var outHeight: UInt32
    /// Where the picture starts in the output plane.
    var outX: UInt32
    var outY: UInt32
    var toWork: Float
    var workOffset: Float
    var span: Float
    var low: Float
    var codeScale: Float
    var maxCode: Float
}

/// Layout matches `EWAGeneral` in `EWAShaderSource`. The any-ratio kernel's radii and table.
struct EWAGeneralParams {
    var cut2: Float
    var zero2: Float
    var tableScale: Float
    var tableLast: UInt32
    var antiringing: Float
}

/// One plane's kernel and its tables.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class EWAPlanePass {
    let pipeline: MTLComputePipelineState
    let buffers: [MTLBuffer]
    let threads: MTLSize
    let groups: MTLSize
    let kind: String
    /// The kernel writes two neighboring samples per texel, to a view of the plane with twice the lanes
    /// and half the width (`EWAPeriodicPlan.paired`).
    let paired: Bool
    /// Neighboring source samples per texel of the view the kernel reads (`EWAPeriodicPlan.sourceLanes`).
    let sourceLanes: Int

    /// Whether a region of `width` samples from column `x` starts and ends on a texel of the source view.
    func reads(x: Int, width: Int) -> Bool { x % sourceLanes == 0 && width % sourceLanes == 0 }

    /// `pairable`: the plane's picture starts on an even column and the plane's width is even, so a
    /// two-sample view of it lines up with the outputs. `wideReads` false reads one source sample per texel.
    init(device: MTLDevice, taps: EWATaps, chroma: Bool, sigmoid: Bool, width: Int, height: Int,
         outputWidth: Int, outputHeight: Int, offset: (x: Double, y: Double), memoryLimit: Int,
         pairable: Bool = false, wideReads: Bool = true) throws {
        if let px = EWATaps.period(inputCount: width, outputCount: outputWidth),
           let py = EWATaps.period(inputCount: height, outputCount: outputHeight),
           case let plan = EWAPeriodicPlan(taps: taps, period: (px, py), width: width, height: height,
                                           outputWidth: outputWidth, outputHeight: outputHeight, offset: offset,
                                           pairable: pairable, chroma: chroma, wideReads: wideReads),
           plan.memory(chroma: chroma) <= memoryLimit {
            let source = EWAShaderSource.periodic(plan, taps: taps, chroma: chroma, sigmoid: sigmoid)
            pipeline = try EWAPipelines.shared.periodic(device: device, source: source,
                                                        threads: plan.cells.x * plan.cells.y)
            buffers = []
            threads = MTLSize(width: plan.cells.x, height: plan.cells.y, depth: 1)
            let cellsX = outputWidth / px.outputs, cellsY = outputHeight / py.outputs
            groups = MTLSize(width: (cellsX + plan.cells.x - 1) / plan.cells.x,
                             height: (cellsY + plan.cells.y - 1) / plan.cells.y, depth: 1)
            kind = "repeating \(px.outputs)x\(py.outputs)\(plan.paired ? ", paired" : "")"
            paired = plan.paired
            sourceLanes = plan.sourceLanes
            return
        }
        let xs = (0..<outputWidth).map { EWATaps.position($0, inputCount: width, outputCount: outputWidth, offset: offset.x) }
        let ys = (0..<outputHeight).map { EWATaps.position($0, inputCount: height, outputCount: outputHeight, offset: offset.y) }
        guard EWAShaderSource.fitsWindow(xs.map(\.base), half: taps.half), EWAShaderSource.fitsWindow(ys.map(\.base), half: taps.half) else {
            throw EWAPlaneScaler.Failure("EWA taps overflow the any-ratio kernel's window")
        }
        guard EWAShaderSource.generalMemory(chroma: chroma) <= memoryLimit else {
            throw EWAPlaneScaler.Failure("EWA kernel needs \(EWAShaderSource.generalMemory(chroma: chroma)) bytes of threadgroup memory, the GPU has \(memoryLimit)")
        }
        pipeline = try EWAPipelines.shared.general(device: device, chroma: chroma, antiringing: taps.antiringing > 0,
                                                   sigmoid: sigmoid, half: taps.half)
        func buffer<T>(_ values: [T]) throws -> MTLBuffer {
            guard let b = values.withUnsafeBytes({
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }) else { throw EWAPlaneScaler.Failure("EWA buffer not allocated") }
            return b
        }
        let cut2 = taps.cutRadius * taps.cutRadius
        let count = EWATaps.tableCount
        let params = EWAGeneralParams(cut2: Float(cut2), zero2: Float(taps.zeroRadius * taps.zeroRadius),
                                      tableScale: Float(Double(count - 1) / cut2),
                                      tableLast: UInt32(count - 1), antiringing: Float(taps.antiringing))
        buffers = [
            try buffer([params]),
            try buffer(taps.squaredDistanceTable(count: count)),
            try buffer(xs.map { Int32($0.base) }), try buffer(xs.map { Float($0.frac) }),
            try buffer(ys.map { Int32($0.base) }), try buffer(ys.map { Float($0.frac) }),
        ]
        let tile = EWAShaderSource.generalTile
        threads = MTLSize(width: tile, height: tile, depth: 1)
        groups = MTLSize(width: (outputWidth + tile - 1) / tile, height: (outputHeight + tile - 1) / tile, depth: 1)
        kind = "any ratio"
        paired = false
        sourceLanes = 1
    }

    func encode(_ encoder: MTLComputeCommandEncoder, uniforms: inout EWAUniforms,
                from source: MTLTexture, to destination: MTLTexture) {
        encoder.setComputePipelineState(pipeline)
        encoder.setBytes(&uniforms, length: MemoryLayout<EWAUniforms>.size, index: 0)
        for (i, b) in buffers.enumerated() { encoder.setBuffer(b, offset: 0, index: i + 1) }
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
    }
}

/// The repeat of a plane whose positions repeat every few outputs. Per phase (output within the repeat), its
/// base sample relative to the repeat's first source sample, and its taps.
struct EWAPeriodicPlan {
    struct Phase {
        var baseX: Int
        var baseY: Int
        var taps: [EWATaps.Tap]
    }

    let period: (x: (inputs: Int, outputs: Int), y: (inputs: Int, outputs: Int))
    /// Repeats per threadgroup along each axis (docs/measurements.md has the timings). 2x: 32 x 8, or 16 x 8
    /// for a heavy filter (`isHeavy`). 3x: 16 x 8, or 32 x 4 for CbCr with a light one. Any other repeat: 16
    /// for 1 or 2 outputs, 8 for more.
    let cells: (x: Int, y: Int)
    /// A repeat two outputs wide whose plane allows it (`pairable`) writes each row's two samples as one
    /// texel. Longer even repeats (4/3) are left alone: there the change in the shader's code shape changed
    /// how the compiler groups the weights, and so the last bit of some samples.
    let paired: Bool
    /// `period.x.outputs * period.y.outputs` phases, row by row.
    let phases: [Phase]
    /// Neighboring source samples the kernel reads as one texel: 4 for luma, 2 for CbCr, or fewer where the
    /// plane's width does not divide by that. 1 at 4x, and at 4/3 for the wide filter (`isWide`): there the
    /// other fill changed how the compiler groups some weights, and so the last bit of some samples.
    let sourceLanes: Int
    /// The threadgroup's source tile: the samples the taps reach, widened to whole texels of the source view.
    /// Where it starts, relative to the first repeat's first sample, and its size.
    let tileOrigin: (x: Int, y: Int)
    let tileSize: (width: Int, height: Int)

    /// The kernel's threadgroup memory, the source tile in one lane (luma) or two (CbCr).
    func memory(chroma: Bool) -> Int { tileSize.width * tileSize.height * (chroma ? 8 : 4) }

    init(taps: EWATaps, period: ((inputs: Int, outputs: Int), (inputs: Int, outputs: Int)),
         width: Int, height: Int, outputWidth: Int, outputHeight: Int, offset: (x: Double, y: Double),
         pairable: Bool = false, chroma: Bool = false, wideReads: Bool = true) {
        self.period = (period.0, period.1)
        let heavy = Self.isHeavy(taps)
        switch (period.0.outputs, period.1.outputs) {
        case (2, 2): cells = heavy ? (16, 8) : (32, 8)
        case (3, 3): cells = chroma && !heavy ? (32, 4) : (16, 8)
        default: cells = (period.0.outputs <= 2 ? 16 : 8, period.1.outputs <= 2 ? 16 : 8)
        }
        paired = pairable && period.0.outputs == 2
        let regroups = [period.0, period.1].contains { $0.outputs == 4 && ($0.inputs == 1 || Self.isWide(taps)) }
        sourceLanes = !wideReads || regroups ? 1 : (chroma ? [2] : [4, 2]).first { width % $0 == 0 } ?? 1
        // The phases of a repeat in the middle of the plane, relative to its first source sample: every
        // repeat has the same, up to rounding in the last bit of the position.
        let mx = outputWidth / period.0.outputs / 2, my = outputHeight / period.1.outputs / 2
        var phases: [Phase] = []
        for iy in 0..<period.1.outputs {
            let y = EWATaps.position(my * period.1.outputs + iy, inputCount: height, outputCount: outputHeight,
                                     offset: offset.y)
            for ix in 0..<period.0.outputs {
                let x = EWATaps.position(mx * period.0.outputs + ix, inputCount: width, outputCount: outputWidth,
                                         offset: offset.x)
                phases.append(Phase(baseX: x.base - mx * period.0.inputs, baseY: y.base - my * period.1.inputs,
                                    taps: taps.taps(fracX: x.frac, fracY: y.frac)))
            }
        }
        self.phases = phases
        let xs = phases.flatMap { p in p.taps.map { p.baseX + $0.dx } }
        let ys = phases.flatMap { p in p.taps.map { p.baseY + $0.dy } }
        // Down to a multiple of the view's samples. A group's own start is one too: `cells.x * inputs` divides
        // by 4 for every repeat.
        let lanes = sourceLanes
        let left = Int((Double(xs.min()!) / Double(lanes)).rounded(.down)) * lanes, top = ys.min()!
        let columns = (cells.0 - 1) * period.0.inputs + xs.max()! + 1 - left
        tileOrigin = (left, top)
        tileSize = ((columns + lanes - 1) / lanes * lanes, (cells.1 - 1) * period.1.inputs + ys.max()! + 1 - top)
    }

    /// `ewa_lanczos4sharpest`: 41 to 45 taps per output against about 30.
    private static func isWide(_ taps: EWATaps) -> Bool { taps.cutRadius > 3.5 }

    /// A filter whose kernel holds many values per thread: the wide one, or any with anti-ringing.
    private static func isHeavy(_ taps: EWATaps) -> Bool { isWide(taps) || taps.antiringing > 0 }
}

/// Compiled kernels for the process. The per-plan ones are keyed by their source, the any-ratio one by its
/// constants.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class EWAPipelines: @unchecked Sendable {
    static let shared = EWAPipelines()
    private let lock = NSLock()
    private var pipelines: [String: MTLComputePipelineState] = [:]
    private var libraries: [String: MTLLibrary] = [:]

    /// A kernel needs `threads` in a threadgroup and its threadgroup memory on the device. A device short of
    /// either refuses the stage.
    private func checked(_ p: MTLComputePipelineState, threads: Int, device: MTLDevice) throws -> MTLComputePipelineState {
        guard p.maxTotalThreadsPerThreadgroup >= threads else {
            throw EWAPlaneScaler.Failure("EWA kernel takes \(p.maxTotalThreadsPerThreadgroup) threads per group, needs \(threads)")
        }
        guard p.staticThreadgroupMemoryLength <= device.maxThreadgroupMemoryLength else {
            throw EWAPlaneScaler.Failure("EWA kernel needs \(p.staticThreadgroupMemoryLength) bytes of threadgroup memory, the GPU has \(device.maxThreadgroupMemoryLength)")
        }
        return p
    }

    func periodic(device: MTLDevice, source: String, threads: Int) throws -> MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        let key = "\(device.registryID)\n\(source)"
        if let p = pipelines[key] { return p }
        do {
            let library = try device.makeLibrary(source: source, options: nil)
            guard let function = library.makeFunction(name: "ewaPeriodic") else {
                throw EWAPlaneScaler.Failure("EWA kernel missing")
            }
            let p = try checked(try device.makeComputePipelineState(function: function), threads: threads, device: device)
            pipelines[key] = p
            return p
        } catch let error as EWAPlaneScaler.Failure {
            throw error
        } catch {
            throw EWAPlaneScaler.Failure("EWA kernel not built", underlying: error)
        }
    }

    func border(device: MTLDevice) throws -> MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        let key = "\(device.registryID) border"
        if let p = pipelines[key] { return p }
        do {
            let library = try device.makeLibrary(source: EWAShaderSource.border, options: nil)
            guard let function = library.makeFunction(name: "ewaBorder") else {
                throw EWAPlaneScaler.Failure("EWA border kernel missing")
            }
            let p = try device.makeComputePipelineState(function: function)
            pipelines[key] = p
            return p
        } catch let error as EWAPlaneScaler.Failure {
            throw error
        } catch {
            throw EWAPlaneScaler.Failure("EWA border kernel not built", underlying: error)
        }
    }

    func general(device: MTLDevice, chroma: Bool, antiringing: Bool, sigmoid: Bool, half: Int) throws
        -> MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        let key = "\(device.registryID) general \(chroma) \(antiringing) \(sigmoid) \(half)"
        if let p = pipelines[key] { return p }
        do {
            let library: MTLLibrary
            // The window's size is compiled in, so the tap loops unroll.
            let libraryKey = "\(device.registryID) \(half)"
            if let l = libraries[libraryKey] {
                library = l
            } else {
                library = try device.makeLibrary(source: EWAShaderSource.general(half: half), options: nil)
                libraries[libraryKey] = library
            }
            let constants = MTLFunctionConstantValues()
            var ar = antiringing, sig = sigmoid
            constants.setConstantValue(&ar, type: .bool, index: 0)
            constants.setConstantValue(&sig, type: .bool, index: 1)
            let function = try library.makeFunction(name: chroma ? "ewaGeneralChroma" : "ewaGeneralLuma",
                                                    constantValues: constants)
            let tile = EWAShaderSource.generalTile
            let p = try checked(try device.makeComputePipelineState(function: function), threads: tile * tile, device: device)
            pipelines[key] = p
            return p
        } catch let error as EWAPlaneScaler.Failure {
            throw error
        } catch {
            throw EWAPlaneScaler.Failure("EWA kernel not built", underlying: error)
        }
    }
}

enum EWAShaderSource {
    /// Outputs per side of the any-ratio kernel's threadgroup, one thread each. The shader source is built from
    /// this value and `generalWindow`.
    static let generalTile = 16
    /// Source samples per side the any-ratio kernel holds for its tile. An upscale's 16 outputs reach at
    /// most 15 + 2 * `EWATaps.half` (23 for `ewa_lanczos4sharpest`), checked per plan by `fitsWindow`.
    static let generalWindow = 32

    /// The any-ratio kernel's threadgroup memory: the window, one or two lanes, and the table.
    static func generalMemory(chroma: Bool) -> Int {
        generalWindow * generalWindow * (chroma ? 8 : 4) + EWATaps.tableCount * 4
    }

    /// True when the source window of every `generalTile` outputs, with the filter's taps around it, fits
    /// `generalWindow`. Every upscale does. It is checked so a change to `EWATaps` cannot read past the window.
    static func fitsWindow(_ bases: [Int], half: Int) -> Bool {
        stride(from: 0, to: bases.count, by: generalTile).allSatisfy { i0 in
            let i1 = min(i0 + generalTile, bases.count) - 1
            return bases[i1] - bases[i0] + 2 * half <= generalWindow
        }
    }

    static let common = """
    #include <metal_stdlib>
    using namespace metal;

    struct EWAUniforms {
        uint originX; uint originY; uint width; uint height; uint outWidth; uint outHeight; uint outX; uint outY;
        float toWork; float workOffset; float span; float low; float codeScale; float maxCode;
    };

    // libplacebo's sigmoid, center 0.75, slope 6.5.
    constant float kSigCenter = 0.75f;
    constant float kSigSlope = 6.5f;
    template <typename T> static inline T sigmoidize(T x) {
        const float offset = 1.0f / (1.0f + exp(kSigSlope * kSigCenter));
        const float scale = 1.0f / (1.0f + exp(kSigSlope * (kSigCenter - 1.0f))) - offset;
        return kSigCenter - log(1.0f / (clamp(x, 0.0f, 1.0f) * scale + offset) - 1.0f) / kSigSlope;
    }
    template <typename T> static inline T desigmoidize(T y) {
        const float offset = 1.0f / (1.0f + exp(kSigSlope * kSigCenter));
        const float scale = 1.0f / (1.0f + exp(kSigSlope * (kSigCenter - 1.0f))) - offset;
        return (1.0f / (1.0f + exp(kSigSlope * (kSigCenter - y))) - offset) / scale;
    }

    static inline float lanes(float4 v, float) { return v.x; }
    static inline float2 lanes(float4 v, float2) { return v.xy; }
    static inline float4 widen(float v) { return float4(v, 0, 0, 1); }
    static inline float4 widen(float2 v) { return float4(v, 0, 1); }

    // x^32 by squaring, for the anti-ringing's soft minimum and maximum.
    template <typename T> static inline T pow32(T x) { x *= x; x *= x; x *= x; x *= x; return x * x; }

    template <typename T> struct Antiring {
        T alo = T(0), ahi = T(0), slo = T(0), shi = T(0);
        void add(T c, float w) {
            T cl = T(1.0f) - c;
            T wl = w * pow32(cl + 0.1f), wh = w * pow32(c + 0.1f);
            alo += wl * cl; slo += wl; ahi += wh * c; shi += wh;
        }
        T apply(T acc, float strength) {
            T lo = T(1.0f) - alo / slo, hi = ahi / shi;
            T c2 = select(clamp(acc, lo, hi), T(0.5f) * (lo + hi), lo > hi);
            return acc + (c2 - acc) * strength;
        }
    };

    template <typename T> static inline T load(texture2d<float, access::read> src, constant EWAUniforms &u,
                                               int2 at, bool sig) {
        int2 hi = int2(int(u.width) - 1, int(u.height) - 1);
        T v = lanes(src.read(uint2(u.originX, u.originY) + uint2(clamp(at, int2(0), hi))), T(0)) * u.toWork
            + u.workOffset;
        return sig ? sigmoidize(v) : v;
    }

    template <typename T> static inline float4 store(T acc, constant EWAUniforms &u, bool sig) {
        if (sig) { acc = desigmoidize(acc); }
        return widen(clamp(rint(acc * u.span + u.low), 0.0f, u.maxCode) / u.codeScale);
    }

    """

    /// Fills the border around a snapped picture with one value. With `vertical` 0 the grid is the side
    /// columns (the border's width by the plane's height), with 1 the rows above and below (full width).
    /// Threads past the grid (whole threadgroups) do nothing.
    static let border = """
    #include <metal_stdlib>
    using namespace metal;
    struct EWABorder { float4 value; uint skipFrom; uint skip; uint vertical; uint gridWidth; uint gridHeight; };
    kernel void ewaBorder(constant EWABorder &b [[buffer(0)]], texture2d<float, access::write> dst [[texture(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= b.gridWidth || gid.y >= b.gridHeight) { return; }
        uint2 at = gid;
        if (b.vertical != 0) { at.y += at.y >= b.skipFrom ? b.skip : 0; } else { at.x += at.x >= b.skipFrom ? b.skip : 0; }
        if (at.x < dst.get_width() && at.y < dst.get_height()) { dst.write(b.value, at); }
    }
    """

    /// The any-ratio kernel. One thread per output, the threadgroup's source window in threadgroup memory,
    /// the weights from a table over the squared distance, normalized per output. `TILE`, `MAXWIN` and
    /// `TABLE` come from the values above and `EWATaps`, and the window half-size is compiled in so the tap
    /// loops unroll.
    static func general(half: Int) -> String { common + """
    constant bool kAntiring [[function_constant(0)]];
    constant bool kSigmoid [[function_constant(1)]];

    struct EWAGeneral { float cut2; float zero2; float tableScale; uint tableLast; float antiringing; };

    #define kHalf \(half)
    #define TABLE \(EWATaps.tableCount)
    #define TILE \(generalTile)
    #define MAXWIN \(generalWindow)

    template <typename T>
    static void ewaGeneral(constant EWAUniforms &u, constant EWAGeneral &g, constant float *table,
                           constant int *baseX, constant float *fracX, constant int *baseY, constant float *fracY,
                           texture2d<float, access::read> src, texture2d<float, access::write> dst,
                           threadgroup T *tile, threadgroup float *lut, uint2 tid, uint2 tgid) {
        const uint2 o0 = tgid * TILE;
        const uint2 o1 = min(o0 + (TILE - 1), uint2(u.outWidth - 1, u.outHeight - 1));
        const int2 org = int2(baseX[o0.x], baseY[o0.y]) - (kHalf - 1);
        const int tw = baseX[o1.x] - baseX[o0.x] + 2 * kHalf;
        const int th = baseY[o1.y] - baseY[o0.y] + 2 * kHalf;
        for (int i = int(tid.y * TILE + tid.x); i < tw * th; i += TILE * TILE) {
            tile[i] = load<T>(src, u, org + int2(i % tw, i / tw), kSigmoid);
        }
        // Every thread reads the table at its own place: threadgroup memory takes that, constant memory
        // would serve the reads one by one.
        for (uint i = tid.y * TILE + tid.x; i <= g.tableLast; i += TILE * TILE) { lut[i] = table[i]; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        const uint2 o = o0 + tid;
        if (o.x >= u.outWidth || o.y >= u.outHeight) { return; }
        const int2 b = int2(baseX[o.x], baseY[o.y]) - (kHalf - 1) - org;
        const float fx = fracX[o.x], fy = fracY[o.y];
        float ex2[2 * kHalf];
        #pragma unroll
        for (int gx = 0; gx < 2 * kHalf; gx++) { float e = float(gx - (kHalf - 1)) - fx; ex2[gx] = e * e; }
        T acc = T(0);
        float wsum = 0;
        Antiring<T> ar;
        #pragma unroll
        for (int gy = 0; gy < 2 * kHalf; gy++) {
            const float ey = float(gy - (kHalf - 1)) - fy, ey2 = ey * ey;
            threadgroup const T *row = tile + (b.y + gy) * tw + b.x;
            #pragma unroll
            for (int gx = 0; gx < 2 * kHalf; gx++) {
                const float d2 = ex2[gx] + ey2;
                if (d2 >= g.cut2) { continue; }
                const float t = d2 * g.tableScale;
                const uint i = min(uint(t), g.tableLast - 1);
                const float w = mix(lut[i], lut[i + 1], t - float(i));
                const T c = row[gx];
                acc += w * c;
                wsum += w;
                if (kAntiring && w > 0.0f && d2 <= g.zero2) { ar.add(c, w); }
            }
        }
        acc /= wsum;
        if (kAntiring) { acc = ar.apply(acc, g.antiringing); }
        dst.write(store(acc, u, kSigmoid), o + uint2(u.outX, u.outY));
    }

    kernel void ewaGeneralLuma(constant EWAUniforms &u [[buffer(0)]], constant EWAGeneral &g [[buffer(1)]],
                               constant float *table [[buffer(2)]],
                               constant int *baseX [[buffer(3)]], constant float *fracX [[buffer(4)]],
                               constant int *baseY [[buffer(5)]], constant float *fracY [[buffer(6)]],
                               texture2d<float, access::read> src [[texture(0)]],
                               texture2d<float, access::write> dst [[texture(1)]],
                               uint2 tid [[thread_position_in_threadgroup]],
                               uint2 tgid [[threadgroup_position_in_grid]]) {
        threadgroup float tile[MAXWIN * MAXWIN];
        threadgroup float lut[TABLE];
        ewaGeneral<float>(u, g, table, baseX, fracX, baseY, fracY, src, dst, tile, lut, tid, tgid);
    }

    kernel void ewaGeneralChroma(constant EWAUniforms &u [[buffer(0)]], constant EWAGeneral &g [[buffer(1)]],
                                 constant float *table [[buffer(2)]],
                                 constant int *baseX [[buffer(3)]], constant float *fracX [[buffer(4)]],
                                 constant int *baseY [[buffer(5)]], constant float *fracY [[buffer(6)]],
                                 texture2d<float, access::read> src [[texture(0)]],
                                 texture2d<float, access::write> dst [[texture(1)]],
                                 uint2 tid [[thread_position_in_threadgroup]],
                                 uint2 tgid [[threadgroup_position_in_grid]]) {
        threadgroup float2 tile[MAXWIN * MAXWIN];
        threadgroup float lut[TABLE];
        ewaGeneral<float2>(u, g, table, baseX, fracX, baseY, fracY, src, dst, tile, lut, tid, tgid);
    }
    """ }

    /// The loop that fills a repeating kernel's tile, each source texel read once. Texels past the picture's
    /// left and right edge repeat its first and last sample, as `load` does.
    private static func fill(_ plan: EWAPeriodicPlan, chroma: Bool, sigmoid: Bool) -> String {
        let T = chroma ? "float2" : "float"
        let (cx, cy) = plan.cells, (tw, th) = plan.tileSize, lanes = plan.sourceLanes
        if lanes == 1 {
            return """
                for (int i = int(tid.y * \(cx) + tid.x); i < \(tw * th); i += \(cx * cy)) {
                    tile[i] = load<\(T)>(src, u, org + int2(i % \(tw), i / \(tw)), \(sigmoid));
                }
            """
        }
        let samples = chroma ? ["xy", "zw"] : Array(["x", "y", "z", "w"].prefix(lanes))
        // The first or last sample in every lane.
        func every(_ sample: String) -> String { String(repeating: sample, count: 4 / sample.count) }
        let texels = tw / lanes
        var s = """
            const int lastX = int(u.width) / \(lanes) - 1, lastY = int(u.height) - 1;
            for (int i = int(tid.y * \(cx) + tid.x); i < \(texels * th); i += \(cx * cy)) {
                const int tx = i % \(texels), ty = i / \(texels);
                const int sx = org.x / \(lanes) + tx;
                float4 v = src.read(uint2(u.originX / \(lanes), u.originY)
                                    + uint2(clamp(sx, 0, lastX), clamp(org.y + ty, 0, lastY)));
                v = sx < 0 ? v.\(every(samples[0])) : v;
                v = sx > lastX ? v.\(every(samples[lanes - 1])) : v;
                threadgroup \(T) *d = tile + ty * \(tw) + tx * \(lanes);

        """
        for (k, lane) in samples.enumerated() {
            let value = "v.\(lane) * u.toWork + u.workOffset"
            s += "        d[\(k)] = \(sigmoid ? "sigmoidize(\(T)(\(value)))" : value);\n"
        }
        return s + "    }"
    }

    /// The per-plan kernel for a repeating ratio. One thread per repeat, every tap's weight and tile offset
    /// written out, zero taps left out. A paired plan keeps each row's first sample and writes it with the
    /// second as one texel, at half the column; the arithmetic per sample is the same as unpaired. The tile is
    /// filled from a view of the source with `sourceLanes` samples per texel.
    static func periodic(_ plan: EWAPeriodicPlan, taps: EWATaps, chroma: Bool, sigmoid: Bool) -> String {
        let T = chroma ? "float2" : "float"
        let (cx, cy) = plan.cells
        let (tw, th) = plan.tileSize
        let (px, qx) = plan.period.x, (py, qy) = plan.period.y
        let ar = taps.antiringing > 0
        func f(_ v: Double) -> String { String(format: "%.9ef", v) }
        var s = common + """
        kernel void ewaPeriodic(constant EWAUniforms &u [[buffer(0)]],
                                texture2d<float, access::read> src [[texture(0)]],
                                texture2d<float, access::write> dst [[texture(1)]],
                                uint2 tid [[thread_position_in_threadgroup]],
                                uint2 tgid [[threadgroup_position_in_grid]]) {
            threadgroup \(T) tile[\(tw * th)];
            const int2 org = int2(tgid) * int2(\(cx * px), \(cy * py)) + int2(\(plan.tileOrigin.x), \(plan.tileOrigin.y));
        \(fill(plan, chroma: chroma, sigmoid: sigmoid))
            threadgroup_barrier(mem_flags::mem_threadgroup);
            const uint2 cell = tgid * uint2(\(cx), \(cy)) + tid;
            if (cell.x * \(qx) >= u.outWidth || cell.y * \(qy) >= u.outHeight) { return; }
            threadgroup const \(T) *t0 = tile + int(tid.y) * \(py * tw) + int(tid.x) * \(px);
            const uint2 out = cell * uint2(\(qx), \(qy)) + uint2(u.outX, u.outY);

        """
        if plan.paired { for iy in 0..<qy { s += "    float4 pair\(iy);\n" } }
        for (index, phase) in plan.phases.enumerated() {
            let ix = index % qx, iy = index / qx
            s += "    {\n        \(T) acc = \(T)(0);\n"
            if ar { s += "        Antiring<\(T)> ar;\n" }
            for tap in phase.taps {
                let x = phase.baseX + tap.dx - plan.tileOrigin.x, y = phase.baseY + tap.dy - plan.tileOrigin.y
                let read = "t0[\(y * tw + x)]"
                if ar && tap.antiringing {
                    s += "        { \(T) c = \(read); acc += \(f(tap.weight)) * c; ar.add(c, \(f(tap.weight))); }\n"
                } else {
                    s += "        acc += \(f(tap.weight)) * \(read);\n"
                }
            }
            if ar { s += "        acc = ar.apply(acc, \(f(taps.antiringing)));\n" }
            if !plan.paired {
                s += "        dst.write(store(acc, u, \(sigmoid)), out + uint2(\(ix), \(iy)));\n    }\n"
            } else if ix == 0 {
                s += "        pair\(iy) = store(acc, u, \(sigmoid));\n    }\n"
            } else {
                let texel = chroma ? "float4(pair\(iy).xy, b.xy)" : "float4(pair\(iy).x, b.x, 0, 1)"
                s += "        float4 b = store(acc, u, \(sigmoid));\n"
                s += "        dst.write(\(texel), uint2(out.x / 2, out.y + \(iy)));\n    }\n"
            }
        }
        s += "}\n"
        return s
    }
}
#endif
