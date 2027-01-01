#if !targetEnvironment(simulator)
import Foundation
import Testing
import CoreGraphics
import CoreMedia
import CoreVideo
import Metal
@testable import AetherEngine

private enum ChainGate {
    static var gpuAvailable: Bool {
        guard #available(macOS 26, iOS 26, tvOS 26, visionOS 26, *) else { return false }
        return MTLCreateSystemDefaultDevice() != nil
    }
}

/// AE#957 / AE#1039: the GPU frame chain and its line-art stage. The colour round trip through RGB must
/// leave 8 and 10-bit frames as they were, the picture region must be honoured, and the line-art network
/// must keep flat areas flat and edges where they are.
@Suite("Frame chain", .serialized, .offCooperativePoolOneLane, .timeLimit(.minutes(10)),
       .enabled(if: ChainGate.gpuAvailable))
struct FrameChainTests {

    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    private func chain(_ w: Int, _ h: Int, target: (Int, Int)? = nil, stages: [any FrameChainStage],
                       fusesRoundTrip: Bool = true, io: MetalFrameIO? = nil) throws -> FrameChain {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let t = target ?? (w, h)
        return try FrameChain(device: device, queue: queue, sourceWidth: w, sourceHeight: h,
                              targetWidth: t.0, targetHeight: t.1, stages: stages, fusesRoundTrip: fusesRoundTrip,
                              io: io)
    }

    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    private func whole(_ w: Int, _ h: Int) -> FrameUpscaler.PictureRegion {
        FrameUpscaler.PictureRegion(x: 0, y: 0, width: w, height: h)
    }

    @Test(arguments: [false, true])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func passThroughRoundTripKeepsTheFrame(tenBit: Bool) throws {
        let input = try ChainFrames.gradient(320, 180, tenBit: tenBit)
        let (out, _) = try chain(320, 180, stages: [PassThroughStage()]).process(input, picture: whole(320, 180))
        #expect(CVPixelBufferGetPixelFormatType(out) == CVPixelBufferGetPixelFormatType(input))
        let diff = ChainFrames.maxDifference(input, out)
        #expect(diff.y <= 1 && diff.c <= 1, "max difference Y \(diff.y), C \(diff.c) (tenBit \(tenBit))")
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func onlyThePictureRegionIsScaled() throws {
        let input = try ChainFrames.flat(320, 196, y: 126, c: 128)
        ChainFrames.paintRows(input, 0..<16, y: 235)
        let picture = FrameUpscaler.PictureRegion(x: 0, y: 16, width: 320, height: 180)
        let (out, _) = try chain(320, 180, target: (640, 360), stages: [PassThroughStage()]).process(input, picture: picture)
        #expect(CVPixelBufferGetWidth(out) == 640 && CVPixelBufferGetHeight(out) == 360)
        let range = ChainFrames.lumaRange(out)
        #expect(range.lowerBound >= 125 && range.upperBound <= 127, "Y \(range)")
    }

    /// The network adds a learned residual to the bilinear image; on a flat field there is nothing to add.
    @Test(arguments: [false, true])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func lineArtKeepsAFlatFieldFlat(tenBit: Bool) throws {
        let input = try ChainFrames.flat(480, 270, y: 126, c: 128, tenBit: tenBit)
        let (out, _) = try chain(480, 270, target: (960, 540), stages: [LineArtStage()]).process(input, picture: whole(480, 270))
        #expect(CVPixelBufferGetWidth(out) == 960 && CVPixelBufferGetHeight(out) == 540)
        let scale = tenBit ? 4 : 1
        let y = ChainFrames.lumaRange(out)
        print("[FrameChainTests] line art flat field Y \(y) (tenBit \(tenBit))")
        #expect(y.lowerBound >= (126 - 2) * scale && y.upperBound <= (126 + 2) * scale, "Y \(y)")
    }

    /// A hard vertical edge lands where the source puts it (between output columns 2e-1 and 2e) and the
    /// network sharpens it compared with a bilinear 2x, which leaves an intermediate column.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func lineArtKeepsAnEdgeInPlaceAndSharpensIt() throws {
        let input = try ChainFrames.flat(480, 270, y: 40, c: 128)
        ChainFrames.paintLuma(input) { x, _ in x < 240 ? 40 : 200 }
        let (out, _) = try chain(480, 270, target: (960, 540), stages: [LineArtStage()]).process(input, picture: whole(480, 270))
        let row = ChainFrames.lumaRow(out, 270)
        print("[FrameChainTests] line art edge columns 474...485: \(Array(row[474...485]))")
        #expect(row[470] < 60 && row[489] > 180, "far sides \(row[470]) / \(row[489])")
        #expect(row[478] < 120 && row[481] > 120, "edge between 479 and 480: \(Array(row[476...483]))")
        let bilinear = try chain(480, 270, target: (960, 540), stages: [PassThroughStage()]).process(input, picture: whole(480, 270)).0
        let soft = ChainFrames.lumaRow(bilinear, 270)
        func transition(_ r: [Int]) -> Int { r[470...489].filter { $0 > 60 && $0 < 180 }.count }
        #expect(transition(row) <= transition(soft), "transition width \(transition(row)) vs bilinear \(transition(soft))")
    }

    /// The last line-art stage at exactly 2x writes the output planes itself; that must match the general
    /// path (the 2x RGB texture, then the chain's conversion) to within rounding. The rungs cover the clamp
    /// on and off, and one residual for all channels (S, M) against one per channel (L).
    @Test(arguments: [false, true], [
        LineArtSettings(mode: .restore, size: .small), LineArtSettings(mode: .upscaleOnly, size: .small),
        LineArtSettings(mode: .restoreSoft, size: .medium), LineArtSettings(mode: .denoise, size: .large),
        LineArtSettings(mode: .upscaleOnly, size: .large),
    ])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func directLineArtOutputMatchesTheGeneralPath(tenBit: Bool, settings: LineArtSettings) throws {
        let input = try ChainFrames.gradient(480, 270, tenBit: tenBit)
        ChainFrames.paintLuma(input) { x, y in ((x / 7 + y / 5) % 9 == 0) ? 30 : 60 + x / 4 }
        let direct = LineArtStage(settings: settings)
        let (a, _) = try chain(480, 270, target: (960, 540), stages: [direct]).process(input, picture: whole(480, 270))
        #expect(direct.writesOutputDirectly)
        let general = LineArtStage(settings: settings)
        let (b, _) = try chain(480, 270, target: (960, 540), stages: [general, PassThroughStage()])
            .process(input, picture: whole(480, 270))
        #expect(!general.writesOutputDirectly)
        let diff = ChainFrames.maxDifference(a, b)
        #expect(diff.y <= 1 && diff.c <= 1, "Y \(diff.y), C \(diff.c)")
    }

    /// AE#957: a chain whose stages leave the picture alone, at its own size, runs as one kernel with no
    /// RGB texture. It must give what the two passes give, to within rounding: 320 wide takes the wide
    /// kernel (four luma samples per texel), 322 the narrow one.
    @Test(arguments: [false, true], [320, 322])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957OneKernelRoundTripMatchesTheTwoPasses(tenBit: Bool, width: Int) throws {
        let input = try ChainFrames.gradient(width, 180, tenBit: tenBit)
        ChainFrames.paintLuma(input) { x, y in ((x / 7 + y / 5) % 9 == 0) ? 30 : 60 + x / 2 }
        let fused = try chain(width, 180, stages: [PassThroughStage(), PassThroughStage()])
        let twoPass = try chain(width, 180, stages: [PassThroughStage()], fusesRoundTrip: false)
        let scaled = try chain(width, 180, target: (width * 2, 360), stages: [PassThroughStage()])
        #expect(fused.isRoundTripOnly)
        #expect(!twoPass.isRoundTripOnly)
        #expect(!scaled.isRoundTripOnly)
        let wide = FrameChain.roundTripIsWide(targetWidth: width, pictureX: 0)
        #expect(wide == (width == 320))
        let (a, _) = try fused.process(input, picture: whole(width, 180))
        let (b, _) = try twoPass.process(input, picture: whole(width, 180))
        let diff = ChainFrames.maxDifference(a, b)
        #expect(diff.y <= 1 && diff.c <= 1, "Y \(diff.y), C \(diff.c) (tenBit \(tenBit), width \(width))")
    }

    /// A picture that starts inside the frame (a crop): both one-kernel versions read from its origin and give
    /// what the two passes give. x 4 keeps the wide kernel, x 2 takes the narrow one.
    @Test(arguments: [false, true], [4, 2])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957OneKernelRoundTripHonoursThePictureOrigin(tenBit: Bool, originX: Int) throws {
        let input = try ChainFrames.gradient(336, 200, tenBit: tenBit)
        ChainFrames.paintLuma(input) { x, y in ((x / 5 + y / 7) % 8 == 0) ? 40 : 50 + (x + y) / 3 }
        let picture = FrameUpscaler.PictureRegion(x: originX, y: 8, width: 320, height: 180)
        let fused = try chain(320, 180, stages: [PassThroughStage()])
        let twoPass = try chain(320, 180, stages: [PassThroughStage()], fusesRoundTrip: false)
        let wide = FrameChain.roundTripIsWide(targetWidth: 320, pictureX: originX)
        #expect(wide == (originX == 4))
        let (a, _) = try fused.process(input, picture: picture)
        let (b, _) = try twoPass.process(input, picture: picture)
        let diff = ChainFrames.maxDifference(a, b)
        #expect(diff.y <= 1 && diff.c <= 1, "Y \(diff.y), C \(diff.c) (tenBit \(tenBit), origin x \(originX))")
    }

    /// The wide kernel reads luma four samples at a time: a picture origin off those texels takes the narrow one.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957TheWideRoundTripNeedsFourSampleAlignment() {
        let aligned = FrameChain.roundTripIsWide(targetWidth: 3840, pictureX: 0)
        let offset = FrameChain.roundTripIsWide(targetWidth: 1920, pictureX: 2)
        let narrow = FrameChain.roundTripIsWide(targetWidth: 1918, pictureX: 0)
        #expect(aligned)
        #expect(!offset)
        #expect(!narrow)
    }

    /// AE#957: a stage that declares its output's colour volume sets the frames' HDR10 metadata, and a
    /// stage after it that declares nothing keeps it. The chain's attach step writes it over the source's.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957AStagesDeclaredColorVolumeReachesTheOutput() throws {
        let fitted = HDR10StaticMetadata(maxCLL: 800, maxFALL: 300, masteringPeakNits: 800, masteringMinNits: 0.0005)
        let input = try ChainFrames.gradient(320, 180, tenBit: true)
        let source = HDR10StaticMetadata(maxCLL: 4000, maxFALL: 1000, masteringPeakNits: 4000, masteringMinNits: 0.005)
        CVBufferSetAttachment(input, kCVImageBufferContentLightLevelInfoKey, source.contentLightLevel as CFData,
                              .shouldPropagate)
        let plain = try chain(320, 180, stages: [PassThroughStage()])
        #expect(plain.outputColorVolume == .unchanged)
        let fitting = try chain(320, 180, stages: [DeclaringStage(.hdr10(fitted)), PassThroughStage()])
        #expect(fitting.outputColorVolume == .hdr10(fitted))
        let (out, _) = try fitting.process(input, picture: whole(320, 180))
        fitting.attach(from: input, to: out)
        let lightLevel = CVBufferCopyAttachment(out, kCVImageBufferContentLightLevelInfoKey, nil) as? Data
        let mastering = CVBufferCopyAttachment(out, kCVImageBufferMasteringDisplayColorVolumeKey, nil) as? Data
        #expect(lightLevel == fitted.contentLightLevel)
        #expect(mastering == fitted.masteringDisplayColorVolume)
    }

    /// AE#957: the tone map runs inside the one round-trip kernel and gives what its own pass between the two
    /// passes gives, to within rounding. 320 wide takes the wide kernel, 322 the narrow one.
    @Test(arguments: [320, 322])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957TheFusedToneMapMatchesItsOwnPass(width: Int) throws {
        let curve = try #require(BT2390ToneCurve(sourcePeakNits: 1000, targetPeakNits: 600))
        let master = HDR10StaticMetadata(maxCLL: 1000, maxFALL: 400, masteringPeakNits: 1000, masteringMinNits: 0.005)
        let input = try ChainFrames.gradient(width, 180, tenBit: true)
        // Luma 240...720 of 1023: from about 6 nit, below the 464 nit knee, to about 990 nit, above it.
        let fused = try chain(width, 180, stages: [ToneMapStage(curve: curve, source: master), PassThroughStage()])
        let twoPass = try chain(width, 180, stages: [ToneMapStage(curve: curve, source: master)], fusesRoundTrip: false)
        let twoMaps = try chain(width, 180, stages: [ToneMapStage(curve: curve, source: master),
                                                     ToneMapStage(curve: curve, source: master)])
        #expect(fused.isRoundTripOnly)
        #expect(!twoPass.isRoundTripOnly)
        #expect(!twoMaps.isRoundTripOnly, "one fused stage per kernel")
        let (a, _) = try fused.process(input, picture: whole(width, 180))
        let (b, _) = try twoPass.process(input, picture: whole(width, 180))
        let diff = ChainFrames.maxDifference(a, b)
        #expect(diff.y <= 1 && diff.c <= 1, "Y \(diff.y), C \(diff.c) (width \(width))")
        // The ramp's top is brighter than the target, so the map lowers it; the dark end is below the knee.
        let plain = try chain(width, 180, stages: [PassThroughStage()]).process(input, picture: whole(width, 180)).0
        #expect(ChainFrames.lumaRange(a).upperBound < ChainFrames.lumaRange(plain).upperBound)
        #expect(ChainFrames.lumaRange(a).lowerBound == ChainFrames.lumaRange(plain).lowerBound)
        #expect(fused.outputColorVolume == .hdr10(curve.outputMetadata(from: master)))
    }

    /// Audit GPU-204: an A10X (Apple TV 4K 1st gen) has no non-uniform threadgroups, so every kernel runs in
    /// whole groups there and its bounds guard drops the threads past the edge. A width and height off the
    /// threadgroup grid must give the picture the non-uniform dispatch gives, on each kind of chain.
    @Test(arguments: ["round trip", "two passes", "line art"])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func gpu204WholeThreadgroupsGiveTheSamePicture(kind: String) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let uniform = try #require(MetalFrameIO(device: device, nonUniformThreadgroups: false))
        let curve = try #require(BT2390ToneCurve(sourcePeakNits: 1000, targetPeakNits: 600))
        let master = HDR10StaticMetadata(maxCLL: 1000, maxFALL: 400, masteringPeakNits: 1000, masteringMinNits: 0.005)
        let (w, h) = (322, 182)
        func build(_ io: MetalFrameIO?) throws -> FrameChain {
            switch kind {
            case "round trip":
                return try chain(w, h, stages: [ToneMapStage(curve: curve, source: master)], io: io)
            case "two passes":
                return try chain(w, h, stages: [ToneMapStage(curve: curve, source: master)], fusesRoundTrip: false, io: io)
            default:
                return try chain(w, h, target: (w * 2, h * 2), stages: [LineArtStage()], io: io)
            }
        }
        let input = try ChainFrames.gradient(w, h, tenBit: true)
        let (expected, _) = try build(nil).process(input, picture: whole(w, h))
        let (got, _) = try build(uniform).process(input, picture: whole(w, h))
        let diff = ChainFrames.maxDifference(expected, got)
        #expect(diff.y == 0 && diff.c == 0, "\(kind): Y \(diff.y), C \(diff.c)")
    }

    /// Audit GPU-201: the work of a frame holds the texture cache its textures came from. The tone mapper
    /// drops or rebuilds its chain (and the chain's cache) with two frames on the GPU, and a CVMetalTexture
    /// that finalizes after its cache calls into freed memory (the FEL composer crashed that way).
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func gpu201AFramesWorkHoldsItsTextureCache() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let made = try #require(MetalFrameIO(device: device))
        let cache = made.textureCache
        var io: MetalFrameIO? = made
        var built: FrameChain? = try chain(320, 180, stages: [PassThroughStage()], io: io)
        let input = try ChainFrames.gradient(320, 180, tenBit: false)
        let encoded = try #require(try built?.encode(input, picture: whole(320, 180)))
        let textures = try #require(encoded.work.textures)
        #expect(textures.cache === cache)
        #expect(textures.count == 4, "both planes of the input and of the output")
        built = nil
        io = nil
        encoded.work.commandBuffer.commit()
        encoded.work.commandBuffer.waitUntilCompleted()
        _ = try encoded.work.finish()
        let diff = ChainFrames.maxDifference(input, encoded.output)
        #expect(diff.y <= 1 && diff.c <= 1)
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func unsupportedFormatIsRefused() throws {
        let bgra = try ChainFrames.buffer(320, 180, format: kCVPixelFormatType_32BGRA)
        #expect(throws: FrameChain.Failure.self) {
            _ = try chain(320, 180, stages: [PassThroughStage()]).process(bgra, picture: whole(320, 180))
        }
    }
}

/// The line-art plan through `FrameUpscaler`: what the session sees.
@Suite("Line-art upscaler", .serialized, .offCooperativePoolOneLane, .timeLimit(.minutes(10)),
       .enabled(if: ChainGate.gpuAvailable))
struct LineArtUpscalerTests {

    private func plan(_ w: Int, _ h: Int, sar: (Int, Int) = (1, 1), display: CGSize = CGSize(width: 3840, height: 2160)) throws -> UpscalePlan {
        try #require(UpscaleRouteDecision.makePlan(
            source: SourceGeometry(width: w, height: h, sarNum: sar.0, sarDen: sar.1),
            display: display, mlScaleFactors: { _, _ in [] }, scaler: .lineArt))
    }

    @Test(arguments: [false, true])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func fullHDGoesToUHDInTheInputFormat(tenBit: Bool) throws {
        let up = try #require(FrameUpscaler(plan: try plan(1920, 1080), frameInterval: 1.0 / 24))
        let input = try ChainFrames.gradient(1920, 1080, tenBit: tenBit)
        for _ in 0..<5 {
            let out = try #require(up.upscale(input, pts: .invalid))
            #expect(CVPixelBufferGetWidth(out) == 3840 && CVPixelBufferGetHeight(out) == 2160)
            #expect(CVPixelBufferGetPixelFormatType(out) == CVPixelBufferGetPixelFormatType(input))
            #expect(CVBufferCopyAttachment(out, kCVImageBufferYCbCrMatrixKey, nil) != nil)
        }
        #expect(up.stats.framesUpscaled == 5 && up.stats.failures == 0)
        #expect(up.delivered?.plan.scaler == .lineArt)
        print(String(format: "[LineArtUpscalerTests] 1920x1080 -> 3840x2160 (tenBit %@): mean %.2f ms, GPU %.2f ms",
                     tenBit ? "yes" : "no", up.stats.meanMs, up.stats.stageMeanMs.metalGPU))
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func otherFormatsPassThrough() throws {
        let up = try #require(FrameUpscaler(plan: try plan(1280, 720), frameInterval: 1.0 / 24))
        #expect(up.upscale(try ChainFrames.buffer(1280, 720, format: kCVPixelFormatType_32BGRA), pts: .invalid) == nil)
        #expect(!up.isDisabled)
        #expect(up.upscale(try ChainFrames.gradient(1280, 720, tenBit: false), pts: .invalid) != nil)
    }

    /// Audit GPU-203: the line-art chain's errors are `FrameChain.Failure`, which the upscaler's refusal check
    /// did not look through, so iOS background refusals counted and switched the stage off after three.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func gpu203BackgroundRefusalsNeverSwitchLineArtOff() throws {
        let up = try #require(FrameUpscaler(plan: try plan(640, 360, display: CGSize(width: 1280, height: 720)),
                                            frameInterval: 1.0 / 24))
        let input = try ChainFrames.gradient(640, 360, tenBit: false)
        up.forcedCommandBufferError = NSError(domain: MTLCommandBufferErrorDomain,
                                              code: Int(MTLCommandBufferError.Code.notPermitted.rawValue))
        for _ in 0..<6 { #expect(up.upscale(input, pts: .invalid) == nil) }
        #expect(!up.isDisabled && up.stats.failures == 0)
        up.forcedCommandBufferError = nil
        #expect(up.upscale(input, pts: .invalid) != nil)

        up.forcedCommandBufferError = NSError(domain: MTLCommandBufferErrorDomain,
                                              code: Int(MTLCommandBufferError.Code.timeout.rawValue))
        for _ in 0..<FrameUpscaler.maxConsecutiveFailures { _ = up.upscale(input, pts: .invalid) }
        #expect(up.isDisabled)
    }

    /// The ladder at 1080p: an overrun first drops the restore pass, a second one falls back to Lanczos, a
    /// third switches the stage off. Both line-art rungs are remembered.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func fullHDOverrunDropsRestoreThenFallsBackToLanczos() throws {
        FrameUpscaler.resetLineArtCostMemoryForTesting()
        defer { FrameUpscaler.resetLineArtCostMemoryForTesting() }
        let p = try plan(1920, 1080)
        let up = try #require(FrameUpscaler(plan: p, frameInterval: 0.0001))
        #expect(up.runningLineArt == LineArtSettings())
        let degraded = LockedPlan()
        up.onEvent = { if case let .degraded(plan, _, _) = $0 { degraded.set(plan) } }
        let input = try ChainFrames.gradient(1920, 1080, tenBit: false)
        for _ in 0..<48 { _ = up.upscale(input, pts: .invalid) }
        #expect(!up.isDisabled && up.runningLineArt == LineArtSettings(mode: .upscaleOnly) && up.isDegraded)
        #expect(degraded.value?.scaler == .lineArt && degraded.value?.lineArt == LineArtSettings(mode: .upscaleOnly))
        #expect(up.upscale(input, pts: .invalid) != nil, "the stage without restore delivers frames")
        for _ in 0..<47 { _ = up.upscale(input, pts: .invalid) }
        #expect(!up.isDisabled && up.plan.scaler == .lanczos && degraded.value?.scaler == .lanczos)
        #expect(up.upscale(input, pts: .invalid) != nil, "the Lanczos stage delivers frames")
        for _ in 0..<47 { _ = up.upscale(input, pts: .invalid) }
        #expect(up.isDisabled)
        // One stage's overruns are one strike each: the next stage tries again.
        let bare = LineArtSettings(mode: .upscaleOnly)
        #expect(LineArtCostMemory.overrun(covering: p, rung: LineArtSettings(), frameInterval: 0.0001) == nil)
        #expect(LineArtCostMemory.overrun(covering: p, rung: bare, frameInterval: 0.0001) == nil)
        let again = try #require(FrameUpscaler(plan: p, frameInterval: 0.0001))
        #expect(again.runningLineArt == LineArtSettings(), "one strike leaves the restore pass in")
        for _ in 0..<(48 + 48) { _ = again.upscale(input, pts: .invalid) }
        #expect(LineArtCostMemory.overrun(covering: p, rung: LineArtSettings(), frameInterval: 0.0001) != nil)
        #expect(LineArtCostMemory.overrun(covering: p, rung: bare, frameInterval: 0.0001) != nil)
    }

    /// AE#1317: a large rung that overruns steps one size down in its own mode at a time, then to the bare
    /// upscale, then leaves line art. Each step publishes the rung it runs.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func largeRungStepsDownOneSizeAtATime() throws {
        FrameUpscaler.resetLineArtCostMemoryForTesting()
        defer { FrameUpscaler.resetLineArtCostMemoryForTesting() }
        var p = try plan(640, 360)
        p.lineArt = LineArtSettings(mode: .restoreSoft, size: .large)
        let up = try #require(FrameUpscaler(plan: p, frameInterval: 0.0001))
        let degraded = LockedPlan()
        up.onEvent = { if case let .degraded(plan, _, _) = $0 { degraded.set(plan) } }
        let input = try ChainFrames.gradient(640, 360, tenBit: true)
        var seen: [LineArtSettings?] = [up.runningLineArt]
        // One budget window per rung; the frame each step's check delivers is the next window's first.
        for step in 0..<3 {
            for _ in 0..<(step == 0 ? 48 : 47) { _ = up.upscale(input, pts: .invalid) }
            seen.append(up.runningLineArt)
            #expect(degraded.value?.lineArt == up.runningLineArt)
            #expect(up.upscale(input, pts: .invalid) != nil, "each rung delivers frames")
        }
        #expect(seen == [LineArtSettings(mode: .restoreSoft, size: .large), LineArtSettings(mode: .restoreSoft, size: .medium),
                         LineArtSettings(mode: .restoreSoft, size: .small), LineArtSettings(mode: .upscaleOnly)])
        for _ in 0..<47 { _ = up.upscale(input, pts: .invalid) }
        // The bare upscale overran too: a 10-bit source leaves line art for Lanczos.
        #expect(!up.isDisabled && up.plan.scaler == .lanczos && up.runningLineArt == nil)
    }

    /// AE#1317: a mode or size asked for while playing replaces the stage, and a rung that overran here before
    /// starts one lower.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func lineArtChangesWhilePlaying() throws {
        FrameUpscaler.resetLineArtCostMemoryForTesting()
        defer { FrameUpscaler.resetLineArtCostMemoryForTesting() }
        let p = try plan(640, 360)
        let up = try #require(FrameUpscaler(plan: p, frameInterval: 1))
        let published = LockedPlan()
        up.onEvent = { if case let .firstFrame(plan, _) = $0 { published.set(plan) } }
        let input = try ChainFrames.gradient(640, 360, tenBit: false)
        #expect(up.upscale(input, pts: .invalid) != nil)

        let medium = LineArtSettings(mode: .denoise, size: .medium)
        #expect(up.requestLineArt(medium))
        #expect(up.upscale(input, pts: .invalid) != nil)
        #expect(up.runningLineArt == medium && published.value?.lineArt == medium && !up.isDegraded)

        let large = LineArtSettings(mode: .restore, size: .large)
        for _ in 0..<2 { LineArtCostMemory.record(plan: p, rung: large, frameInterval: 1, meanMs: 2000) }
        #expect(up.requestLineArt(large))
        #expect(up.upscale(input, pts: .invalid) != nil)
        #expect(up.runningLineArt == LineArtSettings(mode: .restore, size: .medium) && up.isDegraded)

        var lanczos = p
        lanczos.scaler = .lanczos
        let other = try #require(FrameUpscaler(plan: lanczos, frameInterval: 1))
        #expect(!other.requestLineArt(medium), "another scaler is a reload")
    }

    /// The stage that runs keeps delivering while the next one is built.
    @Test(.timeLimit(.minutes(3)))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func lineArtChangeLeavesNoGap() async throws {
        FrameUpscaler.resetLineArtCostMemoryForTesting()
        let up = try #require(FrameUpscaler(plan: try plan(640, 360), frameInterval: 1,
                                            buildQueue: DispatchQueue(label: "test.lineart.build")))
        let input = try ChainFrames.gradient(640, 360, tenBit: false)
        while up.upscale(input, pts: .invalid) == nil { try await Task.sleep(for: .milliseconds(5)) }
        let wanted = LineArtSettings(mode: .restoreSoft, size: .medium)
        #expect(up.requestLineArt(wanted))
        while up.runningLineArt != wanted {
            #expect(up.upscale(input, pts: .invalid) != nil)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(up.upscale(input, pts: .invalid) != nil)
    }

    /// A restore overrun earlier in the process starts the next stage that it covers without the restore pass.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aRememberedRestoreOverrunStartsWithoutIt() throws {
        FrameUpscaler.resetLineArtCostMemoryForTesting()
        defer { FrameUpscaler.resetLineArtCostMemoryForTesting() }
        let hd = try plan(1280, 720)
        LineArtCostMemory.record(plan: hd, rung: LineArtSettings(), frameInterval: 1.0 / 24, meanMs: 40)
        LineArtCostMemory.record(plan: hd, rung: LineArtSettings(), frameInterval: 1.0 / 24, meanMs: 40)
        let covered = try #require(FrameUpscaler(plan: try plan(1920, 1080), frameInterval: 1.0 / 24))
        #expect(covered.runningLineArt == LineArtSettings(mode: .upscaleOnly) && covered.isDegraded)
        let smaller = try #require(FrameUpscaler(plan: try plan(960, 540), frameInterval: 1.0 / 24))
        #expect(smaller.runningLineArt == LineArtSettings() && !smaller.isDegraded)
    }

    /// A size change into a size every rung is remembered to overrun at runs the bottom rung, as a new
    /// stage would, instead of keeping the heavy one for another budget window (AE#1317 review).
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aSizeChangeIntoACoveredSizeStartsOnTheBottomRung() throws {
        FrameUpscaler.resetLineArtCostMemoryForTesting()
        defer { FrameUpscaler.resetLineArtCostMemoryForTesting() }
        let bottom = LineArtSettings(mode: .upscaleOnly)
        let qhd = try plan(960, 540)
        LineArtCostMemory.record(plan: qhd, rung: bottom, frameInterval: 1.0 / 24, meanMs: 40)
        LineArtCostMemory.record(plan: qhd, rung: bottom, frameInterval: 1.0 / 24, meanMs: 40)
        let up = try #require(FrameUpscaler(plan: try plan(640, 360), frameInterval: 1.0 / 24))
        #expect(up.runningLineArt == LineArtSettings())
        _ = up.upscale(try ChainFrames.gradient(1280, 720, tenBit: false), pts: .invalid)
        #expect(up.runningLineArt == bottom && up.isDegraded)
    }

    /// The automatic route takes 8-bit only, so a 10-bit source below 1080p falls back to Lanczos.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func tenBitOverrunBelow1080pFallsBackToLanczos() throws {
        FrameUpscaler.resetLineArtCostMemoryForTesting()
        defer { FrameUpscaler.resetLineArtCostMemoryForTesting() }
        let up = try #require(FrameUpscaler(plan: try plan(1280, 720), frameInterval: 0.0001))
        let input = try ChainFrames.gradient(1280, 720, tenBit: true)
        for _ in 0..<96 { _ = up.upscale(input, pts: .invalid) }
        #expect(!up.isDisabled && up.plan.scaler == .lanczos)
        let out = try #require(up.upscale(input, pts: .invalid))
        #expect(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
    }

    /// Below 1080p the next best is the automatic route: VT super resolution, then Lanczos.
    @Test(.enabled(if: LineArtGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func overrunBelow1080pFallsBackToTheAutomaticScaler() throws {
        FrameUpscaler.resetLineArtCostMemoryForTesting()
        defer { FrameUpscaler.resetLineArtCostMemoryForTesting() }
        let up = try #require(FrameUpscaler(plan: try plan(960, 540), frameInterval: 0.0001))
        let fallback = LockedPlan()
        up.onEvent = { if case let .degraded(plan, _, _) = $0 { fallback.set(plan) } }
        let input = try ChainFrames.gradient(960, 540, tenBit: false)
        for _ in 0..<96 { _ = up.upscale(input, pts: .invalid) }
        #expect(!up.isDisabled)
        #expect(fallback.value?.scaler == .automatic && fallback.value?.mlScale != nil)
        #expect(up.plan.scaler == .automatic)
        #expect(up.upscale(input, pts: .invalid) != nil, "the fallback stage delivers frames")
    }

    /// After a line-art fallback a later size picks by the fallback's own rule: 720p runs Lanczos, not the
    /// automatic route with an ML pass (AE#1229).
    @Test(.enabled(if: LineArtGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aSizeAfterALineArtFallbackFollowsTheFallbacksRule() throws {
        FrameUpscaler.resetLineArtCostMemoryForTesting()
        defer { FrameUpscaler.resetLineArtCostMemoryForTesting() }
        let up = try #require(FrameUpscaler(plan: try plan(960, 540), frameInterval: 0.0001))
        let input = try ChainFrames.gradient(960, 540, tenBit: false)
        for _ in 0..<96 { _ = up.upscale(input, pts: .invalid) }
        try #require(!up.isDisabled && up.plan.scaler == .automatic)
        _ = up.upscale(try ChainFrames.gradient(1280, 720, tenBit: false), pts: .invalid)
        #expect(up.plan.scaler == .lanczos && up.plan.mlScale == nil && up.plan.sourceWidth == 1280)
    }

    /// An async switch publishes the plan it asked for. When the stage builds another one (an ML output
    /// past the target runs Lanczos alone), the install corrects the published plan.
    @Test(.enabled(if: LineArtGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func anAsyncSwitchPublishesThePlanItsStageBuilt() throws {
        FrameUpscaler.resetLineArtCostMemoryForTesting()
        FrameUpscaler.mlOutputSizeForTesting = { plan, _, _ in
            plan.sourceWidth == 944 && plan.sourceHeight == 528 ? (plan.targetWidth + 2, plan.targetHeight) : nil
        }
        defer {
            FrameUpscaler.mlOutputSizeForTesting = nil
            FrameUpscaler.resetLineArtCostMemoryForTesting()
        }
        let lineArt = try plan(944, 528)
        // The path under test: the fallback asks for the automatic route with an ML pass.
        try #require(UpscaleRouteDecision.lineArtFallback(for: lineArt, mlScaleFactors: FrameUpscaler.mlScaleFactors)?
            .mlScale != nil)
        let queue = DispatchQueue(label: "test.upscale.switch")
        let up = try #require(FrameUpscaler(plan: lineArt, frameInterval: 0.0001, buildQueue: queue))
        let degraded = LockedPlan()
        up.onEvent = { if case let .degraded(plan, _, _) = $0 { degraded.set(plan) } }
        let input = try ChainFrames.gradient(944, 528, tenBit: false)
        queue.sync {}
        for _ in 0..<96 { _ = up.upscale(input, pts: .invalid); queue.sync {} }
        try #require(!up.isDisabled)
        #expect(up.delivered?.plan.scaler == .lanczos && up.delivered?.plan.mlScale == nil)
        #expect(degraded.value?.scaler == .lanczos)
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aSizeChangeRebuildsUpToFullHD() throws {
        let up = try #require(FrameUpscaler(plan: try plan(1280, 720), frameInterval: 1.0 / 24))
        let out = try #require(up.upscale(try ChainFrames.gradient(1920, 1080, tenBit: false), pts: .invalid))
        #expect(CVPixelBufferGetWidth(out) == 3840 && up.plan.sourceWidth == 1920 && up.plan.scaler == .lineArt)
        #expect(up.upscale(try ChainFrames.gradient(2560, 1440, tenBit: false), pts: .invalid) == nil)
        #expect(!up.isDisabled)
    }

    /// AE#1363: an odd size has pipelines of its own. A stream that changes to one builds them on the build queue
    /// and frames pass through until they are in, so the decoder's thread never waits for the compile.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aChangeToAnOddSizeCompilesOffTheDecoderThread() throws {
        FrameUpscaler.resetLineArtKernelsForTesting()
        let queue = DispatchQueue(label: "test.lineArt.build")
        let up = try #require(FrameUpscaler(plan: try plan(640, 360), frameInterval: 1, buildQueue: queue))
        queue.sync {}
        _ = try #require(up.upscale(try ChainFrames.gradient(640, 360, tenBit: false), pts: .invalid))
        // Same parity, kernels compiled: rebuilt in place, no frame passes through.
        _ = try #require(up.upscale(try ChainFrames.gradient(640, 340, tenBit: false), pts: .invalid))
        let odd = try ChainFrames.gradient(639, 359, tenBit: false)
        #expect(up.upscale(odd, pts: .invalid) == nil, "the frame passes through while the odd kernels compile")
        queue.sync {}
        _ = try #require(up.upscale(odd, pts: .invalid))
        #expect(up.plan.scaler == .lineArt && up.plan.sourceWidth == 639 && !up.isDisabled)
    }
}

/// `UpscaleScaler.lanczos` on the GPU: the planes come out as the CPU reference computes them from the same
/// taps (rows, then columns, rounded to codes), in the input's format, for 2x and for other ratios.
@Suite("Lanczos upscaler", .serialized, .offCooperativePoolOneLane, .timeLimit(.minutes(10)),
       .enabled(if: ChainGate.gpuAvailable))
struct LanczosUpscalerTests {

    /// Codes of one plane (8-bit scale times 4 for 10-bit), component-interleaved per row.
    fileprivate static func plane(_ pb: CVPixelBuffer, _ plane: Int) -> (w: Int, h: Int, c: Int, values: [Double]) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let ten = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
        let c = plane == 0 ? 1 : 2
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
        let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!
        var values: [Double] = []
        values.reserveCapacity(w * h * c)
        for y in 0..<h {
            for i in 0..<(w * c) {
                let row = base.advanced(by: y * stride)
                values.append(ten ? Double(row.assumingMemoryBound(to: UInt16.self)[i] >> 6)
                                  : Double(row.assumingMemoryBound(to: UInt8.self)[i]))
            }
        }
        return (w, h, c, values)
    }

    /// The separable reference: rows, then columns, each component on its own, rounded and clamped.
    /// `offset` is the chroma plane's siting (`ChromaSiting.chromaOffset`).
    private static func reference(_ p: (w: Int, h: Int, c: Int, values: [Double]), to size: (Int, Int),
                                  maxCode: Double, offset: (x: Double, y: Double) = (0, 0)) throws -> [Double] {
        let rows = try #require(LanczosTaps(inputCount: p.w, outputCount: size.0, offset: offset.x))
        let columns = try #require(LanczosTaps(inputCount: p.h, outputCount: size.1, offset: offset.y))
        var out = [Double](repeating: 0, count: size.0 * size.1 * p.c)
        for comp in 0..<p.c {
            let wide = (0..<p.h).map { y in rows.apply((0..<p.w).map { p.values[(y * p.w + $0) * p.c + comp] }) }
            for x in 0..<size.0 {
                let column = columns.apply((0..<p.h).map { wide[$0][x] })
                for y in 0..<size.1 { out[(y * size.0 + x) * p.c + comp] = min(max(column[y].rounded(), 0), maxCode) }
            }
        }
        return out
    }

    /// A picture with hard edges in both planes, so the ringing is in the comparison too.
    fileprivate static func pattern(_ w: Int, _ h: Int, tenBit: Bool) throws -> CVPixelBuffer {
        let pb = try ChainFrames.buffer(w, h, format: tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                                              : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        for plane in 0..<2 {
            let pw = CVPixelBufferGetWidthOfPlane(pb, plane), ph = CVPixelBufferGetHeightOfPlane(pb, plane)
            let c = plane == 0 ? 1 : 2
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!
            for y in 0..<ph {
                for i in 0..<(pw * c) {
                    let x = i / c
                    let edge = (x / 5 + y / 3) % 2 == 0
                    let code = plane == 0 ? (edge ? 16 : 235) - (x * 7 + y * 3) % 9 : (edge ? 40 : 216) + i % 2 * 3
                    let row = base.advanced(by: y * stride)
                    if tenBit { row.assumingMemoryBound(to: UInt16.self)[i] = UInt16(code * 4 + (x + y) % 4) << 6 }
                    else { row.assumingMemoryBound(to: UInt8.self)[i] = UInt8(code) }
                }
            }
        }
        return pb
    }

    /// The last size spans several Lanczos output tiles (32 x 64 for luma) with partial ones at the right and bottom edge, and an
    /// odd source height (the chroma plane's last row is repeated).
    @Test(arguments: [false, true], [(64, 36, 128, 72), (48, 36, 128, 72), (62, 40, 100, 66), (300, 171, 642, 362)])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func planesMatchTheReference(tenBit: Bool, size: (Int, Int, Int, Int)) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let scaler = try LanczosPlaneScaler(device: device, queue: queue, sourceWidth: size.0, sourceHeight: size.1,
                                            targetWidth: size.2, targetHeight: size.3)
        let input = try Self.pattern(size.0, size.1, tenBit: tenBit)
        let (out, work) = try scaler.encode(input, picture: FrameUpscaler.PictureRegion(x: 0, y: 0, width: size.0,
                                                                                         height: size.1))
        work.commandBuffer.commit()
        work.commandBuffer.waitUntilCompleted()
        _ = try work.finish()
        #expect(CVPixelBufferGetPixelFormatType(out) == CVPixelBufferGetPixelFormatType(input))
        let maxCode: Double = tenBit ? 1023 : 255
        for plane in 0..<2 {
            let got = Self.plane(out, plane)
            // The pattern is untagged, so its chroma counts as left-sited.
            let want = try Self.reference(Self.plane(input, plane),
                                          to: plane == 0 ? (size.2, size.3) : (size.2 / 2, size.3 / 2), maxCode: maxCode,
                                          offset: plane == 0 ? (0, 0) : ChromaSiting.left.chromaOffset)
            let diff = zip(got.values, want).map { abs($0 - $1) }.max() ?? .infinity
            // Float on the GPU against double here: a sample on a rounding boundary may land one code off.
            #expect(diff <= 1, "plane \(plane) max difference \(diff) (tenBit \(tenBit), \(size))")
        }
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func onlyThePictureRegionIsScaled() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let input = try ChainFrames.flat(320, 196, y: 126, c: 128)
        ChainFrames.paintRows(input, 0..<16, y: 235)
        let scaler = try LanczosPlaneScaler(device: device, queue: queue, sourceWidth: 320, sourceHeight: 180,
                                            targetWidth: 640, targetHeight: 360)
        let (out, work) = try scaler.encode(input, picture: FrameUpscaler.PictureRegion(x: 0, y: 16, width: 320, height: 180))
        work.commandBuffer.commit()
        work.commandBuffer.waitUntilCompleted()
        _ = try work.finish()
        #expect(ChainFrames.lumaRange(out) == 126...126)
    }

    @Test(arguments: [false, true])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func fullHDGoesToUHDThroughTheUpscaler(tenBit: Bool) throws {
        let plan = try #require(UpscaleRouteDecision.makePlan(
            source: SourceGeometry(width: 1920, height: 1080, sarNum: 1, sarDen: 1),
            display: CGSize(width: 3840, height: 2160), mlScaleFactors: { _, _ in [] }, scaler: .lanczos))
        let up = try #require(FrameUpscaler(plan: plan, frameInterval: 1.0 / 24))
        let input = try ChainFrames.gradient(1920, 1080, tenBit: tenBit)
        for _ in 0..<5 {
            let out = try #require(up.upscale(input, pts: .invalid))
            #expect(CVPixelBufferGetWidth(out) == 3840 && CVPixelBufferGetHeight(out) == 2160)
            #expect(CVPixelBufferGetPixelFormatType(out) == CVPixelBufferGetPixelFormatType(input))
            #expect(CVBufferCopyAttachment(out, kCVImageBufferYCbCrMatrixKey, nil) != nil)
        }
        #expect(up.stats.framesUpscaled == 5 && up.stats.failures == 0)
        #expect(up.delivered?.plan.scaler == .lanczos)
        print(String(format: "[LanczosUpscalerTests] 1920x1080 -> 3840x2160 (tenBit %@): mean %.2f ms, GPU %.2f ms",
                     tenBit ? "yes" : "no", up.stats.meanMs, up.stats.stageMeanMs.metalGPU))
    }

    /// A size change picks the scaler again from the options: a 1080p-only session passes a 720p stretch
    /// through and upscales again once 1080p is back; with line art asked for, a 720p start moves to line
    /// art at 1080p, not to Lanczos.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aSizeChangeAsksTheOptionsAgain() throws {
        let display = CGSize(width: 3840, height: 2160)
        let lanczos = try #require(UpscaleRouteDecision.makePlan(
            source: SourceGeometry(width: 1920, height: 1080, sarNum: 1, sarDen: 1), display: display,
            mlScaleFactors: { _, _ in [] }, scaler: .lanczos))
        let up = try #require(FrameUpscaler(plan: lanczos, frameInterval: 1.0 / 24,
                                            sizePolicy: UpscaleSizePolicy(lowResolution: false, requested: .automatic, fullHD: true)))
        #expect(up.upscale(try ChainFrames.gradient(1920, 1080, tenBit: false), pts: .invalid) != nil)
        #expect(up.upscale(try ChainFrames.gradient(1280, 720, tenBit: false), pts: .invalid) == nil)
        #expect(!up.isDisabled)
        let back = try #require(up.upscale(try ChainFrames.gradient(1904, 800, tenBit: false), pts: .invalid))
        #expect(CVPixelBufferGetWidth(back) == 3840 && up.plan.scaler == .lanczos)

        let lineArt = try #require(UpscaleRouteDecision.makePlan(
            source: SourceGeometry(width: 1280, height: 720, sarNum: 1, sarDen: 1), display: display,
            mlScaleFactors: { _, _ in [] }, scaler: .lineArt))
        let drawn = try #require(FrameUpscaler(plan: lineArt, frameInterval: 1.0 / 24,
                                               sizePolicy: UpscaleSizePolicy(lowResolution: true, requested: .lineArt, fullHD: true)))
        _ = try #require(drawn.upscale(try ChainFrames.gradient(1920, 1080, tenBit: false), pts: .invalid))
        #expect(drawn.plan.scaler == .lineArt)
    }
}

private enum LineArtGate {
    /// VT super resolution reports support on GitHub's macOS VMs yet fails every pass, so one real pass decides.
    static let mlAvailable: Bool = {
        guard #available(macOS 26, iOS 26, tvOS 26, visionOS 26, *), ChainGate.gpuAvailable,
              let plan = UpscaleRouteDecision.makePlan(
                  source: SourceGeometry(width: 1280, height: 720, sarNum: 1, sarDen: 1),
                  display: CGSize(width: 1920, height: 1080), mlScaleFactors: FrameUpscaler.mlScaleFactors),
              plan.mlScale != nil,
              let up = FrameUpscaler(plan: plan, frameInterval: 1.0 / 24),
              let frame = try? ChainFrames.gradient(1280, 720, tenBit: false)
        else { return false }
        return up.upscale(frame, pts: .invalid) != nil
    }()
}

private final class LockedPlan: @unchecked Sendable {
    private let lock = NSLock()
    private var plan: UpscalePlan?
    func set(_ p: UpscalePlan) { lock.lock(); plan = p; lock.unlock() }
    var value: UpscalePlan? { lock.lock(); defer { lock.unlock() }; return plan }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

/// Hands its input on unchanged but declares a colour volume, as a tone mapper would.
@available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
private final class DeclaringStage: FrameChainStage {
    let outputColorVolume: FrameChainColorVolume
    init(_ volume: FrameChainColorVolume) { outputColorVolume = volume }
    func prepare(io: MetalFrameIO, kernels: FrameChainKernels, input: (Int, Int), finalTarget: (Int, Int)?) throws -> (Int, Int) {
        input
    }
    func encode(_ encoder: MTLComputeCommandEncoder, input: MTLTexture) -> MTLTexture { input }
}

/// `LoadOptions.ewaLanczos` on the GPU: both kernels (repeating ratio and any ratio) give the planes the
/// double-precision reference (`EWATaps.scale`) gives, for each filter, with anti-ringing and sigmoid.
@Suite("EWA Lanczos upscaler", .serialized, .offCooperativePoolOneLane, .timeLimit(.minutes(10)),
       .enabled(if: ChainGate.gpuAvailable))
struct EWAUpscalerTests {

    static let sizes: [(Int, Int, Int, Int)] = [
        (64, 36, 128, 72),    // 2x
        (30, 20, 90, 60),     // 3x
        (48, 36, 64, 48),     // 4/3
        (62, 40, 100, 66),    // any ratio
        (63, 41, 126, 82),    // 2x luma, odd source: any-ratio chroma (32 to 63)
        (150, 86, 300, 172),  // 2x, several threadgroups, partial ones at the right and bottom
        (150, 86, 322, 182),  // any ratio, the same
        (94, 50, 192, 102),   // a few samples off 2x: 2x to 188x100, centered, black border
    ]

    static let settings: [EWALanczosSettings] = [
        EWALanczosSettings(),
        EWALanczosSettings(filter: .ewaLanczosSharp),
        EWALanczosSettings(filter: .ewaLanczos4Sharpest),
        EWALanczosSettings(antiringing: 0.5, sigmoid: true),
    ]

    @Test(arguments: [false, true], 0..<4)
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func planesMatchTheReference(tenBit: Bool, setting: Int) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let settings = Self.settings[setting]
        let taps = EWATaps(settings)
        let maxCode = tenBit ? 1023 : 255
        // nil: the device's threadgroup memory. 16 KB: an A8 or A10X, where a plan whose tile does not fit
        // runs the any-ratio kernel.
        for size in Self.sizes {
        // By plane and component. The threadgroup limit does not change what the picture should be.
        var references: [[[Int]]] = [[], []]
        for limit in [nil, 16_384] as [Int?] {
            let scaler = try EWAPlaneScaler(device: device, queue: queue, sourceWidth: size.0, sourceHeight: size.1,
                                            targetWidth: size.2, targetHeight: size.3, settings: settings,
                                            threadgroupMemory: limit)
            let input = try LanczosUpscalerTests.pattern(size.0, size.1, tenBit: tenBit)
            let (out, work) = try scaler.encode(input, picture: FrameUpscaler.PictureRegion(
                x: 0, y: 0, width: size.0, height: size.1))
            work.commandBuffer.commit()
            work.commandBuffer.waitUntilCompleted()
            _ = try work.finish()
            #expect(CVPixelBufferGetPixelFormatType(out) == CVPixelBufferGetPixelFormatType(input))
            let pic = scaler.picture
            if size == (94, 50, 192, 102) { #expect(pic.x == 2 && pic.y == 0 && pic.width == 188 && pic.height == 100) }
            for plane in 0..<2 {
                let src = LanczosUpscalerTests.plane(input, plane)
                let got = LanczosUpscalerTests.plane(out, plane)
                let fullW = plane == 0 ? size.2 : size.2 / 2, fullH = plane == 0 ? size.3 : size.3 / 2
                let div = plane == 0 ? 1 : 2
                let px = pic.x / div, py = pic.y / div
                let ow = pic.width / div, oh = pic.height / div
                // The sigmoid is luma only, on the video range (the pattern is video range).
                var planeTaps = taps
                if plane == 1 { planeTaps = EWATaps(EWALanczosSettings(filter: settings.filter,
                                                                       antiringing: settings.antiringing)) }
                let shift = tenBit ? 4.0 : 1.0
                let (low, span) = plane == 0 && settings.sigmoid ? (16 * shift, 219 * shift) : (0, Double(maxCode))
                var worst = 0
                for comp in 0..<src.c {
                    if references[plane].count == comp {
                        let codes = (0..<(src.w * src.h)).map { Int(src.values[$0 * src.c + comp]) }
                        references[plane].append(planeTaps.scale(
                            codes, width: src.w, height: src.h, outputWidth: ow, outputHeight: oh,
                            offset: plane == 0 ? (0, 0) : ChromaSiting.left.chromaOffset,
                            maxCode: maxCode, low: low, span: span))
                    }
                    let want = references[plane][comp]
                    #expect(want.count == ow * oh)
                    for y in 0..<fullH {
                        for x in 0..<fullW {
                            let value = Int(got.values[(y * fullW + x) * src.c + comp])
                            if x >= px, x < px + ow, y >= py, y < py + oh {
                                worst = max(worst, abs(value - want[(y - py) * ow + (x - px)]))
                            } else {
                                // The border: video-range black, neutral chroma.
                                let black = Int(shift) * (plane == 0 ? 16 : 128)
                                #expect(value == black, "border at \(x),\(y) plane \(plane) is \(value)")
                                worst = max(worst, abs(value - black) > 0 ? 99 : 0)
                            }
                        }
                    }
                }
                // Float on the GPU against double here: a sample on a rounding boundary may land one code off.
                #expect(worst <= 1, "plane \(plane) max difference \(worst) (\(settings), tenBit \(tenBit), \(size), \(scaler.kernelDescription), limit \(String(describing: limit)))")
            }
        }
        }
    }

    /// A 2x plane writes two samples per texel. That changes no byte against one sample per texel, on
    /// either plane, with or without a border, and a plane whose picture starts on an odd column keeps
    /// one sample per texel.
    @Test(arguments: [false, true])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func twoSamplesPerTexelGiveTheSameBytes(tenBit: Bool) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        for settings in Self.settings {
            for size in Self.sizes {
                let input = try LanczosUpscalerTests.pattern(size.0, size.1, tenBit: tenBit)
                var planes: [[[Double]]] = []
                for paired in [true, false] {
                    let scaler = try EWAPlaneScaler(device: device, queue: queue, sourceWidth: size.0,
                                                    sourceHeight: size.1, targetWidth: size.2, targetHeight: size.3,
                                                    settings: settings, pairedWrites: paired)
                    if paired && size == (64, 36, 128, 72) {
                        #expect(scaler.kernelDescription == "luma repeating 2x2, paired, chroma repeating 2x2, paired")
                    }
                    if paired && size == (94, 50, 192, 102) {
                        // The picture starts at column 2, so CbCr starts at column 1.
                        #expect(scaler.kernelDescription == "luma repeating 2x2, paired, chroma repeating 2x2")
                    }
                    let (out, work) = try scaler.encode(input, picture: FrameUpscaler.PictureRegion(
                        x: 0, y: 0, width: size.0, height: size.1))
                    work.commandBuffer.commit()
                    work.commandBuffer.waitUntilCompleted()
                    _ = try work.finish()
                    planes.append([LanczosUpscalerTests.plane(out, 0).values, LanczosUpscalerTests.plane(out, 1).values])
                }
                #expect(planes[0] == planes[1], "\(settings), tenBit \(tenBit), \(size)")
            }
        }
    }

    /// Reading four luma samples or two CbCr samples per texel changes no byte against reading one, on either
    /// plane. A width that does not divide by the view's samples, or a picture that starts inside a texel,
    /// takes a narrower view.
    @Test(arguments: [false, true])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func severalSourceSamplesPerTexelGiveTheSameBytes(tenBit: Bool) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        // Source, target, the picture's first column and row in the frame, samples per texel read.
        let cases: [(size: (Int, Int, Int, Int), at: (Int, Int), luma: Int, chroma: Int)] = [
            ((64, 36, 128, 72), (0, 0), 4, 2),
            ((64, 36, 192, 108), (0, 0), 4, 2),
            ((48, 36, 72, 54), (0, 0), 4, 2),
            ((300, 172, 600, 344), (0, 0), 4, 2),
            ((62, 40, 124, 80), (0, 0), 2, 1),     // CbCr is 31 samples wide
            ((63, 41, 126, 82), (0, 0), 1, 1),
            ((94, 50, 192, 102), (0, 0), 2, 1),    // snapped, with a border
            ((64, 36, 256, 144), (0, 0), 1, 1),    // 4x keeps one
            ((64, 36, 128, 72), (4, 2), 4, 2),
            ((64, 36, 128, 72), (2, 2), 1, 1),
            ((64, 36, 128, 72), (6, 0), 1, 1),
        ]
        for settings in Self.settings {
            for c in cases {
                // Content right of and below the picture too, so an edge that reads past it shows.
                let input = try LanczosUpscalerTests.pattern(c.size.0 + (c.at == (0, 0) ? 0 : 16),
                                                             c.size.1 + (c.at == (0, 0) ? 0 : 8), tenBit: tenBit)
                var planes: [[[Double]]] = []
                for wide in [true, false] {
                    let scaler = try EWAPlaneScaler(device: device, queue: queue, sourceWidth: c.size.0,
                                                    sourceHeight: c.size.1, targetWidth: c.size.2,
                                                    targetHeight: c.size.3, settings: settings, wideReads: wide)
                    let (out, work) = try scaler.encode(input, picture: FrameUpscaler.PictureRegion(
                        x: c.at.0, y: c.at.1, width: c.size.0, height: c.size.1))
                    work.commandBuffer.commit()
                    work.commandBuffer.waitUntilCompleted()
                    _ = try work.finish()
                    #expect(scaler.lastSourceLanes == (wide ? (c.luma, c.chroma) : (1, 1)), "\(c), wide \(wide)")
                    planes.append([LanczosUpscalerTests.plane(out, 0).values, LanczosUpscalerTests.plane(out, 1).values])
                }
                #expect(planes[0] == planes[1], "\(settings), tenBit \(tenBit), \(c)")
            }
        }
    }

    private func ewaPlan(_ w: Int, _ h: Int) throws -> UpscalePlan {
        var plan = try #require(UpscaleRouteDecision.makePlan(
            source: SourceGeometry(width: w, height: h, sarNum: 1, sarDen: 1),
            display: CGSize(width: 3840, height: 2160), mlScaleFactors: { _, _ in [] }, scaler: .lanczos))
        plan.ewa = EWALanczosSettings()
        return plan
    }

    /// EWA that overruns falls back to the separable Lanczos-3 on the same geometry and is remembered; the
    /// separable stage overrunning in turn switches the stage off.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func anOverrunFallsBackToSeparableLanczos() throws {
        FrameUpscaler.resetEWACostMemoryForTesting()
        defer { FrameUpscaler.resetEWACostMemoryForTesting() }
        let p = try ewaPlan(1920, 1080)
        let up = try #require(FrameUpscaler(plan: p, frameInterval: 0.0001))
        let degraded = LockedPlan()
        up.onEvent = { if case let .degraded(plan, _, _) = $0 { degraded.set(plan) } }
        let input = try ChainFrames.gradient(1920, 1080, tenBit: true)
        #expect(up.upscale(input, pts: .invalid) != nil)
        #expect(up.delivered?.plan.ewa == EWALanczosSettings())
        for _ in 0..<47 { _ = up.upscale(input, pts: .invalid) }
        #expect(!up.isDisabled && up.isDegraded)
        #expect(up.plan.scaler == .lanczos && up.plan.ewa == nil && degraded.value?.ewa == nil)
        #expect(up.upscale(input, pts: .invalid) != nil, "the separable stage delivers frames")
        for _ in 0..<47 { _ = up.upscale(input, pts: .invalid) }
        #expect(up.isDisabled)
        // One overrun costs this stage only; a second one is remembered for later plans.
        #expect(EWACostMemory.overrun(covering: p, settings: EWALanczosSettings(), frameInterval: 0.0001) == nil)
        FrameUpscaler.recordEWAOverrunForTesting(p, frameInterval: 0.0001)
        #expect(EWACostMemory.overrun(covering: p, settings: EWALanczosSettings(), frameInterval: 0.0001) != nil)
    }

    /// An A10X hung for 5.5 s per frame here: the first GPU fault ends EWA for the process, the separable
    /// stage takes over, and neither a later stage nor a later size runs EWA again.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aGPUHangEndsEWAAtOnce() throws {
        FrameUpscaler.resetEWAFaultMemoryForTesting()
        defer { FrameUpscaler.resetEWAFaultMemoryForTesting() }
        let p = try ewaPlan(1920, 1080)
        let policy = UpscaleSizePolicy(lowResolution: false, requested: .automatic, fullHD: true,
                                       ewa: EWALanczosSettings())
        let up = try #require(FrameUpscaler(plan: p, frameInterval: 1.0 / 24, sizePolicy: policy))
        let input = try ChainFrames.gradient(1920, 1080, tenBit: false)
        #expect(up.upscale(input, pts: .invalid) != nil)
        up.forcedCommandBufferError = NSError(domain: MTLCommandBufferErrorDomain,
                                              code: Int(MTLCommandBufferError.Code.internal.rawValue))
        #expect(up.upscale(input, pts: .invalid) == nil)
        up.forcedCommandBufferError = nil
        #expect(!up.isDisabled && up.isDegraded && up.plan.scaler == .lanczos && up.plan.ewa == nil)
        #expect(up.upscale(input, pts: .invalid) != nil, "the separable stage delivers frames")
        _ = try #require(up.upscale(try ChainFrames.gradient(1916, 1036, tenBit: false), pts: .invalid))
        #expect(up.plan.ewa == nil)
        #expect(!FrameUpscaler.runsEWA(on: MTLCreateSystemDefaultDevice()))
        let later = try #require(FrameUpscaler(plan: p, frameInterval: 1.0 / 24, sizePolicy: policy))
        #expect(later.upscale(input, pts: .invalid) != nil)
        #expect(later.plan.ewa == nil)
    }

    /// A frame that comes back without an error but took over a second is a hang as well, for EWA only.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aVerySlowEWAFrameCountsAsAHang() throws {
        let ewa = try ewaPlan(1920, 1080)
        var separable = ewa
        separable.ewa = nil
        var slow = FrameUpscaler.StageTimes(), fine = FrameUpscaler.StageTimes()
        slow.metalGPU = 5500
        fine.metalGPU = 40
        #expect(FrameUpscaler.ewaHang(plan: ewa, times: slow, error: nil) != nil)
        #expect(FrameUpscaler.ewaHang(plan: ewa, times: fine, error: nil) == nil)
        #expect(FrameUpscaler.ewaHang(plan: separable, times: slow, error: nil) == nil)
        #expect(FrameUpscaler.ewaHang(plan: ewa, times: fine, error: NSError(domain: NSCocoaErrorDomain, code: 1)) == nil)
    }

    /// A hang another stage recorded reaches a stage that already runs EWA (one parked for a zoom comes back
    /// this way): its next frame goes out of the separable stage.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aRunningEWAStageFollowsARecordedHang() throws {
        FrameUpscaler.resetEWAFaultMemoryForTesting()
        defer { FrameUpscaler.resetEWAFaultMemoryForTesting() }
        let up = try #require(FrameUpscaler(plan: try ewaPlan(1920, 1080), frameInterval: 1.0 / 24))
        let input = try ChainFrames.gradient(1920, 1080, tenBit: false)
        #expect(up.upscale(input, pts: .invalid) != nil && up.plan.ewa != nil)
        EWAFaultMemory.record()
        #expect(up.upscale(input, pts: .invalid) != nil)
        #expect(up.plan.ewa == nil && up.isDegraded && !up.isDisabled)
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func ewaNeedsAnA11OrAMac() {
        #expect(!FrameUpscaler.supportsEWA(apple4: false, mac2: false))
        #expect(FrameUpscaler.supportsEWA(apple4: true, mac2: false))
        #expect(FrameUpscaler.supportsEWA(apple4: false, mac2: true))
        #expect(!FrameUpscaler.runsEWA(on: nil))
    }

    /// A size change keeps EWA for the new Lanczos plan, and the 2x stage delivers the target size.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aSizeChangeKeepsEWA() throws {
        let up = try #require(FrameUpscaler(plan: try ewaPlan(1920, 1080), frameInterval: 1.0 / 24,
                                            sizePolicy: UpscaleSizePolicy(lowResolution: false, requested: .automatic,
                                                                          fullHD: true, ewa: EWALanczosSettings())))
        let first = try #require(up.upscale(try ChainFrames.gradient(1920, 1080, tenBit: false), pts: .invalid))
        #expect(CVPixelBufferGetWidth(first) == 3840 && CVPixelBufferGetHeight(first) == 2160)
        let cropped = try #require(up.upscale(try ChainFrames.gradient(1916, 1036, tenBit: false), pts: .invalid))
        #expect(CVPixelBufferGetWidth(cropped) == 3840 && CVPixelBufferGetHeight(cropped) == 2076)
        #expect(up.plan.ewa == EWALanczosSettings() && up.plan.sourceWidth == 1916)
    }

    /// With a build queue, a size change that needs EWA builds it there (its kernel compiles at runtime), and
    /// frames pass through until it is in.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aSizeChangeBuildsEWAOffTheDecoderThread() throws {
        let queue = DispatchQueue(label: "test.ewa.build")
        let up = try #require(FrameUpscaler(plan: try ewaPlan(1920, 1080), frameInterval: 1.0 / 24, buildQueue: queue,
                                            sizePolicy: UpscaleSizePolicy(lowResolution: false, requested: .automatic,
                                                                          fullHD: true, ewa: EWALanczosSettings())))
        queue.sync {}
        _ = try #require(up.upscale(try ChainFrames.gradient(1920, 1080, tenBit: false), pts: .invalid))
        let crop = try ChainFrames.gradient(1916, 1036, tenBit: false)
        #expect(up.upscale(crop, pts: .invalid) == nil, "the frame passes through while EWA builds")
        queue.sync {}
        let cropped = try #require(up.upscale(crop, pts: .invalid))
        #expect(CVPixelBufferGetWidth(cropped) == 3840 && up.plan.ewa == EWALanczosSettings())
    }

    /// A live channel that starts on an SD subchannel runs the separable stage there and EWA once it moves
    /// to HD, and goes back to the separable stage for SD again.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func anSDStartRunsEWAOnceTheChannelMovesToHD() throws {
        FrameUpscaler.resetEWACostMemoryForTesting()
        defer { FrameUpscaler.resetEWACostMemoryForTesting() }
        var sd = try #require(UpscaleRouteDecision.makePlan(
            source: SourceGeometry(width: 720, height: 480, sarNum: 32, sarDen: 27),
            display: CGSize(width: 3840, height: 2160), mlScaleFactors: { _, _ in [] }, scaler: .lanczos))
        sd.ewa = sd.ewaIfRepeating(EWALanczosSettings())
        #expect(sd.ewa == nil)
        let up = try #require(FrameUpscaler(plan: sd, frameInterval: 1.0 / 30,
                                            sizePolicy: UpscaleSizePolicy(lowResolution: true, requested: .lanczos,
                                                                          fullHD: true, ewa: EWALanczosSettings())))
        _ = try #require(up.upscale(try ChainFrames.gradient(720, 480, tenBit: false), pts: .invalid))
        #expect(up.plan.ewa == nil)
        let hd = try #require(up.upscale(try ChainFrames.gradient(1920, 1080, tenBit: false), pts: .invalid))
        #expect(CVPixelBufferGetWidth(hd) == 3840 && up.plan.ewa == EWALanczosSettings())
        _ = try #require(up.upscale(try ChainFrames.gradient(720, 480, tenBit: false), pts: .invalid))
        #expect(up.plan.ewa == nil)
    }
}

/// #957: the picture processing stage as the session runs it: a PQ frame is tone mapped and goes out with
/// the target's metadata; what it does not apply to passes through; HDR10+ and an overrun switch it off.
@Suite("Picture processing stage (#957)", .serialized, .offCooperativePoolOneLane, .timeLimit(.minutes(10)),
       .enabled(if: ChainGate.gpuAvailable))
struct FrameToneMapperTests {

    private static let master = HDR10StaticMetadata(maxCLL: 1000, maxFALL: 400, masteringPeakNits: 1000,
                                                    masteringMinNits: 0.005)

    private func plan() throws -> VideoProcessingPlan {
        try #require(VideoProcessingRouteDecision.decide(
            options: VideoProcessingOptions(targetPeakNits: 600), osSupportsStage: true, isPQ: true,
            isDolbyVision: false, carriesHDR10Plus: false, displayTakesHDR10: true, declared: Self.master,
            width: 320, height: 180, isFourTwoZero: true, wirelessAirPlayRoute: false, demuxedAudioLive: false).plan)
    }

    /// A 10-bit ramp from about 6 to about 990 nit, tagged PQ, with `metadata` attached when given.
    private func frame(pq: Bool = true, metadata: HDR10StaticMetadata? = master) throws -> CVPixelBuffer {
        let pb = try ChainFrames.gradient(320, 180, tenBit: true)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey,
                              pq ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2,
                              .shouldPropagate)
        if let metadata {
            CVBufferSetAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey,
                                  metadata.masteringDisplayColorVolume as CFData, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferContentLightLevelInfoKey,
                                  metadata.contentLightLevel as CFData, .shouldPropagate)
        }
        return pb
    }

    private static func metadata(of pb: CVPixelBuffer) -> HDR10StaticMetadata? {
        HDR10StaticMetadata(
            masteringDisplayColorVolume: CVBufferCopyAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey, nil) as? Data,
            contentLightLevel: CVBufferCopyAttachment(pb, kCVImageBufferContentLightLevelInfoKey, nil) as? Data)
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957APQFrameIsMappedAndSaysTheTarget() throws {
        let plan = try plan()
        let stage = FrameToneMapper(plan: plan, frameInterval: 1.0 / 24)
        let input = try frame()
        let output = try #require(stage.process(input, pts: CMTime(value: 0, timescale: 24), carriesHDR10Plus: false))
        #expect(ChainFrames.lumaRange(output).upperBound < ChainFrames.lumaRange(input).upperBound)
        #expect(ChainFrames.lumaRange(output).lowerBound == ChainFrames.lumaRange(input).lowerBound)
        #expect(Self.metadata(of: output) == plan.curve.outputMetadata(from: Self.master))
        #expect(stage.delivered == VideoProcessingStatus(stages: [.toneMap], sourcePeakNits: 1000, sourcePeak: .mastering,
                                                         targetPeakNits: 600))
        #expect(stage.disabledReason == nil)
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957AFrameWithoutMetadataUsesTheSourcesDeclaration() throws {
        let plan = try plan()
        let stage = FrameToneMapper(plan: plan, frameInterval: 1.0 / 24)
        let output = try #require(stage.process(try frame(metadata: nil), pts: .zero, carriesHDR10Plus: false))
        #expect(Self.metadata(of: output) == plan.curve.outputMetadata(from: Self.master))
    }

    /// A frame whose own metadata gives another peak rebuilds the curve, and the status follows it.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957AFrameWithItsOwnPeakRepublishesTheStatus() throws {
        let stage = FrameToneMapper(plan: try plan(), frameInterval: 1.0 / 24)
        let events = EventBox()
        stage.onEvent = { events.append($0) }
        #expect(stage.process(try frame(), pts: .zero, carriesHDR10Plus: false) != nil)
        #expect(stage.process(try frame(), pts: .zero, carriesHDR10Plus: false) != nil)
        let brighter = HDR10StaticMetadata(maxCLL: 1500, maxFALL: 400, masteringPeakNits: 4000, masteringMinNits: 0.005)
        #expect(stage.process(try frame(metadata: brighter), pts: .zero, carriesHDR10Plus: false) != nil)
        #expect(stage.delivered == VideoProcessingStatus(stages: [.toneMap], sourcePeakNits: 1500, sourcePeak: .maxCLL,
                                                         targetPeakNits: 600))
        #expect(events.count(where: { if case .processed = $0 { true } else { false } }) == 2,
                "the first frame and the rebuild, not every frame")
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957WhatTheStageDoesNotApplyToPassesThrough() throws {
        let stage = FrameToneMapper(plan: try plan(), frameInterval: 1.0 / 24)
        #expect(stage.process(try frame(pq: false), pts: .zero, carriesHDR10Plus: false) == nil)
        let dim = HDR10StaticMetadata(maxCLL: 500, maxFALL: 200, masteringPeakNits: 500, masteringMinNits: 0.005)
        #expect(stage.process(try frame(metadata: dim), pts: .zero, carriesHDR10Plus: false) == nil)
        #expect(stage.disabledReason == nil, "passing a frame through is no failure")
        #expect(stage.process(try frame(), pts: .zero, carriesHDR10Plus: false) != nil)
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957HDR10PlusSwitchesItOffForGood() throws {
        let stage = FrameToneMapper(plan: try plan(), frameInterval: 1.0 / 24)
        #expect(stage.process(try frame(), pts: .zero, carriesHDR10Plus: true) == nil)
        #expect(stage.disabled?.cause == .hdr10Plus)
        #expect(stage.process(try frame(), pts: .zero, carriesHDR10Plus: false) == nil)
    }

    /// A frame interval no frame can meet: the 48-frame window fills, its mean is over 90% of it, and the
    /// stage switches itself off once, with the reason.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957ASustainedOverrunSwitchesItOff() throws {
        let stage = FrameToneMapper(plan: try plan(), frameInterval: 1e-6)
        let events = EventBox()
        stage.onEvent = { events.append($0) }
        let input = try frame()
        for _ in 0 ..< FrameToneMapper.budgetWindow - 1 {
            #expect(stage.process(input, pts: .invalid, carriesHDR10Plus: false) != nil)
        }
        #expect(stage.disabledReason == nil)
        _ = stage.process(input, pts: .invalid, carriesHDR10Plus: false)
        #expect(stage.disabled?.cause == .overrun)
        #expect(stage.disabledReason?.hasPrefix("over budget") == true)
        #expect(stage.process(input, pts: .invalid, carriesHDR10Plus: false) == nil)
        #expect(events.count(where: { if case .disabled = $0 { true } else { false } }) == 1)
        #expect(events.count(where: { if case .processed = $0 { true } else { false } }) == 1)
    }

    /// Audit GPU-201: a frame with its own metadata rebuilds the chain while the two frames before it are
    /// still on the GPU, which releases the old chain and its texture cache under them. Their work holds
    /// that cache now, so they complete and deliver their picture.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func gpu201ARebuildWithFramesInFlightDeliversThem() throws {
        let stage = FrameToneMapper(plan: try plan(), frameInterval: 1.0 / 24)
        var inFlight: [(EncodedGPUWork, @Sendable (Double) -> CVPixelBuffer?)] = []
        for metadata in [Self.master, Self.master,
                         HDR10StaticMetadata(maxCLL: 1500, maxFALL: 400, masteringPeakNits: 4000, masteringMinNits: 0.005)] {
            guard case let .gpu(work, complete) = stage.begin(try frame(metadata: metadata), pts: .zero,
                                                               carriesHDR10Plus: false) else {
                Issue.record("a PQ frame above the target goes to the GPU")
                return
            }
            inFlight.append((work, complete))
        }
        for (work, complete) in inFlight {
            work.commandBuffer.commit()
            work.commandBuffer.waitUntilCompleted()
            #expect(complete(0) != nil)
        }
        inFlight.removeAll()
        #expect(stage.disabled == nil && stage.stats.framesProcessed == 3)
    }

    /// Audit GPU-203: iOS refuses GPU work in the background with `notPermitted`. The chain wraps that in its
    /// own error, which the check did not look through, so three refused frames switched the stage off and
    /// the engine latched the title as failed for the process. Any other error still does after three.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func gpu203BackgroundRefusalsNeverSwitchItOff() throws {
        let stage = FrameToneMapper(plan: try plan(), frameInterval: 1.0 / 24)
        let input = try frame()
        stage.forcedCommandBufferError = NSError(domain: MTLCommandBufferErrorDomain,
                                                 code: Int(MTLCommandBufferError.Code.notPermitted.rawValue))
        for _ in 0..<6 { #expect(stage.process(input, pts: .invalid, carriesHDR10Plus: false) == nil) }
        #expect(stage.disabled == nil && stage.stats.failures == 0)
        stage.forcedCommandBufferError = nil
        #expect(stage.process(input, pts: .invalid, carriesHDR10Plus: false) != nil)

        stage.forcedCommandBufferError = NSError(domain: MTLCommandBufferErrorDomain,
                                                 code: Int(MTLCommandBufferError.Code.timeout.rawValue))
        for _ in 0..<FrameToneMapper.maxConsecutiveFailures {
            #expect(stage.process(input, pts: .invalid, carriesHDR10Plus: false) == nil)
        }
        #expect(stage.disabled?.cause == .failures)
    }

    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    private final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [FrameToneMapper.Event] = []
        func append(_ e: FrameToneMapper.Event) { lock.lock(); events.append(e); lock.unlock() }
        func count(where match: (FrameToneMapper.Event) -> Bool) -> Int {
            lock.lock(); defer { lock.unlock() }
            return events.filter(match).count
        }
    }
}

/// 8-bit (420v) and 10-bit (x420) BT.709 video-range test frames. 10-bit samples sit in the high bits of 16.
private enum ChainFrames {
    struct Failure: Error {}

    static func buffer(_ w: Int, _ h: Int, format: OSType) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                      kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, format, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pb else { throw Failure() }
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return pb
    }

    private static func isTenBit(_ pb: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    }

    /// Writes 8-bit-scale codes; a 10-bit frame gets them times 4.
    private static func fill(_ pb: CVPixelBuffer, y: (Int, Int) -> Int, c: (Int, Int) -> (Int, Int)) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let ten = isTenBit(pb)
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
            for row in 0..<h {
                for x in 0..<w {
                    let values = plane == 0 ? [y(x, row)] : { let v = c(x, row); return [v.0, v.1] }()
                    for (i, v) in values.enumerated() {
                        let index = x * values.count + i
                        if ten {
                            base.advanced(by: row * stride).assumingMemoryBound(to: UInt16.self)[index] = UInt16(v) << 6
                        } else {
                            base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)[index] = UInt8(v)
                        }
                    }
                }
            }
        }
    }

    static func gradient(_ w: Int, _ h: Int, tenBit: Bool) throws -> CVPixelBuffer {
        let pb = try buffer(w, h, format: tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                                 : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let s = tenBit ? 4 : 1
        fill(pb, y: { x, _ in (60 + x * 120 / max(w - 1, 1)) * s },
             c: { x, row in ((120 + row * 16 / max(h / 2 - 1, 1)) * s, (136 - x * 16 / max(w / 2 - 1, 1)) * s) })
        return pb
    }

    static func flat(_ w: Int, _ h: Int, y: Int, c: Int, tenBit: Bool = false) throws -> CVPixelBuffer {
        let pb = try buffer(w, h, format: tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                                 : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let s = tenBit ? 4 : 1
        fill(pb, y: { _, _ in y * s }, c: { _, _ in (c * s, c * s) })
        return pb
    }

    static func paintLuma(_ pb: CVPixelBuffer, _ value: (Int, Int) -> Int) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<CVPixelBufferGetHeight(pb) {
            for x in 0..<CVPixelBufferGetWidth(pb) { p[y * stride + x] = UInt8(value(x, y)) }
        }
    }

    static func paintRows(_ pb: CVPixelBuffer, _ rows: Range<Int>, y value: Int) {
        paintLuma(pb) { _, y in rows.contains(y) ? value : sample(pb, plane: 0, x: 0, y: y) }
    }

    private static func sample(_ pb: CVPixelBuffer, plane: Int, x: Int, y: Int, component: Int = 0, components: Int = 1) -> Int {
        let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
        let index = x * components + component
        if isTenBit(pb) {
            return Int(base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)[index] >> 6)
        }
        return Int(base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)[index])
    }

    static func lumaRange(_ pb: CVPixelBuffer) -> ClosedRange<Int> {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        var lo = Int.max, hi = Int.min
        for y in 0..<CVPixelBufferGetHeight(pb) {
            for x in 0..<CVPixelBufferGetWidth(pb) {
                let v = sample(pb, plane: 0, x: x, y: y)
                lo = min(lo, v); hi = max(hi, v)
            }
        }
        return lo...hi
    }

    static func lumaRow(_ pb: CVPixelBuffer, _ row: Int) -> [Int] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        return (0..<CVPixelBufferGetWidth(pb)).map { sample(pb, plane: 0, x: $0, y: row) }
    }

    /// Largest absolute difference per plane between two frames of the same size and format.
    static func maxDifference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> (y: Int, c: Int) {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly); CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        var dy = 0, dc = 0
        for y in 0..<CVPixelBufferGetHeight(a) {
            for x in 0..<CVPixelBufferGetWidth(a) {
                dy = max(dy, abs(sample(a, plane: 0, x: x, y: y) - sample(b, plane: 0, x: x, y: y)))
            }
        }
        for y in 0..<CVPixelBufferGetHeightOfPlane(a, 1) {
            for x in 0..<CVPixelBufferGetWidthOfPlane(a, 1) {
                for k in 0..<2 {
                    dc = max(dc, abs(sample(a, plane: 1, x: x, y: y, component: k, components: 2)
                                     - sample(b, plane: 1, x: x, y: y, component: k, components: 2)))
                }
            }
        }
        return (dy, dc)
    }
}
#endif
