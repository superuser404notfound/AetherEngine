import AVFoundation
import Combine
import Foundation
import Testing
@testable import AetherEngine

/// `LoadOptions.timelineOrigin` end to end on the remote HLS bypass: a stream that shows item
/// 30..50 s plays on the item's timeline, and a seek before its start is reported, not performed.
@Suite("Timeline origin playback", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct TimelineOriginPlaybackTests {

    @Test("a seek at or a hair below the origin plays; one further back is a gap seek")
    func gapDecisionTolerance() {
        #expect(AetherEngine.timelineGapTarget(seekTo: 31.249, origin: 31.25) == nil)
        #expect(AetherEngine.timelineGapTarget(seekTo: 31.25, origin: 31.25) == nil)
        #expect(AetherEngine.timelineGapTarget(seekTo: 31.19, origin: 31.25) == 31.19)
        #expect(AetherEngine.timelineGapTarget(seekTo: 31.2, origin: 31.25) == nil)
        #expect(AetherEngine.timelineGapTarget(seekTo: 20, origin: 31.25) == 20)
        #expect(AetherEngine.timelineGapTarget(seekTo: 5, origin: nil) == nil)
    }

    private static func origin() throws -> RangeFilesOrigin {
        let origin = try #require(RangeFilesOrigin())
        origin.serve("/remux/index.m3u8", Data(TimelineOriginFixture.playlist.utf8),
                     contentType: "application/vnd.apple.mpegurl")
        for (name, data) in TimelineOriginFixture.files {
            origin.serve("/remux/\(name)", data, contentType: "video/mp4")
        }
        return origin
    }

    private static func options() -> LoadOptions {
        LoadOptions(nativeRemoteHLS: true, timelineOrigin: TimelineOriginFixture.origin)
    }

    private static func playing(_ engine: AetherEngine) -> Bool {
        engine.nativeHost?.isReady == true && engine.duration > 0
    }

    @Test("the stream plays on item time, and its duration includes the origin")
    func playsOnItemTime() async throws {
        let origin = try Self.origin()
        defer { origin.stop() }
        let engine = try AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(url: try #require(URL(string: "\(origin.baseURL)/remux/index.m3u8")),
                                  startPosition: 31, options: Self.options())
        try await waitFor { Self.playing(engine) }
        try await waitFor { engine.currentTime >= 31 }
        #expect(engine.currentTime < 40)
        #expect(abs(engine.duration - (TimelineOriginFixture.origin + TimelineOriginFixture.streamSeconds)) < 0.1)
    }

    @Test("a seek into the gap is reported and leaves playback where it was")
    func seekIntoGapPublishesAndStays() async throws {
        let origin = try Self.origin()
        defer { origin.stop() }
        let engine = try AetherEngine()
        defer { engine.stop() }
        var reported: [Double] = []
        let subscription = engine.timelineGapSeek.sink { reported.append($0) }
        defer { subscription.cancel() }
        _ = try await engine.load(url: try #require(URL(string: "\(origin.baseURL)/remux/index.m3u8")),
                                  startPosition: 32, options: Self.options())
        try await waitFor { Self.playing(engine) && engine.currentTime >= 32 }
        await engine.seek(to: 10)
        #expect(reported == [10])
        #expect(engine.currentTime >= TimelineOriginFixture.origin)
        #expect((engine.nativeHost?.avPlayer.currentTime().seconds ?? 0) >= TimelineOriginFixture.origin)
    }

    @Test("a start before the origin starts at the origin")
    func startBelowOriginClamps() async throws {
        let origin = try Self.origin()
        defer { origin.stop() }
        let engine = try AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(url: try #require(URL(string: "\(origin.baseURL)/remux/index.m3u8")),
                                  startPosition: 5, options: Self.options())
        try await waitFor { Self.playing(engine) && engine.currentTime > 0 }
        #expect(engine.currentTime >= TimelineOriginFixture.origin - 0.05)
    }

    @Test("a jump into the gap that the engine did not make is reported")
    func unissuedJumpIntoGapPublishes() async throws {
        let origin = try Self.origin()
        defer { origin.stop() }
        let engine = try AetherEngine()
        defer { engine.stop() }
        var reported: [Double] = []
        let subscription = engine.timelineGapSeek.sink { reported.append($0) }
        defer { subscription.cancel() }
        _ = try await engine.load(url: try #require(URL(string: "\(origin.baseURL)/remux/index.m3u8")),
                                  startPosition: 32, options: Self.options())
        try await waitFor { Self.playing(engine) && engine.currentTime >= 32 }
        let player = try #require(engine.nativeHost?.avPlayer)
        _ = await player.seek(to: CMTime(seconds: 10, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
        try await waitFor { !reported.isEmpty }
        #expect(reported.count == 1)
        #expect((reported.first ?? 99) < TimelineOriginFixture.origin)
    }

    @Test("one scrub through the gap reports once, with where it ended")
    func scrubThroughGapReportsOnce() async throws {
        let origin = try Self.origin()
        defer { origin.stop() }
        let engine = try AetherEngine()
        defer { engine.stop() }
        // A viewer's drag posts its jumps milliseconds apart. Three awaited seeks on a loaded runner
        // were more than 0.3 s apart, and the first one was reported on its own (2 reports, the first
        // at 20). The settle is what this test pins, not how fast the runner seeks.
        engine.timelineGapSettleSeconds = 10
        var reported: [Double] = []
        let subscription = engine.timelineGapSeek.sink { reported.append($0) }
        defer { subscription.cancel() }
        _ = try await engine.load(url: try #require(URL(string: "\(origin.baseURL)/remux/index.m3u8")),
                                  startPosition: 32, options: Self.options())
        try await waitFor { Self.playing(engine) && engine.currentTime >= 32 }
        let player = try #require(engine.nativeHost?.avPlayer)
        // AVKit holds the rate at 0 while the viewer drags. Played on, AVPlayer ran 0.83 s further in
        // the gap before a loaded runner delivered the jump notification, and the report read that.
        player.rate = 0
        for target in [20.0, 15.0, 8.0] {
            _ = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                                  toleranceBefore: .zero, toleranceAfter: .zero)
        }
        try await waitFor { !reported.isEmpty }
        try await Task.sleep(for: .milliseconds(600))
        #expect(reported.count == 1)
        #expect(abs((reported.first ?? 0) - 8) < 0.5)
    }

    @Test("a gap seek is a rejected seek to anyone following seekEvents")
    func gapSeekIsARejectedSeekEvent() async throws {
        let origin = try Self.origin()
        defer { origin.stop() }
        let engine = try AetherEngine()
        defer { engine.stop() }
        var outcomes: [SeekEvent.Outcome] = []
        let subscription = engine.seekEvents.sink { outcomes.append($0.outcome) }
        defer { subscription.cancel() }
        _ = try await engine.load(url: try #require(URL(string: "\(origin.baseURL)/remux/index.m3u8")),
                                  startPosition: 32, options: Self.options())
        try await waitFor { Self.playing(engine) && engine.currentTime >= 32 }
        outcomes.removeAll()
        await engine.seek(to: 10)
        #expect(outcomes == [.rejected(.beforeTimelineOrigin)])
        #expect(!engine.isSeeking)
    }

    @Test("a gap seek during load is rejected at once, not stashed for the replay")
    func gapSeekDuringLoadIsRejected() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.setLoadedOptionsForTesting(Self.options())
        engine.state = .loading
        var outcomes: [SeekEvent.Outcome] = []
        var reported: [Double] = []
        let events = engine.seekEvents.sink { outcomes.append($0.outcome) }
        let gaps = engine.timelineGapSeek.sink { reported.append($0) }
        defer { events.cancel(); gaps.cancel() }
        let clockBefore = engine.currentTime
        await engine.seek(to: 10)
        #expect(outcomes == [.rejected(.beforeTimelineOrigin)])
        #expect(reported == [10])
        #expect(engine.pendingPreReadySeek == nil)
        #expect(engine.currentTime == clockBefore)
        #expect(!engine.isSeeking)
        // A seek past the origin is still stashed as before (#178).
        await engine.seek(to: 40)
        #expect(engine.pendingPreReadySeek?.seconds == 40)
        // A later gap seek supersedes that stash, so the replay goes nowhere.
        outcomes.removeAll()
        await engine.seek(to: 12)
        #expect(engine.pendingPreReadySeek == nil)
        #expect(outcomes == [.superseded, .rejected(.beforeTimelineOrigin)])
        #expect(engine.currentTime == clockBefore)
        #expect(!engine.isSeeking)
    }

    @Test("a finite MPEG-TS stream with an origin stays on the bypass, even decoding in software")
    func transportStreamSkipsIngestReroute() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/ts/index.m3u8", Data("""
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:33
            #EXT-X-PLAYLIST-TYPE:VOD
            #EXTINF:32.0,
            seg0.ts
            #EXT-X-ENDLIST

            """.utf8), contentType: "application/vnd.apple.mpegurl")
        origin.serve("/ts/seg0.ts", try LongGOPTransportStreamFixture.data(), contentType: "video/mp2t")
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = Self.options()
        options.preferredDecodePath = .software
        options.autoplay = false
        _ = try await engine.load(url: try #require(URL(string: "\(origin.baseURL)/ts/index.m3u8")), options: options)
        #expect(engine.loadedOptions.nativeRemoteHLS)
        #expect(engine.loadedOptions.effectiveTimelineOrigin == TimelineOriginFixture.origin)
        #expect(engine.nativeHost != nil, "the bypass, not the loopback ingest")
    }
}
