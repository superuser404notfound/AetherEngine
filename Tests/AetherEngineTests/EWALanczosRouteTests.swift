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
            preference: lowRes, osSupportsStage: true, source: source, isSDR: true,
            isDolbyVision: false, isEightBit420: true, display: CGSize(width: 3840, height: 2160),
            wirelessAirPlayRoute: false, demuxedAudioLive: false, mlScaleFactors: { _, _ in [2] },
            scaler: scaler, fullHD: fullHD, ewa: ewa)
    }

    /// The radii stay close to libplacebo 7.387's (`pl_filter_generate`, read on a Mac), and the first
    /// zero is the kernel's own.
    @Test(arguments: [
        (EWALanczosSettings.Filter.ewaLanczos, 3.159482, 1.219675, 0.0),
        (.ewaLanczosSharp, 3.099147, 1.196839, 0.0),
        (.ewaLanczos4Sharpest, 3.653877, 1.078830, 0.8),
    ])
    func theRadiiStayNearLibplacebos(filter: EWALanczosSettings.Filter, cut: Double, zero: Double, antiringing: Double) {
        let taps = EWATaps(EWALanczosSettings(filter: filter))
        #expect(abs(taps.cutRadius - cut) < 2e-3 && abs(taps.zeroRadius - zero) < 5e-5)
        #expect(abs(taps.filter.value(taps.zeroRadius)) < 1e-12)
        #expect(taps.antiringing == antiringing && taps.half == 4)
        #expect(EWATaps(EWALanczosSettings(filter: filter, antiringing: 0)).antiringing == 0)
    }

    /// At the repeating ratios (2x, 3x, 4/3) the cutoff takes in exactly the samples libplacebo's does.
    @Test(arguments: [
        (EWALanczosSettings.Filter.ewaLanczos, 3.159482),
        (.ewaLanczosSharp, 3.099147),
        (.ewaLanczos4Sharpest, 3.653877),
    ])
    func theCutoffKeepsLibplacebosTaps(filter: EWALanczosSettings.Filter, libplaceboCut: Double) {
        let taps = EWATaps(EWALanczosSettings(filter: filter))
        var fracs: [Double] = []
        for (p, q) in [(1, 2), (1, 3), (3, 4)] {
            for o in 0..<q { fracs.append(EWATaps.position(o, inputCount: p, outputCount: q, offset: 0).frac) }
        }
        for fx in fracs {
            for fy in fracs {
                for dy in -5...6 {
                    for dx in -5...6 {
                        let d = hypot(Double(dx) - fx, Double(dy) - fy)
                        #expect((d < taps.cutRadius) == (d < libplaceboCut))
                    }
                }
            }
        }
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
    /// separable Lanczos-3 for HDV and every other ratio, where EWA would cost 10 to 15 times as much. SD
    /// stays separable even where its ratio repeats (960x540 to 4K is 4x): SD runs Lanczos only where the
    /// automatic route has no ML pass, as a fallback.
    @Test(arguments: [
        (1920, 1080, 1, 1, true), (1920, 800, 1, 1, true), (1920, 804, 1, 1, true), (1280, 720, 1, 1, true),
        (1280, 536, 1, 1, true), (960, 540, 1, 1, false), (1916, 1036, 1, 1, true),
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

    private func lanczosPlan(_ w: Int, _ h: Int, to tw: Int, _ th: Int) -> UpscalePlan {
        UpscalePlan(sourceWidth: w, sourceHeight: h, mlScale: nil, mlOutputWidth: tw, mlOutputHeight: th,
                    targetWidth: tw, targetHeight: th, displayWidth: 3840, displayHeight: 2160, scaler: .lanczos,
                    ewa: EWALanczosSettings())
    }

    /// A ledger like `EWACostMemory`'s, kept local: the process-wide one is shared with the frame chain
    /// tests, which run in parallel with this suite.
    private struct Ledger {
        var list: [LineArtCostMemory.Overrun] = []
        mutating func record(_ plan: UpscalePlan, _ settings: EWALanczosSettings, at interval: Double) {
            LineArtCostMemory.record(.init(width: EWACostMemory.work(of: plan, settings: settings), height: 1,
                                           frameInterval: interval, meanMs: 40), into: &list)
        }
        func covers(_ plan: UpscalePlan, _ settings: EWALanczosSettings, at interval: Double) -> Bool {
            LineArtCostMemory.remembered(in: list, pixels: EWACostMemory.work(of: plan, settings: settings),
                                         frameInterval: interval) != nil
        }
    }

    /// EWA reads the same window for every output sample, so the memory counts output samples times the
    /// filter's footprint: 720p to 4K is as heavy as 1080p to 4K, a wider filter heavier than a narrow one.
    @Test func aRememberedOverrunCoversAsMuchWorkAtFasterRates() {
        let settings = EWALanczosSettings()
        let uhd = lanczosPlan(1920, 1080, to: 3840, 2160)
        var ledger = Ledger()
        ledger.record(uhd, settings, at: 1.0 / 24)
        // One overrun (a GPU clock low after a pause) is not remembered; a second one is.
        #expect(!ledger.covers(uhd, settings, at: 1.0 / 24))
        ledger.record(uhd, settings, at: 1.0 / 24)
        #expect(ledger.covers(uhd, settings, at: 1.0 / 60))
        #expect(!ledger.covers(uhd, settings, at: 1.0 / 12))
        #expect(ledger.covers(lanczosPlan(1280, 720, to: 3840, 2160), settings, at: 1.0 / 24))
        #expect(!ledger.covers(lanczosPlan(1280, 720, to: 1920, 1080), settings, at: 1.0 / 24))
    }

    @Test func aWideFilterOverrunDoesNotCostANarrowOne() {
        let wide = EWALanczosSettings(filter: .ewaLanczos4Sharpest)
        let plan = lanczosPlan(1920, 1080, to: 3840, 2160)
        var ledger = Ledger()
        for _ in 0..<2 { ledger.record(plan, wide, at: 1.0 / 24) }
        #expect(ledger.covers(plan, wide, at: 1.0 / 24))
        #expect(!ledger.covers(plan, EWALanczosSettings(), at: 1.0 / 24))
    }

    /// A target a few samples off the source's own size is no snap: a 1:1 EWA pass blurs and adds a border.
    @Test func aNearlyOneToOneTargetRunsNoEWA() {
        #expect(EWATaps.snappedSize(inputWidth: 1916, inputHeight: 1036, outputWidth: 1920, outputHeight: 1038) == nil)
        #expect(!EWATaps.repeats(sourceWidth: 1916, sourceHeight: 1036, targetWidth: 1920, targetHeight: 1038))
        #expect(EWATaps.repeats(sourceWidth: 1916, sourceHeight: 1036, targetWidth: 3840, targetHeight: 2076))
    }

    /// 720p under the default `.automatic` scaler runs a Lanczos plan, so an EWA change needs a fresh load
    /// on a custom source too; a line-art plan carries no EWA.
    @Test func anEWAChangeUnderTheAutomaticScalerNeedsAFreshLoad() {
        var current = LoadOptions()
        current.upscalesLowResolutionVideo = true
        var proposed = current
        proposed.ewaLanczos = EWALanczosSettings()
        #expect(SessionOptionCorrection.upscaleRouteRefusal(isCustomSource: true, current: current, proposed: proposed)
                == .upscaleRouteNeedsFreshLoad)
        current.upscaleScaler = .lineArt
        proposed.upscaleScaler = .lineArt
        #expect(SessionOptionCorrection.upscaleRouteRefusal(isCustomSource: true, current: current, proposed: proposed)
                == nil)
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
