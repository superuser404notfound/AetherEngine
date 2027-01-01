import Testing
import CoreGraphics
import AetherLibavutil
@testable import AetherEngine

@Suite("Upscale route decision")
struct UpscaleRouteDecisionTests {

    private static func defaultFactors(_ w: Int, _ h: Int) -> [Float] { w <= 960 ? [1.5, 2] : (w <= 1280 ? [1.5] : []) }

    private func decide(
        preference: Bool = true, os: Bool = true,
        source: SourceGeometry = SourceGeometry(width: 960, height: 540, sarNum: 1, sarDen: 1),
        sdr: Bool = true, dv: Bool = false, eightBit: Bool = true,
        display: CGSize = CGSize(width: 3840, height: 2160),
        airPlay: Bool = false, demuxedLive: Bool = false,
        factors: (Int, Int) -> [Float] = UpscaleRouteDecisionTests.defaultFactors,
        failedEarlier: (UpscalePlan) -> Bool = { _ in false }
    ) -> UpscaleRouteDecision {
        UpscaleRouteDecision.decide(
            preference: preference, osSupportsStage: os,
            source: source, isSDR: sdr, isDolbyVision: dv, isEightBit420: eightBit, display: display,
            wirelessAirPlayRoute: airPlay, demuxedAudioLive: demuxedLive, mlScaleFactors: factors,
            stageFailedEarlier: failedEarlier)
    }

    private func geo(_ w: Int, _ h: Int, _ n: Int = 1, _ d: Int = 1) -> SourceGeometry {
        SourceGeometry(width: w, height: h, sarNum: n, sarDen: d)
    }

    @Test func offByDefaultLogsNothing() {
        let d = decide(preference: false)
        #expect(d == .notTaken(.preferenceOff))
        #expect(d.logLine == nil)
    }

    @Test func ntscDVDGets2xThenLanczos() throws {
        let decision = decide(source: geo(720, 480, 8, 9))
        let plan = try #require(decision.plan)
        #expect(plan.scaler == .automatic && plan.mlScale == 2)
        #expect(plan.mlOutputWidth == 1440 && plan.mlOutputHeight == 960)
        #expect(plan.targetWidth == 2880 && plan.targetHeight == 2160)
        #expect(plan.needsFinalScale)
        #expect(decision.logLine == "[Upscale] taken: 720x480 -> 2880x2160 (ML 2x to 1440x960, then Lanczos)")
    }

    @Test func palDVDWideKeepsDisplayAspect() throws {
        let plan = try #require(decide(source: geo(720, 576, 64, 45)).plan)
        #expect(plan.targetWidth == 3840 && plan.targetHeight == 2160)
    }

    @Test func qhdGets2xThenLanczos() throws {
        let plan = try #require(decide().plan)
        #expect(plan.mlScale == 2)
        #expect(plan.mlOutputWidth == 1920 && plan.mlOutputHeight == 1080)
        #expect(plan.targetWidth == 3840 && plan.targetHeight == 2160)
        #expect(plan.displayWidth == 3840 && plan.displayHeight == 2160)
    }

    /// AE#1229: above SD the automatic route scales with Lanczos, no ML pass. 720p scored
    /// 20 VMAF NEG above the ML chain on clean frames and 9 above at CRF 20, at a tenth of the cost.
    @Test func hd720GetsLanczos() throws {
        for s in [geo(1280, 720), geo(1280, 536), geo(1024, 578), geo(1025, 576)] {
            let plan = try #require(decide(source: s).plan)
            #expect(plan.scaler == .lanczos && plan.mlScale == nil && !plan.needsFinalScale)
        }
        #expect(decide(source: geo(1280, 720), factors: { _, _ in [] }).plan?.scaler == .lanczos)
        for s in [geo(1024, 576), geo(720, 576, 64, 45), geo(720, 480, 32, 27)] {
            #expect(decide(source: s).plan?.scaler == .automatic)
        }
    }

    @Test func qhdOnA1080pDisplayIsMLOnly() throws {
        let plan = try #require(decide(display: CGSize(width: 1920, height: 1080)).plan)
        #expect(plan.mlOutputWidth == 1920 && plan.mlOutputHeight == 1080)
        #expect(plan.targetWidth == 1920 && plan.targetHeight == 1080)
        #expect(!plan.needsFinalScale)
    }

    /// Without an ML factor (an A12, or VT refused here before) SD runs Lanczos alone: after the ML pass
    /// the route finishes with Lanczos anyway, and on its own Lanczos scored what MetalFX did (46.0
    /// against 46.1 VMAF NEG on MPEG-2 DVD frames) at a quarter of the cost.
    @Test func noMLFactorRunsLanczosAlone() throws {
        let decision = decide(source: geo(720, 480, 8, 9), factors: { _, _ in [] })
        let plan = try #require(decision.plan)
        #expect(plan.scaler == .lanczos && plan.mlScale == nil && plan.ewa == nil)
        #expect(plan.mlOutputWidth == 2880 && plan.mlOutputHeight == 2160)
        #expect(plan.targetWidth == 2880 && plan.targetHeight == 2160)
        #expect(decision.logLine == "[Upscale] taken: 720x480 -> 2880x2160 (Lanczos)")
        // SD stays separable even where the ratio repeats (960x540 to 4K is 4x); EWA is for 720p and up.
        let ewa = UpscaleRouteDecision.decide(
            preference: true, osSupportsStage: true, source: geo(960, 540), isSDR: true, isDolbyVision: false,
            isEightBit420: true, display: CGSize(width: 3840, height: 2160), wirelessAirPlayRoute: false,
            demuxedAudioLive: false, mlScaleFactors: { _, _ in [] }, ewa: EWALanczosSettings())
        #expect(ewa.plan?.scaler == .lanczos && ewa.plan?.ewa == nil)
    }

    /// The simulator builds no stage. The automatic route is refused there, as it was while it needed
    /// MetalFX; Lanczos and line art keep the route they had there.
    @Test func theSimulatorRefusesOnlyTheAutomaticRoute() {
        let sd = UpscaleRouteDecision.decide(
            preference: true, osSupportsStage: true, buildsAutomaticStage: false, source: geo(720, 480, 8, 9),
            isSDR: true, isDolbyVision: false, isEightBit420: true, display: CGSize(width: 3840, height: 2160),
            wirelessAirPlayRoute: false, demuxedAudioLive: false, mlScaleFactors: { _, _ in [] })
        #expect(sd == .notTaken(.stageNotBuilt))
        #expect(sd.logLine == "[Upscale] not taken (the upscale stage is not built for the simulator)")
        let hd = UpscaleRouteDecision.decide(
            preference: true, osSupportsStage: true, buildsAutomaticStage: false, source: geo(1280, 720),
            isSDR: true, isDolbyVision: false, isEightBit420: true, display: CGSize(width: 3840, height: 2160),
            wirelessAirPlayRoute: false, demuxedAudioLive: false, mlScaleFactors: { _, _ in [] })
        #expect(hd.plan?.scaler == .lanczos)
        let lineArt = UpscaleRouteDecision.decide(
            preference: true, osSupportsStage: true, buildsAutomaticStage: false, source: geo(960, 540),
            isSDR: true, isDolbyVision: false, isEightBit420: true, display: CGSize(width: 3840, height: 2160),
            wirelessAirPlayRoute: false, demuxedAudioLive: false, mlScaleFactors: { _, _ in [] }, scaler: .lineArt)
        #expect(lineArt.plan?.scaler == .lineArt)
    }

    /// VT can round its output past the plan's estimate; Lanczos only scales up, so such an ML output runs
    /// the plan without its ML pass instead of failing the stage.
    @Test func anMLOutputPastTheTargetDoesNotFit() throws {
        let plan = try #require(decide(source: geo(720, 480, 8, 9)).plan)
        #expect(plan.fitsTarget(mlOutputWidth: 1440, height: 960))
        #expect(plan.fitsTarget(mlOutputWidth: 2880, height: 2160))
        #expect(!plan.fitsTarget(mlOutputWidth: 2882, height: 960))
        #expect(!plan.fitsTarget(mlOutputWidth: 1440, height: 2162))
    }

    @Test func mlNeverOvershootsTarget() throws {
        let plan = try #require(decide(source: geo(960, 540), display: CGSize(width: 1280, height: 720)).plan)
        #expect(plan.mlScale == nil && plan.scaler == .lanczos)
        #expect(plan.targetWidth == 1280 && plan.targetHeight == 720)
    }

    /// The plan an automatic stage falls back to when its ML pass overran or kept failing.
    @Test func withoutMLPassIsLanczosToTheSameTarget() throws {
        let plan = try #require(decide(source: geo(720, 480, 8, 9)).plan)
        let fallback = plan.withoutMLPass
        #expect(fallback.scaler == .lanczos && fallback.mlScale == nil && fallback.ewa == nil)
        #expect(fallback.sourceWidth == 720 && fallback.sourceHeight == 480)
        #expect(fallback.targetWidth == 2880 && fallback.targetHeight == 2160)
        #expect(fallback.mlOutputWidth == 2880 && fallback.mlOutputHeight == 2160)
        // A rebuild keeps it while the options still ask for the automatic scaler at that size.
        #expect(UpscaleSizePolicy(lowResolution: true, requested: .automatic, fullHD: false).covers(fallback))
        #expect(!UpscaleSizePolicy(lowResolution: false, requested: .automatic, fullHD: true).covers(fallback))
    }

    @Test func fullHDIsNeverTouched() {
        for s in [geo(1920, 1080), geo(1920, 800), geo(1440, 1080)] {
            #expect(decide(source: s) == .notTaken(.notBelow1080p))
        }
    }

    @Test func hdrAndDolbyVisionAreRefused() {
        #expect(decide(sdr: false) == .notTaken(.hdrOrDolbyVision))
        #expect(decide(dv: true) == .notTaken(.hdrOrDolbyVision))
    }

    @Test func tenBitSDRIsRefusedAndEightBitTaken() {
        #expect(decide(eightBit: false) == .notTaken(.notEightBit420))
        #expect(decide(eightBit: true).plan != nil)
        #expect(decide(eightBit: false).logLine?.contains("8-bit 4:2:0") == true)
    }

    @Test func bitDepthIsCheckedAfterHDRAndBeforeGeometry() {
        #expect(decide(sdr: false, eightBit: false) == .notTaken(.hdrOrDolbyVision))
        #expect(decide(source: geo(0, 0), eightBit: false) == .notTaken(.notEightBit420))
    }

    @Test func eightBit420FromCodecParameters() {
        func check(_ f: AVPixelFormat, _ bits: Int32 = 0) -> Bool {
            UpscaleRouteDecision.isEightBit420(pixelFormat: f.rawValue, bitsPerRawSample: bits)
        }
        #expect(check(AV_PIX_FMT_YUV420P))
        #expect(check(AV_PIX_FMT_YUVJ420P))
        #expect(check(AV_PIX_FMT_NV12))
        #expect(!check(AV_PIX_FMT_YUV420P10LE))
        #expect(!check(AV_PIX_FMT_P010LE))
        #expect(!check(AV_PIX_FMT_YUV422P))
        #expect(!check(AV_PIX_FMT_YUV444P))
        #expect(!check(AV_PIX_FMT_RGB24))
        // A known format wins over a contradicting raw sample count.
        #expect(check(AV_PIX_FMT_YUV420P, 10))
        #expect(check(AV_PIX_FMT_NONE, 8))
        #expect(check(AV_PIX_FMT_NONE, 1))
        #expect(!check(AV_PIX_FMT_NONE, 10))
        #expect(!check(AV_PIX_FMT_NONE, 0))
    }

    @Test func displayNotLargerIsRefused() {
        #expect(decide(display: CGSize(width: 960, height: 540)) == .notTaken(.displayNotLarger))
    }

    @Test func exitsInOrder() {
        #expect(decide(os: false, sdr: false) == .notTaken(.unsupportedOS))
        #expect(decide(sdr: false) == .notTaken(.hdrOrDolbyVision))
        #expect(decide(airPlay: true, factors: { _, _ in [] }) == .notTaken(.wirelessAirPlayRoute))
        #expect(decide(source: geo(0, 0), sdr: false) == .notTaken(.hdrOrDolbyVision))
        #expect(decide(source: geo(0, 0), airPlay: true) == .notTaken(.geometryUnknown))
        #expect(decide(source: geo(1920, 1080), display: CGSize(width: 100, height: 100)) == .notTaken(.notBelow1080p))
    }

    @Test func zeroGeometryIsUnknown() {
        #expect(decide(source: geo(0, 0)) == .notTaken(.geometryUnknown))
    }

    @Test func zeroSARCountsAsSquare() throws {
        let a = try #require(decide(source: geo(960, 540, 0, 0)).plan)
        let b = try #require(decide().plan)
        #expect(a == b)
    }

    @Test func airPlayAndDemuxedLiveRefuse() {
        #expect(decide(airPlay: true) == .notTaken(.wirelessAirPlayRoute))
        #expect(decide(demuxedLive: true) == .notTaken(.demuxedAudioLive))
    }

    /// AirPlay speakers with the picture on HDMI: the route would move a natively playable SD episode onto
    /// the software path, whose seek lost the sound on the speakers (7.53.1, tvOS 27.2).
    @Test func audioOnlyAirPlayRefusesLikeAVideoReceiver() {
        let sd = geo(720, 556)
        #expect(decide(source: sd).plan != nil)
        #expect(decide(source: sd, airPlay: true) == .notTaken(.wirelessAirPlayRoute))
    }

    @Test func aPlanWhoseStageFailedIsNotTakenAgain() throws {
        let plan = try #require(decide().plan)
        #expect(decide(failedEarlier: { $0 == plan }) == .notTaken(.stageFailedEarlier))
        #expect(decide(source: geo(720, 480), failedEarlier: { $0 == plan }).plan != nil)
    }

    @Test func failureMemoryRemembersPlansAtTheirRate() throws {
        // A size of its own, and no reset: the memory is the process's, and the tests here run side by side.
        let source = geo(736, 416)
        let plan = try #require(decide(source: source).plan)
        let other = try #require(decide(source: geo(720, 480)).plan)
        #expect(!UpscaleFailureMemory.contains(plan, frameRate: 50))
        UpscaleFailureMemory.record(plan, frameRate: 50)
        #expect(UpscaleFailureMemory.contains(plan, frameRate: 50))
        #expect(UpscaleFailureMemory.contains(plan, frameRate: 59.94))
        #expect(UpscaleFailureMemory.contains(plan, frameRate: nil))
        #expect(!UpscaleFailureMemory.contains(plan, frameRate: 25))
        #expect(!UpscaleFailureMemory.contains(other, frameRate: 50))
        UpscaleFailureMemory.record(plan, frameRate: 24)
        #expect(UpscaleFailureMemory.contains(plan, frameRate: 23.976))
        #expect(decide(source: source, failedEarlier: { UpscaleFailureMemory.contains($0, frameRate: 25) })
                == .notTaken(.stageFailedEarlier))
    }

    /// A stage that failed on one line-art rung is remembered for every rung: the rung a session runs moves
    /// with its overruns (AE#1317).
    @Test func failureMemoryIgnoresTheLineArtRung() throws {
        var large = try #require(decide(source: geo(752, 420)).plan)
        large.lineArt = LineArtSettings(mode: .restore, size: .large)
        var medium = large
        medium.lineArt = LineArtSettings(mode: .restore, size: .medium)
        UpscaleFailureMemory.record(medium, frameRate: 24)
        #expect(UpscaleFailureMemory.contains(large, frameRate: 24))
    }

    /// The owed return is dropped once the session moved on, and waits while nothing plays.
    @Test @MainActor func owedNativeReturnClearsOnANewGenerationAndWaitsOtherwise() throws {
        let engine = AetherEngine()
        engine.upscaleNativeReturnOwed = engine.loadGeneration &+ 1
        engine.settleOwedUpscaleNativeReturn()
        #expect(engine.upscaleNativeReturnOwed == nil)
        engine.upscaleNativeReturnOwed = engine.loadGeneration
        engine.settleOwedUpscaleNativeReturn()
        #expect(engine.state == .idle)
        #expect(engine.upscaleNativeReturnOwed == engine.loadGeneration)
    }

    @Test func disabledStageReturnsOnlyAURLVODSessionItAloneMovedToNative() {
        #expect(AetherEngine.upscaleDisableReturnsToNative(softwareOnlyForUpscale: true, isCustomSource: false, isLive: false))
        #expect(!AetherEngine.upscaleDisableReturnsToNative(softwareOnlyForUpscale: false, isCustomSource: false, isLive: false))
        #expect(!AetherEngine.upscaleDisableReturnsToNative(softwareOnlyForUpscale: true, isCustomSource: true, isLive: false))
        #expect(!AetherEngine.upscaleDisableReturnsToNative(softwareOnlyForUpscale: true, isCustomSource: false, isLive: true))
    }

    @Test func softwarePathDecodesInVideoToolboxWhenAStageAloneMovedTheSession() {
        let pick = AetherEngine.softwarePathPrefersVideoToolbox
        #expect(!pick(false, false, false, false, false))
        #expect(pick(true, false, false, false, false))
        #expect(pick(false, true, false, false, false))
        #expect(pick(false, false, true, false, false))
        #expect(pick(false, false, false, true, false))
    }

    @Test func makePlanIsExposed() throws {
        let plan = try #require(UpscaleRouteDecision.makePlan(
            source: geo(1280, 720), display: CGSize(width: 3840, height: 2160),
            mlScaleFactors: Self.defaultFactors))
        #expect(plan.targetWidth == 3840)
        #expect(UpscaleRouteDecision.makePlan(source: geo(0, 0), display: CGSize(width: 3840, height: 2160),
                                              mlScaleFactors: Self.defaultFactors) == nil)
    }

    @Test func logLineNamesThePlan() {
        let line = decide().logLine
        #expect(line?.contains("960x540") == true)
        #expect(line?.contains("ML 2x") == true)
        #expect(line?.contains("then Lanczos") == true && line?.contains("MetalFX") == false)
        #expect(line?.contains("3840x2160") == true)
        #expect(line?.hasPrefix("[Upscale]") == true)
    }
}
