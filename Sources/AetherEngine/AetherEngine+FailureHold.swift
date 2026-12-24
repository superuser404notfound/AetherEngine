import AVFoundation
import Combine

// AE#1426: a stop that is a failure still being confirmed.
//
// When an item fails mid-play AVPlayer drops to rate 0 at once, and the engine then watches for a few
// seconds whether it recovers (`confirmFailureAfterPlayback`, the #93 item-death revive). AVPlayer
// reports that stop like a pause. Published as `.paused` it told the host that someone had stopped
// playback, and a host that reopens the source after `.error` came back paused.
//
// For those seconds the session is what a rebuffer already is: `state` stays `.playing`, `isBuffering`
// is true, `playbackPhase` reads `.rebuffering`. It holds only while nobody stopped playback: a pause,
// an interruption or a removed output ends it, and so does a failure that is withdrawn.

/// Where a mid-play item failure stands.
enum FailureConfirmation {
    /// No failure of the current item to decide.
    case none
    /// The item failed; the engine is watching whether it recovers.
    case running
    /// It recovered, or at least did not stand as a failure.
    case withdrawn
}

extension AetherEngine {

    func wireFailureHold(host: NativeAVPlayerHost) {
        host.$failureConfirmation
            .sink { [weak self, weak host] confirmation in
                guard let self, let host else { return }
                switch confirmation {
                // The item was replaced in place. The fresh one starts from the stop the dead one left, so
                // the hold goes on until it rolls (`failureHoldAbsorbs`). A new session resets it itself.
                case .none: break
                // A failure of a paused session stopped nothing.
                case .running where host.transportIntentIsPlaying && self.state != .paused: self.beginFailureHold()
                case .running: break
                case .withdrawn: self.endFailureHold()
                }
            }
            .store(in: &nativeCancellables)
        // A pause while the player already stands still moves no status, on `pause()` or on AVPlayer directly.
        // Only a change of intent counts: the recoveries call `host.play()` on an intent that never moved,
        // also after a call or an unplugged output. `play()` asks for the hold itself.
        host.$playIntent
            .removeDuplicates()
            .sink { [weak self, weak host] plays in
                guard let self, let host else { return }
                if plays { self.resumeFailureHold(host: host) } else { self.endFailureHold() }
            }
            .store(in: &nativeCancellables)
    }

    /// Someone pressed play while the failure is still being confirmed, after a stop of their own.
    func resumeFailureHold(host: NativeAVPlayerHost) {
        if host.failureConfirmation == .running { beginFailureHold() }
    }

    /// The session wants to play and its item has failed. An interruption is a stop of its own.
    private func beginFailureHold() {
        guard !audioInterruptionActive, state == .playing || state == .seeking || state == .paused else { return }
        failureHoldsPlay = true
        guard state == .paused else { return }
        state = .playing
        isBuffering = true
    }

    /// The stop is no longer the failure's. AVPlayer has nothing new to report, so what it already
    /// reported is published here.
    func endFailureHold() {
        guard failureHoldsPlay else { return }
        failureHoldsPlay = false
        guard state == .playing, nativeHost?.timeControlStatus == .paused else { return }
        state = .paused
        isBuffering = false
    }

    /// The failure was decided and `state` already says so, which leaves nothing to publish.
    func discardFailureHold() {
        guard failureHoldsPlay else { return }
        failureHoldsPlay = false
        isBuffering = false
    }

    /// Whether a transport status is the failure's own stop, published as a rebuffer instead of a pause.
    /// A player that rolls again has recovered: a stop after that is a new one.
    func failureHoldAbsorbs(_ status: AVPlayer.TimeControlStatus) -> Bool {
        if status == .playing { failureHoldsPlay = false }
        guard failureHoldsPlay, status != .playing, state == .playing else { return false }
        isBuffering = true
        return true
    }
}
