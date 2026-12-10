import Testing
import CoreGraphics
import Foundation
@testable import AetherEngine

/// `LoadOptions.ewaLanczos`: libplacebo's filter values, the weights the Metal stage compiles or uploads,
/// which kernel a geometry gets, and how the option rides on a Lanczos plan.
@Suite("EWA Lanczos route", .timeLimit(.minutes(3)))
struct EWALanczosRouteTests {

    private func decide(fullHD: Bool = true, lowRes: Bool = false, scaler: UpscaleScaler = .automatic,
                        ewa: EWALanczosSettings? = EWALanczosSettings(),
                        source: SourceGeometry = SourceGeometry(width: 1920, height: 1080, sarNum: 1, sarDen: 1))
        -> UpscaleRouteDecision {
        UpscaleRouteDecision.decide(
            preference: lowRes, osSupportsStage: true, metalFXSupported: true, source: source, isSDR: true,
            isDolbyVision: false, isEightBit420: true, display: CGSize(width: 3840, height: 2160),
            wirelessAirPlayRoute: false, demuxedAudioLive: false, mlScaleFactors: { _, _ in [2] },
            scaler: scaler, fullHD: fullHD, ewa: ewa)
    }

    /// Cutoff and first-zero radii as libplacebo 7.387 computes them (`pl_filter_generate`, read on a Mac).
    @Test(arguments: [
        (EWALanczosSettings.Filter.ewaLanczos, 3.159482, 1.219675, 0.0),
        (.ewaLanczosSharp, 3.099147, 1.196839, 0.0),
        (.ewaLanczos4Sharpest, 3.653877, 1.078830, 0.8),
    ])
    func theRadiiAreLibplacebos(filter: EWALanczosSettings.Filter, cut: Double, zero: Double, antiringing: Double) {
        let taps = EWATaps(EWALanczosSettings(filter: filter))
        #expect(abs(taps.cutRadius - cut) < 1e-6 && abs(taps.zeroRadius - zero) < 1e-6)
        #expect(taps.antiringing == antiringing && taps.half == 4)
        #expect(EWATaps(EWALanczosSettings(filter: filter, antiringing: 0)).antiringing == 0)
    }

    /// Every output's weights sum to 1 and sit inside the cutoff; at 2x every phase has the same count.
    @Test(arguments: EWALanczosSettings.Filter.allCases)
    func weightsAreNormalizedInsideTheCutoff(filter: EWALanczosSettings.Filter) {
        let taps = EWATaps(EWALanczosSettings(filter: filter))
        let counts = [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)].map { f -> Int in
            let t = taps.taps(fracX: f.0, fracY: f.1)
            #expect(abs(t.reduce(0) { $0 + $1.weight } - 1) < 1e-12)
            #expect(t.allSatisfy { hypot(Double($0.dx) - f.0, Double($0.dy) - f.1) < taps.cutRadius })
            return t.count
        }
        #expect(Set(counts).count == 1)
        #expect(counts[0] == (filter == .ewaLanczos4Sharpest ? 41 : 30))
    }

    @Test func theKernelIsJincWindowedByJinc() {
        let f = EWATaps.Filter(.ewaLanczos)
        #expect(f.value(0) == 1)
        #expect(abs(f.value(EWATaps.jincZero1)) < 1e-9)
        #expect(f.value(f.bound + 0.01) == 0)
    }

    @Test func repeatingRatiosAndTheSnap() {
        #expect(EWATaps.period(inputCount: 1920, outputCount: 3840)! == (1, 2))
        #expect(EWATaps.period(inputCount: 1080, outputCount: 1440)! == (3, 4))
        #expect(EWATaps.period(inputCount: 1916, outputCount: 3840) == nil)
        #expect(EWATaps.snappedSize(inputWidth: 1916, inputHeight: 1036, outputWidth: 3840, outputHeight: 2076)!
                == (3832, 2072))
        #expect(EWATaps.snappedSize(inputWidth: 1920, inputHeight: 1080, outputWidth: 3840, outputHeight: 2160) == nil)
        #expect(EWATaps.snappedSize(inputWidth: 1904, inputHeight: 800, outputWidth: 3840, outputHeight: 1612) == nil)
    }

    @Test func theSettingsRideOnALanczosPlanOnly() throws {
        let plan = try #require(decide().plan)
        #expect(plan.scaler == .lanczos && plan.ewa == EWALanczosSettings())
        #expect(decide().logLine == "[Upscale] taken: 1920x1080 -> 3840x2160 (EWA Lanczos: ewa_lanczos)")
        let sharpest = decide(ewa: EWALanczosSettings(filter: .ewaLanczos4Sharpest, sigmoid: true))
        #expect(sharpest.logLine?.hasSuffix("(EWA Lanczos: ewa_lanczos4sharpest, antiringing 0.8, sigmoid)") == true)
        #expect(try #require(decide(ewa: nil).plan).ewa == nil)
        let automatic = try #require(decide(fullHD: false, lowRes: true,
                                            source: SourceGeometry(width: 960, height: 540, sarNum: 1, sarDen: 1)).plan)
        #expect(automatic.scaler == .automatic && automatic.ewa == nil)
        // 720p under the automatic scaler runs Lanczos (AE#1229), and so EWA at its 3x.
        let hd = try #require(decide(fullHD: false, lowRes: true,
                                     source: SourceGeometry(width: 1280, height: 720, sarNum: 1, sarDen: 1)).plan)
        #expect(hd.scaler == .lanczos && hd.ewa == EWALanczosSettings())
        // The low-resolution option asked for Lanczos runs EWA too.
        let lowRes = try #require(decide(fullHD: false, lowRes: true, scaler: .lanczos,
                                         source: SourceGeometry(width: 1280, height: 720, sarNum: 1, sarDen: 1)).plan)
        #expect(lowRes.ewa == EWALanczosSettings())
    }

    /// The rule: EWA where the ratio repeats or snaps to one (1080p and 720p to 4K, a cropped 1080p), the
    /// separable Lanczos-3 for SD, HDV and every other ratio, where EWA would cost 10 to 15 times as much.
    @Test(arguments: [
        (1920, 1080, 1, 1, true), (1920, 800, 1, 1, true), (1920, 804, 1, 1, true), (1280, 720, 1, 1, true),
        (1280, 536, 1, 1, true), (960, 540, 1, 1, true), (1916, 1036, 1, 1, true),
        (720, 480, 32, 27, false), (704, 480, 40, 33, false), (720, 480, 8, 9, false), (640, 480, 1, 1, false),
        (720, 576, 64, 45, false), (1440, 1080, 4, 3, false), (1904, 800, 1, 1, false),
    ])
    func ewaRunsWhereTheRatioRepeats(width: Int, height: Int, sarNum: Int, sarDen: Int, runsEWA: Bool) throws {
        let source = SourceGeometry(width: width, height: height, sarNum: sarNum, sarDen: sarDen)
        let plan = try #require(decide(fullHD: true, lowRes: true, scaler: .lanczos, source: source).plan,
                                "\(width)x\(height)")
        #expect(plan.scaler == .lanczos)
        #expect((plan.ewa != nil) == runsEWA, "\(width)x\(height) -> \(plan.targetWidth)x\(plan.targetHeight)")
        #expect(plan.ewaIfRepeating(nil) == nil)
    }

    @Test func changingTheSettingsForACustomSourceNeedsAFreshLoad() {
        var current = LoadOptions()
        current.upscalesFullHDVideo = true
        var proposed = current
        proposed.ewaLanczos = EWALanczosSettings()
        #expect(SessionOptionCorrection.upscaleRouteRefusal(isCustomSource: true, current: current, proposed: proposed)
                == .upscaleRouteNeedsFreshLoad)
        #expect(SessionOptionCorrection.upscaleRouteRefusal(isCustomSource: false, current: current, proposed: proposed)
                == nil)
        current.upscalesFullHDVideo = false
        proposed.upscalesFullHDVideo = false
        #expect(SessionOptionCorrection.upscaleRouteRefusal(isCustomSource: true, current: current, proposed: proposed)
                == nil)
        #expect(UpscaleSizePolicy(proposed).ewa == EWALanczosSettings())
    }

    @Test func aRememberedOverrunCoversLargerSourcesAtFasterRates() {
        EWACostMemory.reset()
        defer { EWACostMemory.reset() }
        EWACostMemory.record(.init(width: 1920, height: 800, frameInterval: 1.0 / 24, meanMs: 40))
        let plan0 = UpscalePlan(sourceWidth: 1920, sourceHeight: 800, mlScale: nil, mlOutputWidth: 3840,
                                mlOutputHeight: 1600, targetWidth: 3840, targetHeight: 1600, displayWidth: 3840,
                                displayHeight: 2160, scaler: .lanczos, ewa: EWALanczosSettings())
        // One overrun (a GPU clock low after a pause) is not remembered; a second one is.
        #expect(EWACostMemory.overrun(covering: plan0, frameInterval: 1.0 / 24) == nil)
        EWACostMemory.record(.init(width: 1920, height: 1080, frameInterval: 1.0 / 24, meanMs: 40))
        let plan = UpscalePlan(sourceWidth: 1920, sourceHeight: 1080, mlScale: nil, mlOutputWidth: 3840,
                               mlOutputHeight: 2160, targetWidth: 3840, targetHeight: 2160, displayWidth: 3840,
                               displayHeight: 2160, scaler: .lanczos, ewa: EWALanczosSettings())
        #expect(EWACostMemory.overrun(covering: plan, frameInterval: 1.0 / 60) != nil)
        #expect(EWACostMemory.overrun(covering: plan, frameInterval: 1.0 / 12) == nil)
    }

    @Test func theStatusNamesTheSettings() {
        let plan = UpscalePlan(sourceWidth: 1920, sourceHeight: 1080, mlScale: nil, mlOutputWidth: 3840,
                               mlOutputHeight: 2160, targetWidth: 3840, targetHeight: 2160, displayWidth: 3840,
                               displayHeight: 2160, scaler: .lanczos, ewa: EWALanczosSettings(filter: .ewaLanczosSharp))
        let status = UpscaleStatus.afterFirstFrame(plan, current: nil)
        #expect(status.ewaLanczos?.filter == .ewaLanczosSharp)
        #expect(UpscaleStatus.afterDisable(reason: "x", current: status, plan: plan).ewaLanczos?.filter == .ewaLanczosSharp)
        #expect(EWALanczosSettings.Filter.allCases.map(\.libplaceboName)
                == ["ewa_lanczos", "ewa_lanczossharp", "ewa_lanczos4sharpest"])
    }
}
