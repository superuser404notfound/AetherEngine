import Foundation

/// AE#374: what the software path's master clock does once the producer is done.
///
/// `AVSampleBufferRenderSynchronizer` is the master clock for the whole software session, and nothing
/// used to stop it at end of media: the demux loop drained, published `.ended` and parked its own
/// threads, but left the synchronizer at rate 1. So `currentTime` kept walking past `duration` for as
/// long as the host held the session, and the 1 Hz `[SWDiag]` line kept reporting an `aLead` falling at
/// exactly 1.00 per second, which is the shape of a session drifting rather than of one that finished.
/// A downstream host read those lines as evidence of a clock defect, and so did this repo. The native
/// path parks on its final sample; this is what makes the two agree.
enum SoftwareEndOfMediaClock {

    /// Longest the clock may keep running after the last packet, so a queued audio tail plays out
    /// instead of being cut off. Bounded because the anchor is a stream value: a broken PTS must not
    /// buy an unbounded runway on a session that is already over.
    static let maxTailPlayoutSeconds: TimeInterval = 5.0

    /// Seconds to let the clock run before parking it: the decoded audio still ahead of the playhead,
    /// clamped. Zero (park now) when the source carries no audio, when its PTS is unusable, or when the
    /// clock has already passed it, which is the normal VOD case because the demux loop reports the end
    /// only once the clock has reached the last video frame (`EndOfMediaTail`).
    static func tailPlayoutSeconds(clockSeconds: Double, lastAudioPts: Double) -> TimeInterval {
        guard clockSeconds.isFinite, lastAudioPts.isFinite else { return 0 }
        let remaining = lastAudioPts - clockSeconds
        guard remaining > 0 else { return 0 }
        return min(remaining, maxTailPlayoutSeconds)
    }

    /// Where a late park puts the clock: back on `latest` when the clock has run past it, nil (park
    /// where it stands) otherwise or when either value is unusable.
    static func parkSeconds(clockSeconds: Double, notAfter latest: Double) -> Double? {
        guard clockSeconds.isFinite, latest.isFinite, clockSeconds > latest else { return nil }
        return latest
    }

    /// Whether the end-of-media drain may stop waiting for the parked video: every packet still
    /// parked is timed before the clock, so none of it can be shown on time, and a stopped timebase
    /// never takes a late frame. False while any of it is still ahead of the clock, or when either
    /// side has no usable time.
    static func parkedTailIsBehindClock(newestParkedSeconds: Double, clockSeconds: Double) -> Bool {
        guard newestParkedSeconds.isFinite, clockSeconds.isFinite else { return false }
        return newestParkedSeconds < clockSeconds
    }
}

/// AE#1420: the wait for the last frames at the end of an on-demand source. The decoder's frame threads
/// hold up to 15 frames until they are drained, and a source without sound has no audio tail that would
/// keep the clock running for them. Used on the demux thread only.
final class EndOfMediaTail {

    /// How long a clock that does not move is waited for. A stalled one must not keep the end away.
    static let standstillSeconds: TimeInterval = 2

    private let targetSeconds: Double
    private var highestClockSeconds: Double
    private var lastAdvance: DispatchTime

    init(lastFrameSeconds: Double, clockSeconds: Double, now: DispatchTime = .now()) {
        // Same bound as the audio tail: a broken timestamp must not buy an unbounded runway.
        targetSeconds = min(lastFrameSeconds, clockSeconds + SoftwareEndOfMediaClock.maxTailPlayoutSeconds)
        highestClockSeconds = clockSeconds
        lastAdvance = now
    }

    /// False once the clock is on the last frame, unreadable, or standing still for too long.
    func isStillPlaying(clockSeconds: Double, now: DispatchTime) -> Bool {
        guard targetSeconds.isFinite, clockSeconds.isFinite, clockSeconds < targetSeconds else { return false }
        if clockSeconds > highestClockSeconds {
            highestClockSeconds = clockSeconds
            lastAdvance = now
        }
        return now.uptimeNanoseconds < lastAdvance.uptimeNanoseconds + UInt64(Self.standstillSeconds * 1e9)
    }

    /// A pause does not count as standing still.
    func resumed(now: DispatchTime) { lastAdvance = now }
}
