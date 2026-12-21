import AVFoundation
import Testing
@testable import AetherEngine

/// AE#1353: a seek on the AVPlayer after the end takes the session off `.ended`. The live half runs
/// against a real AVPlayer in `VODOpenSeekIntegrationTests`.
@Suite(.timeLimit(.minutes(3)))
struct Issue1353EndedExternalSeekTests {

    @Test("the end-frame nudge and a parked tail stay at the end")
    func smallMovesKeepTheEnd() {
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 19.999, endedAt: 20.0))
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 20.0, endedAt: 20.0))
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 19.2, endedAt: 20.0))
        // The nudge goes 1 ms back from the last picture, up to 1 s before the end with an audio tail.
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 18.999, endedAt: 20.0))
    }

    @Test("a seek back leaves the end, measured from where the item ended")
    func seekBackLeavesTheEnd() {
        #expect(NativeAVPlayerHost.itemLeftEnd(itemSeconds: 5, endedAt: 20))
        // A synthesized end (#169) parks short of the duration; the margin counts from the park.
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 16.6, endedAt: 17.5))
        #expect(NativeAVPlayerHost.itemLeftEnd(itemSeconds: 15.0, endedAt: 17.5))
    }

    @Test("a reading that is not a number never leaves the end")
    func nonFiniteReadings() {
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: .nan, endedAt: 20))
        #expect(!NativeAVPlayerHost.itemLeftEnd(itemSeconds: 5, endedAt: .infinity))
    }

    @Test("the state after the end follows the transport")
    func stateFollowsTransport() {
        #expect(AetherEngine.stateAfterLeavingEnd(transport: .paused) == .paused)
        #expect(AetherEngine.stateAfterLeavingEnd(transport: .playing) == .playing)
        #expect(AetherEngine.stateAfterLeavingEnd(transport: .waitingToPlayAtSpecifiedRate) == .loading)
    }
}
