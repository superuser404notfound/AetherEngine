import Foundation

/// AE#549: what a renderer path's `play()` does with a clock that the host itself did not stop.
///
/// Both renderer hosts resume their synchronizer only inside `if pausedByHost`. That is right for the
/// pause they issued, and it leaves no door at all for a clock the SYSTEM stopped. Field log
/// (AetherPlayer 0.18.1, iPhone 17 Pro, iOS 27): an AirPlay route switch arrived as an audio session
/// interruption, the engine's auto-resume ran and said so (`autoResume=true`), and the clock stood at
/// 10.81 s for the remaining two minutes of the session with 3.79 s of decoded video in hand and
/// nothing consuming it.
///
/// The two other states that stop this clock without a host pause are excluded rather than restarted,
/// because each owns a resume of its own and knows something this decision does not: a rebuffer
/// restarts the clock when its lead is back, and an end-of-media park (AE#374) is the source running
/// out, which `AetherEngine.play()` answers with a rewind.
///
/// An unarmed clock is left alone for the #107 reason: a rate change on a synchronizer that has no
/// media at its time wedges the delayed-rate-change machinery permanently, and the arming `seekClock`
/// on the first decoded sample picks the rate up by itself.
enum RendererClockResume {

    enum Action: Equatable {
        /// The host paused this clock, so its own rate resume applies.
        case resumeHostPause
        /// Nobody on this side stopped this clock and it is not running: re-anchor it where it stands.
        case restartStalledClock
        /// Leave it: it runs, it is not armed yet, or it belongs to a rebuffer or an ended source.
        case none
    }

    static func onPlay(
        hostPaused: Bool,
        clockArmed: Bool,
        synchronizerRate: Float,
        rebuffering: Bool,
        parkedAtEndOfMedia: Bool
    ) -> Action {
        if hostPaused { return .resumeHostPause }
        guard clockArmed, !rebuffering, !parkedAtEndOfMedia, synchronizerRate == 0 else { return .none }
        return .restartStalledClock
    }

    /// AE#549: re-anchor a master clock that stopped without a host pause, where it stands.
    @MainActor
    static func restartStalledClock(audioOutput: AudioOutput?, rate: Float, logPrefix: String) {
        guard let aOut = audioOutput else { return }
        // A second play() right after the first can land here too, while the synchronizer still reads
        // rate 0 and the time before a seek.
        let from = aOut.resumeTime
        EngineLog.emit(
            "\(logPrefix) AE#549: the clock stopped without a pause of ours; restarting at "
            + "\(String(format: "%.3f", from.seconds))s rate=\(rate) "
            + "(was \(aOut.rate), renderer self-flushes=\(aOut.automaticFlushCount))",
            category: .swPlayback
        )
        aOut.seekClock(to: from, rate: rate)
    }

    /// AE#374 / #694: park the master clock at end of media, logging the parked position.
    /// Returns true if an output was present and parked.
    @MainActor
    @discardableResult
    static func parkClockNow(audioOutput: AudioOutput?, notAfter latest: Double = .infinity, logPrefix: String) -> Bool {
        guard let aOut = audioOutput else { return false }
        aOut.pause(notAfter: latest)
        EngineLog.emit(
            "\(logPrefix) end of media: clock parked at "
            + "\(String(format: "%.3f", aOut.currentTimeSeconds))s",
            category: .swPlayback
        )
        return true
    }
}

/// Thread-safe transport flags and wake condition shared by `SoftwarePlaybackHost` and
/// `AudioPlaybackHost`. Written on the main actor and read on demux/feeder threads.
final class RendererTransportFlags: @unchecked Sendable {
    let lock = NSLock()
    let condition = NSCondition()
    private var _isPlaying: Bool = false
    private var _stopRequested: Bool = false
    private var _lastRate: Float = 1.0

    var isPlaying: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _isPlaying }
        set {
            lock.lock(); _isPlaying = newValue; lock.unlock()
            broadcast()
        }
    }

    var stopRequested: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _stopRequested }
        set {
            lock.lock(); _stopRequested = newValue; lock.unlock()
            broadcast()
        }
    }

    var lastRate: Float {
        get { lock.lock(); defer { lock.unlock() }; return _lastRate }
        set { lock.lock(); _lastRate = newValue; lock.unlock() }
    }

    func broadcast() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }
}
