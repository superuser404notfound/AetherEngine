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

    @Test("a live load cannot carry an origin: its window slides under the gap's numbering", .timeLimit(.minutes(3)))
    func liveOriginIsRefused() {
        var options = LoadOptions(isLive: true, nativeRemoteHLS: true)
        options.timelineOrigin = 10
        #expect(throws: AetherEngineError.self) {
            try AetherEngine.validateTimelineOrigin(options, isCustomSource: false)
        }
    }

    @Test("a seek under an origin lands inside the stream: at the origin from just before it, at the end past it", .timeLimit(.minutes(3)))
    func seekLandingClamps() {
        #expect(AetherEngine.timelineSeekLanding(31.21, origin: 31.25, duration: 0) == 31.25)
        #expect(AetherEngine.timelineSeekLanding(50, origin: 31.25, duration: 0) == 50, "a growing stream has no end yet")
        #expect(AetherEngine.timelineSeekLanding(95, origin: 31.25, duration: 90) == 90)
        #expect(AetherEngine.timelineSeekLanding(40, origin: 31.25, duration: 90) == 40)
    }

    /// A remote HLS playlist still being written (EVENT, no ENDLIST yet) has an indefinite duration, published as 0.
    @Test("a seek without an origin keeps its target while the duration is unknown", .timeLimit(.minutes(3)))
    func seekWithoutAnOriginOrADuration() {
        #expect(AetherEngine.vodSeekTarget(9, duration: 0) == 9)
        #expect(AetherEngine.vodSeekTarget(-3, duration: 0) == 0)
        #expect(AetherEngine.vodSeekTarget(9, duration: 30) == 9)
        #expect(AetherEngine.vodSeekTarget(45, duration: 30) == 30)
        #expect(AetherEngine.vodSeekTarget(-3, duration: 30) == 0)
    }

    @Test("without a duration a seek ends at what the item lists so far, and a duration goes first", .timeLimit(.minutes(3)))
    func seekPastTheListedEnd() {
        #expect(AetherEngine.vodSeekTarget(80, duration: 0, listedEnd: 60) == 60)
        #expect(AetherEngine.vodSeekTarget(9, duration: 0, listedEnd: 60) == 9)
        #expect(AetherEngine.vodSeekTarget(80, duration: 90, listedEnd: 60) == 80)
        #expect(AetherEngine.timelineSeekLanding(80, origin: 31.25, duration: 0, listedEnd: 60) == 60)
        #expect(AetherEngine.timelineSeekLanding(31.21, origin: 31.25, duration: 0, listedEnd: 60) == 31.25)
    }

    @Test("seek(to:) on a growing remote playlist aims at the listed end, not past it and not at 0", .timeLimit(.minutes(3)))
    @MainActor
    func seekUsesTheListedEnd() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.videoRoute = .remoteBypass
        engine.nativeSeekableEndReading = { 60 }
        engine.duration = 0
        engine.state = .playing
        var began: [Double] = []
        let sub = engine.seekEvents.sink { if $0.outcome == .began { began.append($0.target) } }
        defer { sub.cancel() }
        await engine.seek(to: 80)
        await engine.seek(to: 9)
        #expect(began == [60, 9])
    }

    @Test("a forward seek near the start of a growing playlist does not go back to the seekable end", .timeLimit(.minutes(3)))
    @MainActor
    func forwardSeekPastTheHoldBack() async throws {
        // AVPlayer with 8 s listed in 2 s segments: seekable to 2 s, 6 s of hold-back.
        #expect(NativeAVPlayerHost.listedEnd(seekableEnd: 2, holdBack: 6) == 8)
        #expect(NativeAVPlayerHost.listedEnd(seekableEnd: 0, holdBack: 6) == 0)
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.videoRoute = .remoteBypass
        engine.nativeSeekableEndReading = { 2 }
        engine.nativeLiveHoldBackReading = { 6 }
        engine.duration = 0
        engine.state = .playing
        var began: [Double] = []
        let sub = engine.seekEvents.sink { if $0.outcome == .began { began.append($0.target) } }
        defer { sub.cancel() }
        await engine.seek(to: 7)
        await engine.seek(to: 15)
        #expect(began == [7, 8])
        engine.nativeClockSeconds = 9
        await engine.seek(to: 19)
        engine.nativeClockSeconds = 9
        await engine.seek(to: 3)
        #expect(began == [7, 8, 9, 3])
    }

    @Test("a seek stashed while a growing playlist loads is bounded when it is replayed", .timeLimit(.minutes(3)))
    @MainActor
    func stashedSeekIsBoundedToo() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.videoRoute = .remoteBypass
        engine.nativeSeekableEndReading = { 2 }
        engine.nativeLiveHoldBackReading = { 6 }
        engine.duration = 0
        engine.state = .loading
        await engine.seek(to: 65)
        #expect(engine.currentTime == 65)
        var began: [Double] = []
        let sub = engine.seekEvents.sink { if $0.outcome == .began { began.append($0.target) } }
        defer { sub.cancel() }
        engine.state = .paused
        try await waitFor { !began.isEmpty }
        #expect(began == [8])
    }

    @Test("the hold-back counts only while the playlist grows")
    func holdBackEndsWithThePlaylist() {
        #expect(NativeAVPlayerHost.liveHoldBack(offset: 6, duration: .nan) == 6)
        #expect(NativeAVPlayerHost.liveHoldBack(offset: 6, duration: 20) == 0)
        #expect(NativeAVPlayerHost.liveHoldBack(offset: .nan, duration: .nan) == 0)
    }
}
