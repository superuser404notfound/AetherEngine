import Foundation

/// How far a mid-playback rebuffer is from resuming (AE#1168). Published as
/// `AetherEngine.rebufferProgress`, non-nil exactly while `playbackPhase` is `.rebuffering`.
///
/// A target exists only where the engine itself decides when playback resumes:
/// - The software host always owns its resume, so it reports both figures.
/// - The AVPlayer video paths report the buffered seconds, and a target only for a live session
///   loaded with `LoadOptions.liveRebufferResumeSeconds`, because only then does the engine resume.
///   Without it AVPlayer resumes on its own rate estimate, which no API exposes.
/// - The audio-only host reports neither.
public struct RebufferProgress: Equatable, Sendable {
    /// Seconds buffered ahead of the playhead, by the measure the resume waits on. nil where the
    /// path cannot measure it.
    public let bufferedSeconds: Double?
    /// Seconds of buffer at which the engine resumes playback. nil where AVPlayer decides.
    public let targetSeconds: Double?

    public init(bufferedSeconds: Double?, targetSeconds: Double?) {
        self.bufferedSeconds = bufferedSeconds.map { $0.isFinite ? max(0, $0) : 0 }
        self.targetSeconds = targetSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    /// 0 to 1, or nil without both figures. Reaches 1 only when the resume condition is met. Playback
    /// can still resume earlier: AVPlayer may roll on its own before the engine's target, and the
    /// software host resumes at once when the source ends.
    public var fraction: Double? {
        guard let bufferedSeconds, let targetSeconds else { return nil }
        return min(1, bufferedSeconds / targetSeconds)
    }

    /// The smallest change of buffer that is published again.
    static let publishStepSeconds = 0.1

    /// Whether `next` differs enough from this reading to be worth publishing: 0.1 s of buffer, or a
    /// change of which figures are present. Keeps a pump that runs many times a second from flooding
    /// the main actor while the buffer creeps up.
    func differsNoticeably(from next: RebufferProgress) -> Bool {
        if (targetSeconds == nil) != (next.targetSeconds == nil) { return true }
        if let a = targetSeconds, let b = next.targetSeconds, abs(a - b) >= 0.05 { return true }
        switch (bufferedSeconds, next.bufferedSeconds) {
        case (nil, nil): return false
        case let (a?, b?): return abs(a - b) >= Self.publishStepSeconds || ((fraction ?? 0) < 1 && (next.fraction ?? 0) >= 1)
        default: return true
        }
    }
}

extension AetherEngine {
    /// AE#1168: the published reading for the session's backend, nil outside a rebuffer. Keyed on the
    /// phase, not on `isBuffering`: the raw flag is also up during a live join's hold, which the phase
    /// reports as `.loading` and no resume target of this kind applies to.
    nonisolated static func rebufferProgress(
        isRebuffering: Bool,
        backend: PlaybackBackend,
        software: RebufferProgress?,
        nativeBufferedAhead: Double?,
        nativeTarget: Double?
    ) -> RebufferProgress? {
        guard isRebuffering else { return nil }
        switch backend {
        case .software:
            // The pump publishes its first reading right behind the flag; until it lands nothing is known.
            return software ?? RebufferProgress(bufferedSeconds: nil, targetSeconds: nil)
        case .native:
            return RebufferProgress(bufferedSeconds: nativeBufferedAhead, targetSeconds: nativeTarget)
        case .audio, .none, .aether:
            return RebufferProgress(bufferedSeconds: nil, targetSeconds: nil)
        }
    }

    /// Re-read `rebufferProgress` from the active host. Called on every phase computation and on
    /// each host reading that can move it, and publishes only a reading that moved noticeably.
    ///
    /// A `@Published` sink runs before the property holds its new value, so a sink hands the value it
    /// received: `softwareReading` for the software host's reading, `nativeRanges` for AVPlayer's
    /// loaded ranges.
    func refreshRebufferProgress(phase: PlaybackPhase? = nil,
                                 softwareReading: RebufferProgress?? = nil,
                                 nativeRanges: [(Double, Double)]? = nil) {
        let isRebuffering = (phase ?? playbackPhase) == .rebuffering
        // The host reads below cost a ranges scan; outside a rebuffer the answer is nil without them.
        let native = isRebuffering && playbackBackend == .native ? nativeHost : nil
        let nativeAhead = native.map { host in
            nativeRanges.map { host.bufferedAhead(of: $0) } ?? host.bufferedAheadOfPlayhead
        }
        let next = Self.rebufferProgress(
            isRebuffering: isRebuffering,
            backend: audioAVPlayerActive ? .audio : playbackBackend,
            software: playbackBackend == .software ? (softwareReading ?? softwareHost?.rebufferProgress) : nil,
            nativeBufferedAhead: nativeAhead,
            nativeTarget: native?.liveRebufferResumeTargetNow)
        switch (rebufferProgress, next) {
        case (nil, nil): return
        case let (current?, next?) where !current.differsNoticeably(from: next): return
        default: rebufferProgress = next
        }
    }
}
