import Foundation
import Testing
@testable import AetherEngine

/// `LoadOptions.timelineOrigin`: the item second a remote HLS stream's first segment shows.
@MainActor
struct TimelineOriginOptionTests {

    @Test("only a finite origin above zero is an origin", .timeLimit(.minutes(3)))
    func effectiveOriginNormalises() {
        for value in [nil, 0, -1, Double.nan, Double.infinity] as [Double?] {
            var options = LoadOptions()
            options.timelineOrigin = value
            #expect(options.effectiveTimelineOrigin == nil)
        }
        var options = LoadOptions()
        options.timelineOrigin = 31.25
        #expect(options.effectiveTimelineOrigin == 31.25)
    }

    @Test("the origin names the session, so a reload cannot change it", .timeLimit(.minutes(3)))
    func originIsALoadIdentityField() {
        let base = LoadOptions()
        var proposed = base
        proposed.timelineOrigin = 10
        #expect(SessionOptionCorrection.refusedFields(from: base, to: proposed) == ["timelineOrigin"])
    }

    @Test("an origin off the remote HLS route is refused before anything loads", .timeLimit(.minutes(3)))
    func originWithoutRemoteHLSFails() async {
        var options = LoadOptions()
        options.timelineOrigin = 10
        options.nativeRemoteHLS = false
        let engine = try! AetherEngine()
        await #expect(throws: AetherEngineError.self) {
            try await engine.load(url: URL(fileURLWithPath: "/nonexistent/timeline-origin.m3u8"), options: options)
        }
        #expect(throws: AetherEngineError.self) {
            try AetherEngine.validateTimelineOrigin(options, isCustomSource: false)
        }
        options.nativeRemoteHLS = true
        #expect(throws: AetherEngineError.self) {
            try AetherEngine.validateTimelineOrigin(options, isCustomSource: true)
        }
        try? AetherEngine.validateTimelineOrigin(options, isCustomSource: false)
        options.timelineOrigin = nil
        options.nativeRemoteHLS = false
        #expect((try? AetherEngine.validateTimelineOrigin(options, isCustomSource: false)) != nil)
    }
}
