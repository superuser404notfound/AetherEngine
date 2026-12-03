import Foundation
import Testing
@testable import AetherEngine

/// AE#1157: `dolbyVisionHandling = .baseLayerOnlyForProfile7` presents the HDR10 base layer of a Profile 7
/// source and leaves every other profile on `.automatic`. The load resolves it once the source is open, and
/// every route below that point reads the resolved value, never the option itself.
@Suite("Issue 1157: a Profile 7-only base-layer option", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct Issue1157Profile7BaseLayerTests {

    @Test("Resolves to the base layer for Profile 7 and to automatic for everything else")
    func resolution() {
        let option = DolbyVisionHandling.baseLayerOnlyForProfile7
        #expect(option.resolved(forDolbyVisionProfile: 7) == .baseLayerOnly)
        for profile in [nil, 4, 5, 8, 10, 20] as [Int?] {
            #expect(option.resolved(forDolbyVisionProfile: profile) == .automatic)
        }
        for profile in [nil, 5, 7, 8, 10] as [Int?] {
            #expect(DolbyVisionHandling.automatic.resolved(forDolbyVisionProfile: profile) == .automatic)
            #expect(DolbyVisionHandling.baseLayerOnly.resolved(forDolbyVisionProfile: profile) == .baseLayerOnly)
        }
    }

    @Test("The log line says which way the option resolved")
    func logLine() {
        let p7 = VideoRoutingPolicy.dolbyVisionHandlingLogLine(
            option: .baseLayerOnlyForProfile7, routedProfile: 7, blCompatID: 6, presentsBaseLayer: true)
        #expect(p7 == "[AetherEngine] dolbyVisionHandling=baseLayerOnlyForProfile7 resolved to baseLayerOnly "
            + "for DV Profile 7: DV Profile 7 presents its base layer; the format clamp and the criteria "
            + "request leave Dolby Vision unclaimed")
        let p8 = VideoRoutingPolicy.dolbyVisionHandlingLogLine(
            option: .baseLayerOnlyForProfile7, routedProfile: 8, blCompatID: 1, presentsBaseLayer: false)
        #expect(p8 == "[AetherEngine] dolbyVisionHandling=baseLayerOnlyForProfile7 resolved to automatic: "
            + "DV Profile 8 keeps its Dolby Vision route")
        // The `.baseLayerOnly` lines read as before AE#1157.
        #expect(VideoRoutingPolicy.dolbyVisionHandlingLogLine(
            option: .baseLayerOnly, routedProfile: 8, blCompatID: 1, presentsBaseLayer: true)
            == "[AetherEngine] dolbyVisionHandling=baseLayerOnly: DV Profile 8 presents its base layer; the "
            + "format clamp and the criteria request leave Dolby Vision unclaimed")
        #expect(VideoRoutingPolicy.dolbyVisionHandlingLogLine(
            option: .baseLayerOnly, routedProfile: 5, blCompatID: 0, presentsBaseLayer: false)
            == "[AetherEngine] dolbyVisionHandling=baseLayerOnly ignored: DV Profile 5 compat=0 has no base "
            + "layer to present (IPT-PQ-c2, VUI unspecified); keeping the Dolby Vision route")
        #expect(VideoRoutingPolicy.dolbyVisionHandlingLogLine(
            option: .automatic, routedProfile: 7, blCompatID: 6, presentsBaseLayer: false) == nil)
    }

    @Test("A rebuild resolves against the profile the load routed as, AE#532 correction included")
    func rebuildResolution() throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.setLoadedOptionsForTesting(LoadOptions(dolbyVisionHandling: .baseLayerOnlyForProfile7))

        engine.sourceDVProfile = 7
        #expect(engine.sessionDolbyVisionHandling == .baseLayerOnly)
        engine.sourceDVProfile = 8
        #expect(engine.sessionDolbyVisionHandling == .automatic)
        // A Profile 5 record whose own RPU reads 7 routes as 7.
        engine.sourceDVProfile = 5
        engine.sourceDolbyVisionRPUProfile = 7
        #expect(engine.routedDVProfile == 7)
        #expect(engine.sessionDolbyVisionHandling == .baseLayerOnly)
        engine.sourceDolbyVisionRPUProfile = nil
        #expect(engine.sessionDolbyVisionHandling == .automatic)
    }

    @Test("Switching between the two base-layer cases on a Profile 7 title does not move the route")
    func correctionBetweenBaseLayerCases() {
        var current = LoadOptions(dolbyVisionHandling: .baseLayerOnly)
        current.preferDualLayerDolbyVision = true
        var proposed = current
        proposed.dolbyVisionHandling = .baseLayerOnlyForProfile7
        #expect(SessionOptionCorrection.dualLayerRouteRefusal(
            isCustomSource: true, current: current, proposed: proposed, dvProfile: 7) == nil)
        // From automatic it does move the route, so a custom source refuses it where the route exists.
        current.dolbyVisionHandling = .automatic
        #expect((SessionOptionCorrection.dualLayerRouteRefusal(
            isCustomSource: true, current: current, proposed: proposed, dvProfile: 7) != nil)
            == DualLayerRouteDecision.isBuiltIn)
    }

    private func loadNative(profile: UInt8, compat: UInt8, handling: DolbyVisionHandling)
        async throws -> AetherEngine {
        let engine = try AetherEngine()
        let data = try SupersededProbeGeometryTests.dolbyVisionRecordOverHDR10(profile: profile, blCompatID: compat)
        _ = try await engine.load(
            source: .custom(DataIOReader(data: data), formatHint: "mp4"),
            options: LoadOptions(dolbyVisionHandling: handling, autoplay: false))
        return engine
    }

    @Test("A Profile 7 source loads as its base layer: no 8.1 conversion")
    func profile7LoadsBaseLayer() async throws {
        let engine = try await loadNative(profile: 7, compat: 6, handling: .baseLayerOnlyForProfile7)
        defer { engine.stop() }
        #expect(engine.sourceDVProfile == 7)
        #expect(engine.playbackBackend == .native)
        #expect(engine.nativeVideoSession?.dolbyVisionHandling == .baseLayerOnly)
        #expect(engine.dolbyVisionConversion == nil)
        #expect(engine.videoFormat != .dolbyVision)
    }

    @Test("The same Profile 7 source under automatic is converted, so the test above can fail")
    func profile7AutomaticConverts() async throws {
        let engine = try await loadNative(profile: 7, compat: 6, handling: .automatic)
        defer { engine.stop() }
        #expect(engine.nativeVideoSession?.dolbyVisionHandling == .automatic)
        #expect(engine.dolbyVisionConversion == .profile7ToProfile81)
    }

    @Test("A Profile 8.1 source keeps its Dolby Vision route")
    func profile81KeepsDolbyVision() async throws {
        let engine = try await loadNative(profile: 8, compat: 1, handling: .baseLayerOnlyForProfile7)
        defer { engine.stop() }
        #expect(engine.sourceDVProfile == 8)
        #expect(engine.nativeVideoSession?.dolbyVisionHandling == .automatic)

        // The master keeps the Dolby Vision SUPPLEMENTAL-CODECS that `.baseLayerOnly` drops. videoFormat is
        // left out: the fixture's HDR10+ upgrades it whenever its T.35 arrives, so it reads by timing.
        #expect(engine.nativeVideoSession?.masterCarriesSupplementalCodecs == true)
        let baseLayer = try await loadNative(profile: 8, compat: 1, handling: .baseLayerOnly)
        defer { baseLayer.stop() }
        #expect(baseLayer.nativeVideoSession?.masterCarriesSupplementalCodecs == false)
    }

    @Test("The software host gets the resolved handling too")
    func softwareHostResolved() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(dolbyVisionHandling: .baseLayerOnlyForProfile7, autoplay: false)
        options.preferredDecodePath = .software
        _ = try await engine.load(source: .custom(DataIOReader(data:
            try SupersededProbeGeometryTests.dolbyVisionRecordOverHDR10(profile: 8, blCompatID: 1)),
            formatHint: "mp4"), options: options)
        #expect(engine.softwareHost?.dolbyVisionHandling == .automatic)
        _ = try await engine.load(source: .custom(DataIOReader(data:
            try SupersededProbeGeometryTests.dolbyVisionRecordOverHDR10(profile: 7, blCompatID: 6)),
            formatHint: "mp4"), options: options)
        #expect(engine.softwareHost?.dolbyVisionHandling == .baseLayerOnly)
    }
}
