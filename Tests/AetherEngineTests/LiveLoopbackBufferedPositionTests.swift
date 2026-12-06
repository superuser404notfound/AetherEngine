import Foundation
import Testing
@testable import AetherEngine

/// A live session on the loopback route has no segment plan, so the disk cache's read-ahead is always 0
/// and `bufferedPosition` stayed equal to `currentTime` for the whole session, whatever AVPlayer held.
/// It now counts AVPlayer's loaded range contiguous with the playhead, or the disk band when that
/// reaches further.
@MainActor
@Suite("Live loopback buffered position", .timeLimit(.minutes(3)))
struct LiveLoopbackBufferedPositionTests {
    @Test("AVPlayer's loaded range counts when the disk cache has nothing ahead")
    func playerRangeWithoutDisk() {
        #expect(AetherEngine.nativeReadAheadSeconds(diskReadAhead: 0, playerRanges: [(90, 112)], playhead: 100) == 12)
    }

    @Test("the disk band wins when it reaches further than AVPlayer")
    func diskReachesFurther() {
        #expect(AetherEngine.nativeReadAheadSeconds(diskReadAhead: 30, playerRanges: [(0, 8)], playhead: 2) == 30)
    }

    @Test("a range ahead of a gap is not contiguous with the playhead")
    func disjointRangeIgnored() {
        #expect(AetherEngine.nativeReadAheadSeconds(diskReadAhead: 0, playerRanges: [(0, 4), (10, 20)], playhead: 6) == 0)
    }

    @Test("no ranges and no disk band is no buffer, never a negative one")
    func nothingAhead() {
        #expect(AetherEngine.nativeReadAheadSeconds(diskReadAhead: 0, playerRanges: [], playhead: 50) == 0)
    }

    @Test("a live loopback session publishes AVPlayer's buffer ahead of the playhead")
    func liveLoopbackPublishesPlayerBuffer() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let session = HLSVideoEngine(url: URL(fileURLWithPath: "/nonexistent/live-loopback.ts"))
        engine.playbackBackend = .native
        engine.nativeHost = host
        engine.nativeVideoSession = session
        engine.currentAVPlayer = host.avPlayer
        engine._testSetLiveRoute(isLive: true, route: .loopback)
        defer { engine.nativeVideoSession = nil }
        engine.clock.currentTime = 4
        engine.refreshNativeBufferedPosition(playlistSeconds: 4, playerRanges: [(0, 9)])
        #expect(engine.bufferedPosition == 9)
        engine.refreshNativeBufferedPosition(playlistSeconds: 4, playerRanges: [])
        #expect(engine.bufferedPosition == 4)
    }

    @Test("a paused live loopback session follows AVPlayer's growth on each range change, without a picture tick")
    func pausedLiveFollowsRangeChanges() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let session = HLSVideoEngine(url: URL(fileURLWithPath: "/nonexistent/live-loopback-paused.ts"))
        engine.playbackBackend = .native
        engine.nativeHost = host
        engine.nativeVideoSession = session
        engine.currentAVPlayer = host.avPlayer
        engine._testSetLiveRoute(isLive: true, route: .loopback)
        defer { engine.nativeVideoSession = nil }
        engine.clock.currentTime = 10
        engine.loopbackPlayerRangesChanged([(0, 14)], rendered: 10)
        #expect(engine.bufferedPosition == 14)
        engine.loopbackPlayerRangesChanged([(0, 21)], rendered: 10)
        #expect(engine.bufferedPosition == 21)
        #expect(engine.currentTime == 10)
    }

    @Test("a range change measures from a pending seek's target, not from the frame it left")
    func pendingSeekMeasuresFromTarget() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let session = HLSVideoEngine(url: URL(fileURLWithPath: "/nonexistent/live-loopback-seek.ts"))
        engine.playbackBackend = .native
        engine.nativeHost = host
        engine.nativeVideoSession = session
        engine.currentAVPlayer = host.avPlayer
        engine._testSetLiveRoute(isLive: true, route: .loopback)
        defer {
            engine.setPendingRecoverySeekTarget(nil)
            engine.nativeVideoSession = nil
        }
        // A backward scrub from the edge: the old frame (1800) is still on screen and AVPlayer still
        // holds the range around it, but the playhead already reads the target.
        engine.clock.currentTime = 200
        engine.setPendingRecoverySeekTarget(200)
        engine.loopbackPlayerRangesChanged([(1790, 1815)], rendered: 1800)
        #expect(engine.bufferedPosition == 200)
    }

    @Test("a VOD loopback session keeps its own cadence, a range change does not write the buffer")
    func vodRangeChangeLeavesBufferAlone() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let session = HLSVideoEngine(url: URL(fileURLWithPath: "/nonexistent/vod-loopback.mkv"))
        engine.playbackBackend = .native
        engine.nativeHost = host
        engine.nativeVideoSession = session
        engine.currentAVPlayer = host.avPlayer
        engine._testSetLiveRoute(isLive: false, route: .loopback)
        defer { engine.nativeVideoSession = nil }
        engine.clock.currentTime = 10
        engine.clock.bufferedPosition = 10
        engine.loopbackPlayerRangesChanged([(0, 30)], rendered: 10)
        #expect(engine.bufferedPosition == 10)
    }

    @Test("a range change on a live session that rerouted to the bypass leaves bufferedPosition alone")
    func rerouteToBypassLeavesBufferAlone() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let session = HLSVideoEngine(url: URL(fileURLWithPath: "/nonexistent/live-reroute.ts"))
        engine.playbackBackend = .native
        engine.nativeHost = host
        engine.nativeVideoSession = session
        engine.currentAVPlayer = host.avPlayer
        engine._testSetLiveRoute(isLive: true, route: .remoteBypass)
        defer { engine.nativeVideoSession = nil }
        engine.clock.currentTime = 10
        engine.clock.bufferedPosition = 10
        engine.loopbackPlayerRangesChanged([(0, 30)], rendered: 10)
        #expect(engine.bufferedPosition == 10)
    }

    @Test("a range change without a loopback session leaves bufferedPosition alone")
    func rangeChangeWithoutSession() throws {
        let engine = try AetherEngine()
        engine.clock.currentTime = 3
        engine.clock.bufferedPosition = 3
        engine.loopbackPlayerRangesChanged([(0, 30)], rendered: 3)
        #expect(engine.bufferedPosition == 3)
    }
}
