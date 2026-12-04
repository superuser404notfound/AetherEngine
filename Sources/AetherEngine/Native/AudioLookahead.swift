import Foundation

/// Decision core for the live feeder's audio look-ahead pump (#107 audio chopping).
///
/// The combined feeder loop paces on the VIDEO renderer's queue, so interleaved audio can
/// never build more lead over the synchronizer clock than the video queue allows (<1 s
/// measured). On devices where software 1080i decode + deinterlace runs near or below
/// real time, that lead is zero and every feeder stall is an audible dropout. The pump
/// feeds audio packets from the DVR ring ahead of the combined cursor, bounded by
/// `targetLeadSeconds`, so audio delivery is independent of video decode pace.
enum AudioLookaheadPolicy {
    /// Decoded-audio lead the pump maintains over the synchronizer clock. Bounds renderer
    /// memory (~1.5 MB PCM at 4 s stereo Float32 48 kHz) while surviving multi-second
    /// feeder stalls.
    static let targetLeadSeconds = 4.0

    /// Pre-arm packet budget per pump pass: enough to coax first buffers out of a
    /// delay-heavy decoder so the clock can arm, without racing through the whole ring
    /// when a track never produces output.
    static let preArmPacketBudget = 64

    enum Verdict: Equatable {
        case feed
        case stop
    }

    /// Live-edge underrun handling: when the source itself delivers below real time and the
    /// pump drains the ring at the edge, the free-running synchronizer clock would outrun the
    /// stream permanently (every later sample arrives in the clock's past = continuous
    /// chopping that never recovers). Pause the clock and rebuffer instead, exactly like the
    /// native path's AVPlayer stall handling.
    static let underrunPauseLeadSeconds = 0.15
    static let rebufferResumeLeadSeconds = 2.0
    /// Shorter resume lead for a one-shot initial burst gap on ringless live startup, before
    /// the stream has built steady lead. Avoids holding silence for ~0.5 s over frame 0 while
    /// preserving the full 2.0 s cushion for any subsequent mid-stream stall.
    static let startupRebufferResumeLeadSeconds = 0.5
    /// Forward compressed read-ahead window (seconds) for ringless software Live, allowing upstream
    /// bursts and post-stall catch-up to grow the packet cushion well past a 4 s startup lead.
    static let directLivePacketReadAheadSeconds = 16.0
    /// Progressive rebuffer cushion step and ceiling for ringless Live sessions experiencing
    /// repeated underruns: starts at 2 s and steps up (+2 s per stall, up to 8 s) so periodic
    /// jitter does not keep triggering stalls every few seconds.
    static let directLiveRebufferResumeLeadStepSeconds = 2.0
    static let directLiveMaxRebufferResumeLeadSeconds = 8.0

    /// Target audio resume lead for ringless software Live playback: keeps fast-start (0.5 s) before
    /// steady lead is established, then escalates progressively (2 -> 4 -> 6 -> 8 s) across stalls.
    static func directLiveResumeLeadSeconds(steadyLeadReached: Bool, stallCount: Int) -> Double {
        guard steadyLeadReached else { return startupRebufferResumeLeadSeconds }
        let steps = max(0, stallCount - 1)
        return min(
            rebufferResumeLeadSeconds + Double(steps) * directLiveRebufferResumeLeadStepSeconds,
            directLiveMaxRebufferResumeLeadSeconds
        )
    }

    /// Ensures the demux loop's audio read gate stays strictly above the active rebuffer resume lead
    /// so `waitForRenderer(.readGate)` never lifts the hold before the target cushion is rebuilt.
    static func directLiveTargetAudioLeadSeconds(
        baseTargetSeconds: Double = targetLeadSeconds,
        resumeLeadSeconds: Double
    ) -> Double {
        max(baseTargetSeconds, resumeLeadSeconds + 2.0)
    }

    /// Scales the parked video packet ceiling alongside an escalated direct-live audio lead so high
    /// frame-rate streams (e.g. 60 fps) do not saturate the packet count gate ahead of `resumeLead`.
    static func directLiveParkedVideoCap(
        baseCap: Int,
        targetLeadSeconds: Double,
        frameRate: Double?
    ) -> Int {
        guard targetLeadSeconds > Self.targetLeadSeconds else { return baseCap }
        let fps = frameRate.flatMap { $0.isFinite && $0 > 0 ? min($0, 240) : nil } ?? SoftwareReadGateBudget.fallbackFrameRate
        let packets = Int((targetLeadSeconds * fps).rounded(.up)) + SoftwareReadGateBudget.parkedVideoMargin
        return max(baseCap, min(2048, packets))
    }

    /// AE#1025: a lead this far below zero means the clock has run a full second past the last
    /// audio fed, which an exactly-realtime origin (whose lead sits at its start offset) never
    /// reaches. It opens the on-demand pause arm for a source that is slower than real time from
    /// the first byte and therefore never builds `rebufferResumeLeadSeconds` to latch it.
    static let starvedLeadSeconds = -1.0

    /// Whether the software host's on-demand pause arm is open. It stays open once opened, until
    /// a seek resets it: either the source proved it can deliver a real lead, or it proved it
    /// cannot keep up at all.
    static func pauseArmOpens(wasOpen: Bool, lead: Double) -> Bool {
        wasOpen || lead >= rebufferResumeLeadSeconds || lead <= starvedLeadSeconds
    }

    enum ClockAction: Equatable {
        case none
        case pauseForRebuffer
        case resume
    }

    /// `bufferedAheadSeconds` is the media the source has delivered ahead of the clock, and
    /// `resumeCushionSeconds` how much of it a resume waits for (AE#813: a source that delivers a
    /// whole segment at a time would otherwise resume the moment a late segment lands, with nothing
    /// to cover the next one). nil waits for the audio lead alone.
    static func clockAction(
        rebuffering: Bool,
        lastFedAudioPTS: Double,
        clockSeconds: Double,
        atRingEnd: Bool,
        sourceEnded: Bool,
        bufferedAheadSeconds: Double = .infinity,
        resumeCushionSeconds: Double? = nil
    ) -> ClockAction {
        let lead = lastFedAudioPTS.isFinite ? lastFedAudioPTS - clockSeconds : 0
        if rebuffering {
            // sourceEnded: nothing more will arrive; resume and drain what is queued.
            if sourceEnded { return .resume }
            guard lead >= rebufferResumeLeadSeconds else { return .none }
            if let cushion = resumeCushionSeconds, !(bufferedAheadSeconds >= cushion) { return .none }
            return .resume
        }
        // Only a DRY ring at the edge is a source underrun. A low lead with packets still
        // in the ring is decode lag; the next pump pass refills it without touching the clock.
        return (atRingEnd && !sourceEnded && lead < underrunPauseLeadSeconds) ? .pauseForRebuffer : .none
    }

    /// AE#1168: how far a hold is from the resume `clockAction` grants. The resume needs the audio lead
    /// at `rebufferResumeLeadSeconds` and, with a cushion, that much media buffered ahead too, so the
    /// reading names whichever of the two is further from its threshold. The fraction then reaches 1
    /// exactly when both conditions of `clockAction` hold. An infinite `bufferedAheadSeconds` passes the
    /// cushion there, and a NaN fails it, so they read as met and as empty here.
    static func rebufferProgress(
        lastFedAudioPTS: Double,
        clockSeconds: Double,
        bufferedAheadSeconds: Double = .infinity,
        resumeCushionSeconds: Double? = nil,
        resumeLeadSeconds: Double = rebufferResumeLeadSeconds
    ) -> RebufferProgress {
        let lead = lastFedAudioPTS.isFinite && clockSeconds.isFinite ? lastFedAudioPTS - clockSeconds : 0
        let leadReading = RebufferProgress(bufferedSeconds: lead, targetSeconds: resumeLeadSeconds)
        guard let cushion = resumeCushionSeconds, bufferedAheadSeconds != .infinity else { return leadReading }
        let cushionReading = RebufferProgress(
            bufferedSeconds: bufferedAheadSeconds.isNaN ? 0 : bufferedAheadSeconds, targetSeconds: cushion)
        guard let cushionFraction = cushionReading.fraction, let leadFraction = leadReading.fraction
        else { return leadReading }
        return cushionFraction < leadFraction ? cushionReading : leadReading
    }

    /// AE#1121: the clock rule for software Live without a DVR window, which reads its source through
    /// `DirectLiveAudioReadAhead` and has no ring. An empty read-ahead is that route's dry ring, so the
    /// feeder's rule applies unchanged, without the VOD pause arm: a live source that sits under the
    /// underrun lead with nothing queued is about to chop either way. A session whose audio never
    /// produced a buffer (the clock armed off video, #337) has no lead to lose and never pauses.
    ///
    /// `clockRunning` is whether the synchronizer actually advances. A host `play()` or `setRate` during
    /// the hold restarts it while the hold is still on, and such a clock is judged by the underrun rule
    /// again. `sourceDry` is read only when the lead is under the underrun point, since it takes the
    /// read-ahead's lock.
    static func directLiveClockAction(
        rebuffering: Bool,
        clockRunning: Bool,
        lastFedAudioPTS: Double,
        clockSeconds: Double,
        resumeLeadSeconds: Double = rebufferResumeLeadSeconds,
        sourceDry: () -> Bool
    ) -> ClockAction {
        guard lastFedAudioPTS.isFinite, clockSeconds.isFinite else { return .none }
        let lead = lastFedAudioPTS - clockSeconds
        if rebuffering {
            if lead >= resumeLeadSeconds { return .resume }
            guard clockRunning else { return .none }
        }
        return lead < underrunPauseLeadSeconds && sourceDry() ? .pauseForRebuffer : .none
    }

    /// The shortest source wait `directLiveSourceWaitSeconds` hands out, so a clock that is already
    /// under the underrun lead costs at most this many wakes a second until the pause lands.
    static let directLiveMinimumWaitSeconds = 0.05

    /// AE#1121: how long the ringless live loop may wait on an empty source before its clock reaches
    /// the underrun point. The loop is the only thread that can pause the clock, and an unbounded wait
    /// there let a stalled source run the clock past every sample it had. nil sleeps until data
    /// arrives: nothing can underrun while the clock stands (paused, held for a rebuffer, unarmed),
    /// while nothing here may pause it (background audio paces on its own renderer), or while no
    /// audio has been fed.
    static func directLiveSourceWaitSeconds(
        clockArmed: Bool,
        clockRunning: Bool,
        lastFedAudioPTS: Double,
        clockSeconds: Double,
        rate: Float
    ) -> TimeInterval? {
        guard clockArmed, clockRunning, rate > 0,
              lastFedAudioPTS.isFinite, clockSeconds.isFinite else { return nil }
        let untilUnderrun = (lastFedAudioPTS - clockSeconds - underrunPauseLeadSeconds) / Double(rate)
        return max(untilUnderrun, directLiveMinimumWaitSeconds)
    }

    /// Whether fed audio holds `targetLeadSeconds` over an armed clock: `decide`'s stop. No audio fed yet
    /// counts as lead 0, the most starved state there is.
    static func leadReached(lastFedAudioPTS: Double, clockSeconds: Double, targetLeadSeconds: Double) -> Bool {
        decide(clockArmed: true, preArmPacketsFed: 0, lastFedAudioPTS: lastFedAudioPTS,
               clockSeconds: clockSeconds, targetLeadSeconds: targetLeadSeconds) == .stop
    }

    static func decide(
        clockArmed: Bool,
        preArmPacketsFed: Int,
        lastFedAudioPTS: Double,
        clockSeconds: Double,
        targetLeadSeconds: Double = targetLeadSeconds
    ) -> Verdict {
        guard clockArmed else {
            // Before arming the clock reads garbage, so lead is meaningless; feed a bounded
            // burst until the first decoded buffers arm it.
            return preArmPacketsFed < preArmPacketBudget ? .feed : .stop
        }
        // Deliberately not gated on renderer.isReadyForMoreMediaData: the audio renderer
        // flips it at ~1.5 s queued, but keeps buffering enqueues fine (AudioOutput.enqueue
        // is unconditional by design). The lead target is the actual bound.
        let lead = lastFedAudioPTS.isFinite ? lastFedAudioPTS - clockSeconds : 0
        return lead < targetLeadSeconds ? .feed : .stop
    }
}

/// Cursor + fed-PTS state for the audio look-ahead pump, shared between the feeder thread
/// (advances) and seek paths (reset alongside the combined feed cursor). Lock-guarded, safe
/// to capture in @Sendable closures.
final class AudioLookaheadState: @unchecked Sendable {
    private let lock = NSLock()
    private var cursor = 0
    private var lastFedPTS = Double.nan

    /// Reposition after a DVR seek (mirrors `setFeedCursor`). Clears the fed PTS so the
    /// next pump pass treats lead as zero instead of comparing against a pre-seek PTS.
    func reset(to seq: Int) {
        lock.lock()
        cursor = seq
        lastFedPTS = .nan
        lock.unlock()
    }

    /// Raise the cursor to at least `seq` (pump entry alignment with the combined cursor,
    /// self-heals after ring eviction clamps). Raising means the pump lost track of what
    /// was fed, so the stale fed PTS is cleared. Returns the aligned cursor.
    func align(to seq: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        if cursor < seq {
            cursor = seq
            lastFedPTS = .nan
        }
        return cursor
    }

    /// Compare-and-advance from `old`; a concurrent seek reset wins and the fed PTS is not
    /// committed. `fedPTS` is nil for skipped (video / unreadable) entries.
    func advance(from old: Int, fedPTS: Double?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard cursor == old else { return false }
        cursor = old + 1
        if let fedPTS { lastFedPTS = fedPTS }
        return true
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return cursor
    }

    var lastFedAudioPTS: Double {
        lock.lock()
        defer { lock.unlock() }
        return lastFedPTS
    }
}
