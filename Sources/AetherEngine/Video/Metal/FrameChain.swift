#if !targetEnvironment(simulator)
import CoreVideo
import Foundation
import Metal

/// A chain of GPU stages over one decoded frame (AE#957, AE#1039): the 4:2:0 picture (8 or 10-bit) goes to
/// RGB in a half-float texture, through each stage in order, and back to the input's pixel format at the
/// target size, resampled bilinearly where the last stage does not land on it. Everything runs in one
/// command buffer. Stages see the input's non-linear RGB in 0...1 (gamma or PQ coded); the chain does no
/// transfer handling, and a stage that needs one (the tone map, on PQ) is built for it.
///
/// When no stage needs the RGB picture (`FrameChainStage.isIdentity`) and the size stays, one kernel does
/// the whole round trip with the same arithmetic and no RGB texture between the passes. At 4K that texture
/// is 66 MB written and read back per frame, which kept an A12 Apple TV's GPU busy about 10 ms per frame.
/// No playback path builds such a chain yet: line art changes the picture and the size.
/// Where the width and the picture's x origin are multiples of 4 (`roundTripIsWide`), that kernel moves
/// four luma samples per access and folds the colour arithmetic: 2.7 ms instead of 4.0 on the A12, where
/// the arithmetic, not the memory or the sampler, set the time.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class FrameChain {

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
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let kernels: FrameChainKernels
    private let io: MetalFrameIO
    private let stages: [any FrameChainStage]
    /// Nil when the chain runs as one round-trip kernel (`isRoundTripOnly`).
    private let rgb: MTLTexture?
    /// One kernel from the input planes to the output planes, no RGB texture.
    let isRoundTripOnly: Bool
    /// The tone map the round-trip kernel runs on each sample, when a stage fuses one into it.
    private let roundTripToneMap: FrameChainToneMapParams?
    private var outputPools: [OSType: CVPixelBufferPool] = [:]

    /// The formats the chain reads and writes: 8 and 10-bit bi-planar 4:2:0, video and full range.
    static let supportedFormats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
    ]

    /// `fusesRoundTrip: false` keeps the two passes even where one kernel would do; for comparing the two.
    /// `io` is the chain's own texture cache and dispatch; nil makes one for `device`.
    init(device: MTLDevice, queue: MTLCommandQueue, sourceWidth: Int, sourceHeight: Int,
         targetWidth: Int, targetHeight: Int, stages: [any FrameChainStage], fusesRoundTrip: Bool = true,
         io: MetalFrameIO? = nil) throws {
        let kernels: FrameChainKernels
        do {
            kernels = try FrameChainKernels.shared(for: device)
        } catch {
            throw Failure("chain kernels not built", underlying: error)
        }
        guard let io = io ?? MetalFrameIO(device: device) else { throw Failure("no Metal texture cache") }
        guard targetWidth % 2 == 0, targetHeight % 2 == 0 else { throw Failure("odd target size") }
        self.device = device
        self.queue = queue
        self.kernels = kernels
        self.io = io
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.stages = stages
        let toneMaps = stages.compactMap(\.fusedToneMap)
        isRoundTripOnly = fusesRoundTrip && toneMaps.count <= 1
            && stages.allSatisfy { $0.isIdentity || $0.fusedToneMap != nil }
            && sourceWidth == targetWidth && sourceHeight == targetHeight
        roundTripToneMap = isRoundTripOnly ? toneMaps.first : nil
        rgb = isRoundTripOnly ? nil : try Self.texture(device, sourceWidth, sourceHeight)
        var size = (sourceWidth, sourceHeight)
        // The one kernel runs a fused stage's arithmetic itself: nothing to allocate.
        for (i, stage) in stages.enumerated() where !isRoundTripOnly {
            let last = i == stages.count - 1
            size = try stage.prepare(io: io, kernels: kernels, input: size,
                                     finalTarget: last ? (targetWidth, targetHeight) : nil)
        }
    }

    /// A half-float working texture: four channels for RGB, `.r16Float` for a plane of single values.
    static func texture(_ device: MTLDevice, _ width: Int, _ height: Int,
                        format: MTLPixelFormat = .rgba16Float) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height,
                                                         mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { throw Failure("texture \(width)x\(height) not allocated") }
        return t
    }

    /// The colour volume the chain's output fits in: the last stage that declares one sets it.
    var outputColorVolume: FrameChainColorVolume {
        FrameChainColorVolume.ofChain(stages.map(\.outputColorVolume))
    }

    /// Gives `output` the attachments of `input`, minus its geometry keys, with the HDR10 metadata of
    /// `outputColorVolume`. Callers run it on every buffer `process` returns.
    func attach(from input: CVPixelBuffer, to output: CVPixelBuffer) {
        FrameChainOutputAttachments.carry(from: input, to: output, volume: outputColorVolume)
    }

    /// `picture` is the region of `input` the chain scales (the clean aperture), with an even origin.
    /// Returns a buffer of the input's format at the target size, its attachments not yet set (`attach`
    /// replaces them), and the command buffer's GPU time in milliseconds.
    func process(_ input: CVPixelBuffer, picture: FrameUpscaler.PictureRegion) throws -> (CVPixelBuffer, Double) {
        let encoded = try encode(input, picture: picture)
        encoded.work.commandBuffer.commit()
        encoded.work.commandBuffer.waitUntilCompleted()
        return (encoded.output, try encoded.work.finish())
    }

    /// `process` without the commit and the wait (AE#957): a `PipelinedFrameStage` adds its completion
    /// handler, commits, and keeps two frames on the GPU at once. `output` holds the picture once the
    /// work completed.
    func encode(_ input: CVPixelBuffer, picture: FrameUpscaler.PictureRegion) throws
        -> (output: CVPixelBuffer, work: EncodedGPUWork) {
        // Here, not at completion: the cache is only touched on the encoding thread. A texture an
        // earlier frame still uses stays alive in its work's lease, and so does the cache.
        io.flush()
        let format = CVPixelBufferGetPixelFormatType(input)
        guard Self.supportedFormats.contains(format) else { throw Failure("pixel format \(format) not supported") }
        guard picture.width == sourceWidth, picture.height == sourceHeight else {
            throw Failure("picture \(picture.width)x\(picture.height) is not the chain's \(sourceWidth)x\(sourceHeight)")
        }
        let tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let videoRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        var params = FrameChainColorParams(tenBit: tenBit, videoRange: videoRange, matrix: UpscaleMatrix.of(input),
                                           siting: ChromaSiting.of(input), origin: (picture.x, picture.y))
        let output = try makeOutput(format: format)
        let lumaFormat: MTLPixelFormat = tenBit ? .r16Unorm : .r8Unorm
        let chromaFormat: MTLPixelFormat = tenBit ? .rg16Unorm : .rg8Unorm
        // The wide round trip sees luma and the output chroma as 4-sample texels (2 CbCr pairs for chroma).
        let wide = rgb == nil && Self.roundTripIsWide(targetWidth: targetWidth, pictureX: picture.x)
        let wideFormat: MTLPixelFormat = tenBit ? .rgba16Unorm : .rgba8Unorm
        let lease = io.lease()
        let iy = try planeTexture(input, plane: 0, format: wide ? wideFormat : lumaFormat, widthDivisor: wide ? 4 : 1, lease)
        let ic = try planeTexture(input, plane: 1, format: chromaFormat, lease)
        let oy = try planeTexture(output, plane: 0, format: wide ? wideFormat : lumaFormat, widthDivisor: wide ? 4 : 1, lease)
        let oc = try planeTexture(output, plane: 1, format: wide ? wideFormat : chromaFormat, widthDivisor: wide ? 2 : 1, lease)

        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw Failure("no command buffer")
        }
        enc.setBytes(&params, length: MemoryLayout<FrameChainColorParams>.size, index: 0)
        if let rgb {
            Self.dispatch(enc, kernels.toRGB, textures: [iy, ic, rgb], grid: (sourceWidth, sourceHeight), io: io)
            var current = rgb
            var written = false
            for (i, stage) in stages.enumerated() {
                if i == stages.count - 1, stage.encodeFinal(enc, input: current, luma: oy, chroma: oc) {
                    written = true
                } else {
                    current = stage.encode(enc, input: current)
                }
            }
            if !written {
                enc.setBytes(&params, length: MemoryLayout<FrameChainColorParams>.size, index: 0)
                Self.dispatch(enc, kernels.toYCbCr, textures: [current, oy, oc],
                              grid: (targetWidth / 2, targetHeight / 2), io: io)
            }
        } else {
            if var toneMap = roundTripToneMap {
                enc.setBytes(&toneMap, length: MemoryLayout<FrameChainToneMapParams>.size, index: 1)
            }
            let mapped = roundTripToneMap != nil
            if wide {
                Self.dispatch(enc, mapped ? kernels.roundTripWideToneMapped : kernels.roundTripWide,
                              textures: [iy, ic, oy, oc], grid: (targetWidth / 4, targetHeight / 2), io: io)
            } else {
                Self.dispatch(enc, mapped ? kernels.roundTripToneMapped : kernels.roundTrip,
                              textures: [iy, ic, oy, oc], grid: (targetWidth / 2, targetHeight / 2), io: io)
            }
        }
        enc.endEncoding()
        return (output, EncodedGPUWork(commandBuffer: cb, textures: lease) { status, error in
            Failure("command buffer \(status.rawValue): \(error.map { "\($0)" } ?? "no error")", underlying: error)
        })
    }

    /// The wide round trip reads luma four samples at a time, so the width and the picture's x origin
    /// must land on those texels.
    static func roundTripIsWide(targetWidth: Int, pictureX: Int) -> Bool {
        targetWidth % 4 == 0 && pictureX % 4 == 0
    }

    static func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState,
                         textures: [MTLTexture], grid: (Int, Int), io: MetalFrameIO) {
        encoder.setComputePipelineState(pipeline)
        for (i, t) in textures.enumerated() { encoder.setTexture(t, index: i) }
        let w = pipeline.threadExecutionWidth
        let h = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / w))
        io.dispatch(encoder, grid: grid, threadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    private func planeTexture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat,
                              widthDivisor: Int = 1, _ lease: MetalTextureLease) throws -> MTLTexture {
        try io.requireTexture(
            buffer, plane: plane, format: format,
            width: CVPixelBufferGetWidthOfPlane(buffer, plane) / widthDivisor, in: lease
        ) { Failure($0) }
    }

    private func makeOutput(format: OSType) throws -> CVPixelBuffer {
        try MetalFrameIO.makePooledOutput(
            pools: &outputPools, width: targetWidth, height: targetHeight, format: format) { Failure($0) }
    }
}

/// One step of a `FrameChain`: RGB half-float texture in, RGB half-float texture out.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
protocol FrameChainStage: AnyObject {
    /// Allocates what the stage needs for an input of `input` size and returns its output size.
    /// `finalTarget` is the chain's target size when this is the last stage, else nil. Not called when the
    /// chain runs as one round-trip kernel.
    func prepare(io: MetalFrameIO, kernels: FrameChainKernels, input: (Int, Int), finalTarget: (Int, Int)?) throws -> (Int, Int)
    func encode(_ encoder: MTLComputeCommandEncoder, input: MTLTexture) -> MTLTexture
    /// True for a stage that leaves every sample as it is: a chain of only such stages needs no RGB texture.
    var isIdentity: Bool { get }
    /// The last stage may write the output planes itself (the colour parameters are bound at buffer 0),
    /// which spares the chain a target-size RGB texture. False leaves the conversion to the chain.
    func encodeFinal(_ encoder: MTLComputeCommandEncoder, input: MTLTexture, luma: MTLTexture, chroma: MTLTexture) -> Bool
    /// The colour volume of what the stage outputs; the chain writes the frames' HDR10 metadata from it.
    /// A stage that changes the picture's brightness or gamut must declare it.
    var outputColorVolume: FrameChainColorVolume { get }
    /// A per-pixel stage the one round-trip kernel can run on each sample instead of `encode`: a chain of
    /// identity stages and one such stage, at its own size, needs no RGB texture.
    var fusedToneMap: FrameChainToneMapParams? { get }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
extension FrameChainStage {
    var isIdentity: Bool { false }
    var outputColorVolume: FrameChainColorVolume { .unchanged }
    var fusedToneMap: FrameChainToneMapParams? { nil }
    func encodeFinal(_ encoder: MTLComputeCommandEncoder, input: MTLTexture, luma: MTLTexture, chroma: MTLTexture) -> Bool {
        false
    }
}

/// Hands its input on unchanged. A chain of only this stage is the plain colour round trip.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class PassThroughStage: FrameChainStage {
    var isIdentity: Bool { true }
    func prepare(io: MetalFrameIO, kernels: FrameChainKernels, input: (Int, Int), finalTarget: (Int, Int)?) throws -> (Int, Int) {
        input
    }
    func encode(_ encoder: MTLComputeCommandEncoder, input: MTLTexture) -> MTLTexture { input }
}

/// AE#957: BT.2390 tone mapping from the source's peak to a target peak (`BT2390ToneCurve`), on the PQ-coded
/// RGB of an HDR10 frame. It declares the mapped picture's HDR10 metadata, so the display does not tone map
/// again. Per pixel and without a branch, so its cost does not depend on the picture, and a chain of it and
/// identity stages at its own size runs it inside the one round-trip kernel (`frameChainRoundTrip` with
/// `toneMapsInRoundTrip`).
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class ToneMapStage: FrameChainStage {
    let curve: BT2390ToneCurve
    let outputColorVolume: FrameChainColorVolume
    private var params: FrameChainToneMapParams
    private var pipeline: MTLComputePipelineState?
    private var output: MTLTexture?
    private var io: MetalFrameIO?

    /// `source` is the title's HDR10 metadata; the declared volume is that metadata after the curve.
    init(curve: BT2390ToneCurve, source: HDR10StaticMetadata) {
        self.curve = curve
        params = FrameChainToneMapParams(curve)
        outputColorVolume = .hdr10(curve.outputMetadata(from: source))
    }

    var fusedToneMap: FrameChainToneMapParams? { params }

    func prepare(io: MetalFrameIO, kernels: FrameChainKernels, input: (Int, Int), finalTarget: (Int, Int)?) throws -> (Int, Int) {
        self.io = io
        pipeline = kernels.toneMap
        output = try FrameChain.texture(io.device, input.0, input.1)
        return input
    }

    func encode(_ encoder: MTLComputeCommandEncoder, input: MTLTexture) -> MTLTexture {
        guard let pipeline, let output, let io else { return input }
        encoder.setBytes(&params, length: MemoryLayout<FrameChainToneMapParams>.size, index: 1)
        FrameChain.dispatch(encoder, pipeline, textures: [input, output], grid: (output.width, output.height), io: io)
        return output
    }
}

/// The line-art scaler (AE#1039, AE#1317): one rung of Anime4K (`LineArtSettings`), its networks from
/// `LineArtNetwork`. With a restore network (modes A and B) it runs the Clamp_Highlights statistics of the
/// input, the restore network on the input, then the upscale network on the restored picture; `.denoise`
/// runs the statistics and the denoising upscale network; `.upscaleOnly` the upscale network alone. The
/// upscale network's residual passes run inside its output kernel, which adds the bilinear picture it
/// built on, clamped to the input's local luma maximum where the mode clamps. As the last stage of a chain
/// whose target is exactly twice its input, that kernel writes the output planes directly
/// (`lineArtOutput`): no 2x RGB texture. Otherwise it writes the 2x texture, already clamped
/// (`lineArtDepthToSpace`). On an A15, 1080p to 2160p back to back: 8.6 ms for the small upscale alone
/// (13.5 ms through a 2x texture), 15.6 ms with the small restore and the clamp, measured before the
/// passes were fused.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class LineArtStage: FrameChainStage {
    /// One kernel with its textures resolved: nil in `inputs` is the network's input, bound per frame.
    private struct BoundPass {
        let pipeline: MTLComputePipelineState
        let inputs: [MTLTexture?]
        let outputs: [MTLTexture]
        /// Threads: the picture divided by the block one thread writes (`LineArtNetwork.Pass.block`).
        let grid: (Int, Int)
    }

    let settings: LineArtSettings
    private var restorePasses: [BoundPass] = []
    private var upscalePasses: [BoundPass] = []
    /// The textures the output kernels read, from slot 4 (`LineArtNetwork.outputInputs`).
    private var outputInputs: [MTLTexture] = []
    private var depthToSpace: MTLComputePipelineState?
    private var directOutput: MTLComputePipelineState?
    private var clampStats: (MTLComputePipelineState, MTLComputePipelineState)?
    private var restored: MTLTexture?
    private var statsRows: MTLTexture?
    private var stats: MTLTexture?
    private var output: MTLTexture?
    private var io: MetalFrameIO?

    /// True when the stage writes the chain's output itself.
    private(set) var writesOutputDirectly = false

    init(settings: LineArtSettings = LineArtSettings()) {
        self.settings = settings
    }

    func prepare(io: MetalFrameIO, kernels: FrameChainKernels, input: (Int, Int), finalTarget: (Int, Int)?) throws -> (Int, Int) {
        self.io = io
        let device = io.device
        let upscale = try LineArtKernels.shared(settings.upscaleNetwork, size: input, device: device)
        guard let d2s = upscale.depthToSpace(clamps: settings.clampsHighlights),
              let direct = upscale.output(clamps: settings.clampsHighlights) else {
            throw FrameChain.Failure("line-art network \(upscale.network.name) has no output kernel")
        }
        depthToSpace = d2s
        directOutput = direct
        // AE#1317: mode A large at 1080p held 17 feature textures of 16.6 MB each. A texture no later
        // kernel reads goes back to this pool, and the upscale network takes over what the restore one
        // left, so the same rung now needs 4.
        var pool: [MTLTexture] = []
        if let network = settings.restoreNetwork {
            let restore = try LineArtKernels.shared(network, size: input, device: device)
            let r = try FrameChain.texture(device, input.0, input.1)
            restored = r
            restorePasses = try Self.bind(restore, main: r, size: input, device: device, pool: &pool).passes
        }
        let bound = try Self.bind(upscale, main: nil, size: input, device: device, pool: &pool)
        upscalePasses = bound.passes
        outputInputs = try upscale.network.outputInputs.map { name in
            guard let t = bound.features[name] else { throw FrameChain.Failure("\(name) is never written") }
            return t
        }
        if settings.clampsHighlights {
            clampStats = (kernels.clampStatsRows, kernels.clampStatsColumns)
            // One luma maximum per sample, read as `.r`: a one-channel texture holds the same half value in a
            // quarter of the bytes (4.1 instead of 16.6 MB each at 1080p).
            statsRows = try FrameChain.texture(device, input.0, input.1, format: .r16Float)
            stats = try FrameChain.texture(device, input.0, input.1, format: .r16Float)
        }
        writesOutputDirectly = finalTarget.map { $0 == (input.0 * 2, input.1 * 2) } ?? false
        if !writesOutputDirectly {
            output = try FrameChain.texture(device, input.0 * 2, input.1 * 2)
        }
        return (input.0 * 2, input.1 * 2)
    }

    /// Resolves every kernel's bindings. A kernel that writes `MAIN` writes `main` (a restore network's
    /// output). Each feature takes a texture from `pool` or a new one, and gives it back after the last
    /// kernel that reads it; the output kernels' inputs stay. A kernel's outputs are taken before its
    /// inputs go back, so it never writes a texture it reads. The encoder runs its dispatches in order, so
    /// a kernel may write a texture an earlier kernel only read.
    private static func bind(_ kernels: LineArtKernels, main: MTLTexture?, size: (Int, Int), device: MTLDevice,
                             pool: inout [MTLTexture]) throws -> (passes: [BoundPass], features: [String: MTLTexture]) {
        let passes = kernels.network.passes
        let kept = Set(kernels.network.outputInputs)
        var lastRead: [String: Int] = [:]
        for (index, pass) in passes.enumerated() {
            for name in pass.inputs where name != "MAIN" { lastRead[name] = index }
        }
        var features: [String: MTLTexture] = [:]
        func texture(_ name: String) throws -> MTLTexture {
            guard let t = features[name] else { throw FrameChain.Failure("texture \(name) is read before it is written") }
            return t
        }
        var bound: [BoundPass] = []
        for (index, (pass, pipeline)) in zip(passes, kernels.passes).enumerated() {
            let inputs = try pass.inputs.map { $0 == "MAIN" ? nil : try texture($0) }
            var outputs: [MTLTexture] = []
            for name in pass.outputs {
                if name == "MAIN" {
                    guard let main else { throw FrameChain.Failure("\(pass.kernel) writes the input") }
                    outputs.append(main)
                } else {
                    guard features[name] == nil else { throw FrameChain.Failure("\(name) is written twice") }
                    let t = try pool.popLast() ?? FrameChain.texture(device, size.0, size.1)
                    features[name] = t
                    outputs.append(t)
                }
            }
            bound.append(BoundPass(pipeline: pipeline, inputs: inputs, outputs: outputs,
                                   grid: pass.grid(width: size.0, height: size.1)))
            for name in Set(pass.inputs) where name != "MAIN" && !kept.contains(name) && lastRead[name] == index {
                if let t = features[name] { pool.append(t) }
            }
            for (name, t) in zip(pass.outputs, outputs) where name != "MAIN" && lastRead[name] == nil && !kept.contains(name) {
                pool.append(t)
            }
        }
        return (bound, features)
    }

    private static func run(_ passes: [BoundPass], main: MTLTexture, _ encoder: MTLComputeCommandEncoder, io: MetalFrameIO) {
        for pass in passes {
            FrameChain.dispatch(encoder, pass.pipeline, textures: pass.inputs.map { $0 ?? main } + pass.outputs,
                                grid: pass.grid, io: io)
        }
    }

    /// The statistics where the mode clamps, the restore network where it has one, then the upscale
    /// kernels; returns the picture the output kernel builds on.
    private func encodeNetworks(_ encoder: MTLComputeCommandEncoder, input: MTLTexture, io: MetalFrameIO) -> MTLTexture {
        let grid = (input.width, input.height)
        if let clampStats, let statsRows, let stats {
            FrameChain.dispatch(encoder, clampStats.0, textures: [input, statsRows], grid: grid, io: io)
            FrameChain.dispatch(encoder, clampStats.1, textures: [statsRows, stats], grid: grid, io: io)
        }
        var base = input
        if let restored {
            Self.run(restorePasses, main: input, encoder, io: io)
            base = restored
        }
        Self.run(upscalePasses, main: base, encoder, io: io)
        return base
    }

    func encode(_ encoder: MTLComputeCommandEncoder, input: MTLTexture) -> MTLTexture {
        guard let depthToSpace, let output, let io else { return input }
        let base = encodeNetworks(encoder, input: input, io: io)
        // Slots as `lineArtDepthToSpace` declares them; 2 is unused, and 3 holds the statistics only where
        // the mode clamps (any texture fills both otherwise, unread).
        FrameChain.dispatch(encoder, depthToSpace, textures: [base, output, base, stats ?? base] + outputInputs,
                            grid: (input.width, input.height), io: io)
        return output
    }

    func encodeFinal(_ encoder: MTLComputeCommandEncoder, input: MTLTexture, luma: MTLTexture, chroma: MTLTexture) -> Bool {
        guard writesOutputDirectly, let directOutput, let io else { return false }
        let base = encodeNetworks(encoder, input: input, io: io)
        // Slots as `lineArtOutput` declares them; 3 holds the statistics only where the mode clamps.
        FrameChain.dispatch(encoder, directOutput, textures: [base, luma, chroma, stats ?? base] + outputInputs,
                            grid: (input.width, input.height), io: io)
        return true
    }
}

/// Layout matches `FrameChainColorParams` in `FrameChainShaderSource`. Sample values are turned into
/// code values (`codeScale`), then into Y' 0...1 and Cb/Cr -0.5...0.5 with the range's offsets.
struct FrameChainColorParams {
    var originX: UInt32
    var originY: UInt32
    var codeScale: Float
    var maxCode: Float
    var yOffset: Float
    var yRange: Float
    var cOffset: Float
    var cRange: Float
    var kr: Float
    var kb: Float
    var sitingX: Float
    var sitingY: Float

    init(tenBit: Bool, videoRange: Bool, matrix: UpscaleMatrix, siting: ChromaSiting, origin: (Int, Int)) {
        originX = UInt32(origin.0)
        originY = UInt32(origin.1)
        // 10-bit planes hold the code in the high bits of 16, so a unorm16 read is code * 64 / 65535.
        codeScale = tenBit ? 65535.0 / 64.0 : 255
        maxCode = tenBit ? 1023 : 255
        let s: Float = tenBit ? 4 : 1
        yOffset = videoRange ? 16 * s : 0
        yRange = videoRange ? 219 * s : maxCode
        cOffset = 128 * s
        cRange = videoRange ? 224 * s : maxCode
        kr = matrix.kr
        kb = matrix.kb
        sitingX = siting.x
        sitingY = siting.y
    }
}

/// The chain's pipelines, compiled once per process and device (`MetalPipelineCache`).
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class FrameChainKernels: @unchecked Sendable {
    let toRGB: MTLComputePipelineState
    let toYCbCr: MTLComputePipelineState
    let roundTrip: MTLComputePipelineState
    let roundTripWide: MTLComputePipelineState
    let roundTripToneMapped: MTLComputePipelineState
    let roundTripWideToneMapped: MTLComputePipelineState
    let toneMap: MTLComputePipelineState
    let clampStatsRows: MTLComputePipelineState
    let clampStatsColumns: MTLComputePipelineState

    private static let cache = MetalPipelineCache<FrameChainKernels>()

    private init(toRGB: MTLComputePipelineState, toYCbCr: MTLComputePipelineState, roundTrip: MTLComputePipelineState,
                 roundTripWide: MTLComputePipelineState, roundTripToneMapped: MTLComputePipelineState,
                 roundTripWideToneMapped: MTLComputePipelineState, toneMap: MTLComputePipelineState,
                 clampStatsRows: MTLComputePipelineState, clampStatsColumns: MTLComputePipelineState) {
        self.clampStatsRows = clampStatsRows
        self.clampStatsColumns = clampStatsColumns
        self.toRGB = toRGB
        self.toYCbCr = toYCbCr
        self.roundTrip = roundTrip
        self.roundTripWide = roundTripWide
        self.roundTripToneMapped = roundTripToneMapped
        self.roundTripWideToneMapped = roundTripWideToneMapped
        self.toneMap = toneMap
    }

    /// The device's kernels, compiled on first use; a failed build is kept for a minute and rethrown.
    static func shared(for device: MTLDevice) throws -> FrameChainKernels {
        try cache.resolve(device: device) { try compile(device) }
    }

    private static func compile(_ device: MTLDevice) throws -> FrameChainKernels {
        /// `constants` are bool function constants by index: 1 `toneMapsInRoundTrip`.
        func pipeline(_ library: MTLLibrary, _ name: String, constants: [Int: Bool] = [:]) throws -> MTLComputePipelineState {
            let function: MTLFunction?
            if !constants.isEmpty {
                let values = MTLFunctionConstantValues()
                for (index, value) in constants {
                    var v = value
                    values.setConstantValue(&v, type: .bool, index: index)
                }
                function = try library.makeFunction(name: name, constantValues: values)
            } else {
                function = library.makeFunction(name: name)
            }
            guard let function else { throw FrameChain.Failure("kernel \(name) missing") }
            return try device.makeComputePipelineState(function: function)
        }
        let chain = try device.makeLibrary(source: FrameChainShaderSource.source, options: nil)
        return FrameChainKernels(
            toRGB: try pipeline(chain, "frameChainToRGB"), toYCbCr: try pipeline(chain, "frameChainToYCbCr"),
            roundTrip: try pipeline(chain, "frameChainRoundTrip", constants: [1: false]),
            roundTripWide: try pipeline(chain, "frameChainRoundTripWide", constants: [1: false]),
            roundTripToneMapped: try pipeline(chain, "frameChainRoundTrip", constants: [1: true]),
            roundTripWideToneMapped: try pipeline(chain, "frameChainRoundTripWide", constants: [1: true]),
            toneMap: try pipeline(chain, "frameChainToneMap"),
            clampStatsRows: try pipeline(chain, "frameChainClampStatsRows"),
            clampStatsColumns: try pipeline(chain, "frameChainClampStatsColumns"))
    }
}

enum FrameChainShaderSource {
    /// What the chain's kernels and the line-art output kernels share: the colour parameters, the output
    /// quantizer and the highlight clamp.
    static let helpers = """
    \(ChromaSiting.shaderSource)

    struct FrameChainColorParams {
        uint originX; uint originY;
        float codeScale; float maxCode;
        float yOffset; float yRange; float cOffset; float cRange;
        float kr; float kb;
        float sitingX; float sitingY;
    };

    inline float quantize(float v, float offset, float range, constant FrameChainColorParams &p) {
        return clamp(rint(v * range + offset), 0.0, p.maxCode) / p.codeScale;
    }

    // The weight of block sample k in the block's CbCr (chromaSitingWeight), so the output keeps the siting
    // its tag names.
    inline float frameChainChromaWeight(constant FrameChainColorParams &p, uint k) {
        return chromaSitingWeight(float2(p.sitingX, p.sitingY), k);
    }

    constant float3 clampLumaWeights = float3(0.299, 0.587, 0.114);
    inline float3 clampHighlight(float3 rgb, float maximum) {
        float l = dot(rgb, clampLumaWeights);
        return rgb - (l - min(l, maximum));
    }
    """

    /// An upscale network's two output kernels, appended to its own source (`LineArtKernels`). The network
    /// defines `LA_FEATURE_TEXTURES` (the textures its residual passes read, from slot 4) and
    /// `LA_RESIDUALS` (those passes at one source sample). Both kernels run one thread per source sample X
    /// and write its 2x2 block. Each output sample is the bilinear source at its centre (a quarter sample
    /// from X) plus its residual channel, clamped to the highlight statistics where the mode clamps
    /// (function constant 0). The L networks have one residual per colour channel; S and M one for all three.
    static let lineArtOutput = """

    \(helpers)

    constant bool clampsHighlights [[function_constant(0)]];

    // To the output planes, for a line-art stage that is the last of a chain whose target is exactly twice
    // its input: no 2x RGB texture.
    kernel void lineArtOutput(constant FrameChainColorParams &p [[buffer(0)]],
                              texture2d<half, access::read> rgbTex [[texture(0)]],
                              texture2d<float, access::write> yTex [[texture(1)]],
                              texture2d<float, access::write> cTex [[texture(2)]],
                              texture2d<half, access::sample> stats [[texture(3), function_constant(clampsHighlights)]],
                              LA_FEATURE_TEXTURES,
                              uint2 gid [[thread_position_in_grid]]) {
        constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 outSize = float2(rgbTex.get_width() * 2, rgbTex.get_height() * 2);
        if (gid.x >= rgbTex.get_width() || gid.y >= rgbTex.get_height()) { return; }
        int2 lim = int2(rgbTex.get_width() - 1, rgbTex.get_height() - 1);
        const int2 g = int2(gid);
        float3 n[9];
        for (int j = -1; j <= 1; j++) {
            for (int i = -1; i <= 1; i++) {
                n[(j + 1) * 3 + (i + 1)] = float3(rgbTex.read(uint2(clamp(int2(gid) + int2(i, j), int2(0), lim))).rgb);
            }
        }
        half4 r, rg, rb;
        LA_RESIDUALS(r, rg, rb);
        float3 w = float3(p.kr, 1.0 - p.kr - p.kb, p.kb);
        float3 sum = float3(0.0);
        for (uint k = 0; k < 4; k++) {
            uint i = k & 1, j = k >> 1;
            uint sx = i == 0 ? 0 : 2, sy = j == 0 ? 0 : 2;
            float3 a = n[4] * 0.75 + n[3 + sx] * 0.25;
            float3 b = n[sy * 3 + 1] * 0.75 + n[sy * 3 + sx] * 0.25;
            float3 rgb = a * 0.75 + b * 0.25 + float3(float(r[k]), float(rg[k]), float(rb[k]));
            if (clampsHighlights) {
                float2 uv = (float2(gid * 2 + uint2(i, j)) + 0.5) / outSize;
                rgb = clampHighlight(rgb, float(stats.sample(bilinear, uv).r));
            }
            rgb = saturate(rgb);
            sum += rgb * frameChainChromaWeight(p, k);
            yTex.write(float4(quantize(dot(rgb, w), p.yOffset, p.yRange, p), 0.0, 0.0, 1.0), gid * 2 + uint2(i, j));
        }
        float3 rgb = sum;
        float y = dot(rgb, w);
        float cb = (rgb.b - y) / (2.0 * (1.0 - p.kb));
        float cr = (rgb.r - y) / (2.0 * (1.0 - p.kr));
        cTex.write(float4(quantize(cb, p.cOffset, p.cRange, p), quantize(cr, p.cOffset, p.cRange, p), 0.0, 1.0), gid);
    }

    // To a 2x RGB texture, for a chain that resamples or runs another stage afterwards. Each sample is
    // rounded to half, as the texture holds it, before the clamp.
    kernel void lineArtDepthToSpace(texture2d<half, access::sample> MAIN [[texture(0)]],
                                    texture2d<half, access::write> out [[texture(1)]],
                                    texture2d<half, access::sample> stats [[texture(3), function_constant(clampsHighlights)]],
                                    LA_FEATURE_TEXTURES,
                                    uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= MAIN.get_width() || gid.y >= MAIN.get_height()) { return; }
        constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
        const int2 g = int2(gid);
        const int2 lim = int2(MAIN.get_width() - 1, MAIN.get_height() - 1);
        const float2 outSize = float2(out.get_width(), out.get_height());
        half4 r, rg, rb;
        LA_RESIDUALS(r, rg, rb);
        for (uint k = 0; k < 4; k++) {
            const uint2 o = gid * 2 + uint2(k & 1, k >> 1);
            const float2 uv = (float2(o) + 0.5) / outSize;
            half4 v = half4(r[k], rg[k], rb[k], rb[k]) + MAIN.sample(bilinear, uv);
            if (clampsHighlights) {
                v = half4(half3(clampHighlight(float3(v.rgb), float(stats.sample(bilinear, uv).r))), 1.0h);
            }
            out.write(v, o);
        }
    }
    """

    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    \(helpers)

    // AE#957: BT2390ToneCurve.map on each PQ-coded component, its spline as one cubic (FrameChainToneMapParams).
    // Both sides of the knee are computed and one is picked, so the cost does not depend on the picture.
    // Below the knee the value comes back unchanged.
    struct FrameChainToneMapParams {
        float kneePQ; float xScale; float xOffset; float c0; float c1; float c2; float c3;
    };
    inline float3 frameChainToneMap(float3 e, constant FrameChainToneMapParams &t) {
        float3 x = saturate(fma(e, float3(t.xScale), float3(-t.xOffset)));
        float3 p = fma(fma(fma(float3(t.c3), x, float3(t.c2)), x, float3(t.c1)), x, float3(t.c0));
        return select(p, e, e < t.kneePQ);
    }
    // The tone map as its own pass over the RGB texture, for a chain that keeps the two passes.
    kernel void frameChainToneMap(constant FrameChainToneMapParams &t [[buffer(1)]],
                                  texture2d<half, access::read> src [[texture(0)]],
                                  texture2d<half, access::write> out [[texture(1)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
        out.write(half4(half3(frameChainToneMap(float3(src.read(gid).rgb), t)), 1.0h), gid);
    }
    // Set for the round-trip kernels that run a fused tone map; its parameters are at buffer 1. Each mapped
    // sample is rounded to half, as the two passes store it, so both give the same picture.
    constant bool toneMapsInRoundTrip [[function_constant(1)]];

    // The picture region starts at the origin (even). Chroma is sampled bilinearly at each luma sample, from
    // where the buffer's tag puts the chroma samples (ChromaSiting; untagged is left), in input coordinates.
    // Rounded to half, which is what the RGB texture holds.
    inline float2 frameChainChromaPos(constant FrameChainColorParams &p, float2 luma) {
        return chromaSitingSamplePos(luma, float2(p.sitingX, p.sitingY));
    }
    inline half3 frameChainRGB(constant FrameChainColorParams &p, texture2d<float, access::read> yTex,
                               texture2d<float, access::sample> cTex, uint2 gid) {
        constexpr sampler bilinear(coord::pixel, address::clamp_to_edge, filter::linear);
        uint2 origin = uint2(p.originX, p.originY);
        float y = (yTex.read(gid + origin).r * p.codeScale - p.yOffset) / p.yRange;
        float2 c = (cTex.sample(bilinear, frameChainChromaPos(p, float2(gid + origin))).rg * p.codeScale - p.cOffset) / p.cRange;
        float kg = 1.0 - p.kr - p.kb;
        float r = y + 2.0 * (1.0 - p.kr) * c.y;
        float b = y + 2.0 * (1.0 - p.kb) * c.x;
        float g = (y - p.kr * r - p.kb * b) / kg;
        return half3(saturate(float3(r, g, b)));
    }

    kernel void frameChainToRGB(constant FrameChainColorParams &p [[buffer(0)]],
                                texture2d<float, access::read> yTex [[texture(0)]],
                                texture2d<float, access::sample> cTex [[texture(1)]],
                                texture2d<half, access::write> outTex [[texture(2)]],
                                uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
        outTex.write(half4(frameChainRGB(p, yTex, cTex, gid), 1.0h), gid);
    }

    // Four RGB samples of one 2x2 block to their Y samples and the block's CbCr.
    inline void frameChainWriteBlock(constant FrameChainColorParams &p, float3 rgb[4], uint2 block,
                                     texture2d<float, access::write> yTex, texture2d<float, access::write> cTex) {
        float3 w = float3(p.kr, 1.0 - p.kr - p.kb, p.kb);
        float3 mean = float3(0.0);
        for (uint k = 0; k < 4; k++) {
            mean += rgb[k] * frameChainChromaWeight(p, k);
            yTex.write(float4(quantize(dot(rgb[k], w), p.yOffset, p.yRange, p), 0.0, 0.0, 1.0),
                       block * 2 + uint2(k & 1, k >> 1));
        }
        float y = dot(mean, w);
        float cb = (mean.b - y) / (2.0 * (1.0 - p.kb));
        float cr = (mean.r - y) / (2.0 * (1.0 - p.kr));
        cTex.write(float4(quantize(cb, p.cOffset, p.cRange, p), quantize(cr, p.cOffset, p.cRange, p), 0.0, 1.0), block);
    }

    // The whole chain when no stage needs the RGB picture and the size stays: frameChainToRGB then
    // frameChainToYCbCr for one 2x2 block, without the RGB texture between them.
    kernel void frameChainRoundTrip(constant FrameChainColorParams &p [[buffer(0)]],
                                    texture2d<float, access::read> yIn [[texture(0)]],
                                    texture2d<float, access::sample> cIn [[texture(1)]],
                                    texture2d<float, access::write> yOut [[texture(2)]],
                                    texture2d<float, access::write> cOut [[texture(3)]],
                                    constant FrameChainToneMapParams &t [[buffer(1), function_constant(toneMapsInRoundTrip)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        if (gid.x * 2 >= yOut.get_width() || gid.y * 2 >= yOut.get_height()) { return; }
        float3 rgb[4];
        for (uint k = 0; k < 4; k++) {
            rgb[k] = float3(frameChainRGB(p, yIn, cIn, gid * 2 + uint2(k & 1, k >> 1)));
            if (toneMapsInRoundTrip) { rgb[k] = float3(half3(frameChainToneMap(rgb[k], t))); }
        }
        frameChainWriteBlock(p, rgb, gid, yOut, cOut);
    }

    // One thread per 2x2 output luma block: the chain's last texture sampled bilinearly at the target size,
    // four Y samples and one CbCr from them (frameChainWriteBlock).
    kernel void frameChainToYCbCr(constant FrameChainColorParams &p [[buffer(0)]],
                                  texture2d<float, access::sample> inTex [[texture(0)]],
                                  texture2d<float, access::write> yTex [[texture(1)]],
                                  texture2d<float, access::write> cTex [[texture(2)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        uint2 base = gid * 2;
        if (base.x >= yTex.get_width() || base.y >= yTex.get_height()) { return; }
        constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 size = float2(yTex.get_width(), yTex.get_height());
        float3 rgb[4];
        for (uint k = 0; k < 4; k++) {
            uint2 pos = base + uint2(k & 1, k >> 1);
            rgb[k] = saturate(inTex.sample(bilinear, (float2(pos) + 0.5) / size).rgb);
        }
        frameChainWriteBlock(p, rgb, gid, yTex, cTex);
    }

    // frameChainRoundTrip for a 4x2 luma block, with luma and the output chroma as 4-sample texels and the
    // colour arithmetic folded into per-thread coefficients; RGB still rounded to half, as the stages see it.
    // On an A12 the arithmetic set this kernel's time, not the memory or the sampler.
    struct FrameChainFolded {
        float ys, yo, cs, co, rCr, gCb, gCr, bCb, cbScale, crScale, rcpCode;
        float3 w;
    };
    inline FrameChainFolded frameChainFold(constant FrameChainColorParams &p) {
        FrameChainFolded k;
        k.ys = p.codeScale / p.yRange; k.yo = p.yOffset / p.yRange;
        k.cs = p.codeScale / p.cRange; k.co = p.cOffset / p.cRange;
        float kg = 1.0 - p.kr - p.kb;
        k.rCr = 2.0 * (1.0 - p.kr); k.bCb = 2.0 * (1.0 - p.kb);
        k.gCb = p.kb * k.bCb / kg; k.gCr = p.kr * k.rCr / kg;
        k.cbScale = 1.0 / k.bCb; k.crScale = 1.0 / k.rCr;
        k.rcpCode = 1.0 / p.codeScale;
        k.w = float3(p.kr, kg, p.kb);
        return k;
    }
    inline float3 frameChainFoldedRGB(thread const FrameChainFolded &k, float yRaw, float2 cRaw) {
        float y = yRaw * k.ys - k.yo;
        float2 c = cRaw * k.cs - k.co;
        return float3(half3(saturate(float3(y + k.rCr * c.y, y - k.gCb * c.x - k.gCr * c.y, y + k.bCb * c.x))));
    }
    inline float frameChainFoldedQuantize(thread const FrameChainFolded &k, constant FrameChainColorParams &p,
                                          float v, float range, float offset) {
        return clamp(rint(v * range + offset), 0.0, p.maxCode) * k.rcpCode;
    }
    kernel void frameChainRoundTripWide(constant FrameChainColorParams &p [[buffer(0)]],
                                        texture2d<float, access::read> yIn4 [[texture(0)]],
                                        texture2d<float, access::sample> cIn [[texture(1)]],
                                        texture2d<float, access::write> yOut4 [[texture(2)]],
                                        texture2d<float, access::write> cOut2 [[texture(3)]],
                                        constant FrameChainToneMapParams &t [[buffer(1), function_constant(toneMapsInRoundTrip)]],
                                        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= yOut4.get_width() || gid.y * 2 >= yOut4.get_height()) { return; }
        constexpr sampler bilinear(coord::pixel, address::clamp_to_edge, filter::linear);
        FrameChainFolded k = frameChainFold(p);
        uint2 inBase = uint2(gid.x + p.originX / 4, gid.y * 2 + p.originY);
        float4 row0 = yIn4.read(inBase), row1 = yIn4.read(inBase + uint2(0, 1));
        float2 c0 = frameChainChromaPos(p, float2(gid.x * 4 + p.originX, gid.y * 2 + p.originY));
        float3 s[8];
        for (uint i = 0; i < 4; i++) {
            s[i] = frameChainFoldedRGB(k, row0[i], cIn.sample(bilinear, c0 + float2(i, 0) * 0.5).rg);
            s[i + 4] = frameChainFoldedRGB(k, row1[i], cIn.sample(bilinear, c0 + float2(i, 1) * 0.5).rg);
        }
        if (toneMapsInRoundTrip) {
            for (uint i = 0; i < 8; i++) { s[i] = float3(half3(frameChainToneMap(s[i], t))); }
        }
        float4 out0, out1;
        for (uint i = 0; i < 4; i++) {
            out0[i] = frameChainFoldedQuantize(k, p, dot(s[i], k.w), p.yRange, p.yOffset);
            out1[i] = frameChainFoldedQuantize(k, p, dot(s[i + 4], k.w), p.yRange, p.yOffset);
        }
        yOut4.write(out0, uint2(gid.x, gid.y * 2));
        yOut4.write(out1, uint2(gid.x, gid.y * 2 + 1));
        float4 chroma;
        for (uint b = 0; b < 2; b++) {
            float3 mean = s[b * 2] * frameChainChromaWeight(p, 0) + s[b * 2 + 1] * frameChainChromaWeight(p, 1)
                + s[b * 2 + 4] * frameChainChromaWeight(p, 2) + s[b * 2 + 5] * frameChainChromaWeight(p, 3);
            float y = dot(mean, k.w);
            chroma[b * 2] = frameChainFoldedQuantize(k, p, (mean.b - y) * k.cbScale, p.cRange, p.cOffset);
            chroma[b * 2 + 1] = frameChainFoldedQuantize(k, p, (mean.r - y) * k.crScale, p.cRange, p.cOffset);
        }
        cOut2.write(chroma, gid);
    }

    // Anime4K's Clamp_Highlights: the luma maximum over 5 samples, along rows then columns, at the source
    // size. The picture after the networks is clamped to it (clampHighlight, in the line-art output
    // kernels), which stops their overshoot at bright edges.
    kernel void frameChainClampStatsRows(texture2d<half, access::read> src [[texture(0)]],
                                         texture2d<half, access::write> out [[texture(1)]],
                                         uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
        float m = 0.0;
        int w = int(src.get_width()) - 1;
        for (int i = -2; i <= 2; i++) {
            m = max(m, dot(float3(src.read(uint2(clamp(int(gid.x) + i, 0, w), gid.y)).rgb), clampLumaWeights));
        }
        out.write(half4(m), gid);
    }
    kernel void frameChainClampStatsColumns(texture2d<half, access::read> src [[texture(0)]],
                                            texture2d<half, access::write> out [[texture(1)]],
                                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
        float m = 0.0;
        int h = int(src.get_height()) - 1;
        for (int i = -2; i <= 2; i++) {
            m = max(m, float(src.read(uint2(gid.x, clamp(int(gid.y) + i, 0, h))).r));
        }
        out.write(half4(m), gid);
    }
    """
}
#endif
