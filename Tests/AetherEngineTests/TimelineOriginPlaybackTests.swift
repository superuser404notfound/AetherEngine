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
}
