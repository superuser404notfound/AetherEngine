import AVFoundation
import Testing
@testable import AetherEngine

/// Covers the `PlaybackState.ended` terminal-state contract (#63): end-of-media is a state distinct from
/// `.idle`, and like `.idle` it swallows transport calls so a host scrub / play press racing the end card
/// cannot revive a finished session. The "didReachEnd -> .ended" wiring itself needs real playback to EOF
/// and is device-verified.
@Suite("PlaybackState.ended (#63)")
struct PlaybackStateEndedTests {

    @Test("All cases are distinct, and .ended is not .idle")
    func casesDistinct() {
        let all: [PlaybackState] = [.idle, .loading, .playing, .paused, .seeking, .ended, .error("x")]
        for (i, a) in all.enumerated() {
            for (j, b) in all.enumerated() {
                if i == j { #expect(a == b) } else { #expect(a != b) }
            }
        }
        // The whole point of the change: "finished" must never compare equal to "pre-load / stopped".
        #expect(PlaybackState.ended != PlaybackState.idle)
    }

    @MainActor
    @Test("seek(to:) is a no-op in .ended (terminal, like .idle)")
    func seekIgnoredWhenEnded() async throws {
        let engine = try AetherEngine()
        engine.state = .ended
        await engine.seek(to: 42)
        // A guard miss would flip .ended -> .seeking/.playing; the state must stay terminal.
        #expect(engine.state == .ended)
    }

    @MainActor
    @Test("togglePlayPause() is a no-op in .ended")
    func togglePlayPauseIgnoredWhenEnded() throws {
        let engine = try AetherEngine()
        engine.state = .ended
        engine.togglePlayPause()
        #expect(engine.state == .ended)
    }

    // AE#1353: a seek on the AVPlayer itself after the end takes the session off `.ended`. The live half
    // runs against a real AVPlayer in `VODOpenSeekIntegrationTests`.

    @Test("AE#1353: the end-frame nudge and a parked tail stay at the end")
    func smallMovesKeepTheEnd() {
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 19.999, endedAt: 20.0))
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 20.0, endedAt: 20.0))
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 19.2, endedAt: 20.0))
        // The nudge goes 1 ms back from the last picture, up to 1 s before the end with an audio tail.
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 18.999, endedAt: 20.0))
    }

    @Test("AE#1353: a seek back leaves the end, measured from where the item ended")
    func seekBackLeavesTheEnd() {
        #expect(NativeAVPlayerHost.itemLeftEnd(itemSeconds: 5, endedAt: 20))
        // A synthesized end (#169) parks short of the duration; the margin counts from the park.
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 16.6, endedAt: 17.5))
        #expect(NativeAVPlayerHost.itemLeftEnd(itemSeconds: 15.0, endedAt: 17.5))
    }

    @Test("AE#1353: a reading that is not a number never leaves the end")
    func nonFiniteReadings() {
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: .nan, endedAt: 20))
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 5, endedAt: .infinity))
    }

    @Test("AE#1353: the state after the end follows the transport")
    func stateFollowsTransport() {
        #expect(AetherEngine.stateAfterLeavingEnd(transport: .paused) == .paused)
        #expect(AetherEngine.stateAfterLeavingEnd(transport: .playing) == .playing)
        #expect(AetherEngine.stateAfterLeavingEnd(transport: .waitingToPlayAtSpecifiedRate) == .loading)
    }
}
