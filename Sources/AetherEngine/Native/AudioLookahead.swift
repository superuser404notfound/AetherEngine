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
    /// to cover the next one). nil waits for the audio lead alone. `ringAtHeadroom` signals that the
    /// reader is held by `LiveReadPacer` before evicting the active cursor: nothing more can arrive
    /// until the clock drains, so a hold resumes immediately and a running clock does not pause again.
    static func clockAction(
        rebuffering: Bool,
        lastFedAudioPTS: Double,
        clockSeconds: Double,
        atRingEnd: Bool,
        sourceEnded: Bool,
        bufferedAheadSeconds: Double = .infinity,
        resumeCushionSeconds: Double? = nil,
        ringAtHeadroom: Bool = false
    ) -> ClockAction {
        let lead = lastFedAudioPTS.isFinite ? lastFedAudioPTS - clockSeconds : 0
        if rebuffering {
            // sourceEnded / ringAtHeadroom: nothing more can arrive until playback drains; resume.
            if sourceEnded || ringAtHeadroom { return .resume }
            guard lead >= rebufferResumeLeadSeconds else { return .none }
            if let cushion = resumeCushionSeconds, !(bufferedAheadSeconds >= cushion) { return .none }
            return .resume
        }
        // Only a DRY ring at the edge is a source underrun. A low lead with packets still
        // in the ring is decode lag; the next pump pass refills it without touching the clock.
        return (atRingEnd && !sourceEnded && !ringAtHeadroom && lead < underrunPauseLeadSeconds)
            ? .pauseForRebuffer : .none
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
    /// A source that keeps sending video while its audio stops is not dry: no wait brings the missing
    /// audio, so the picture plays on through the hole, and a hold that began before the hole showed
    /// ends as soon as it does. `newestVideoPTS` is the newest video read, NaN when none is known, and
    /// `videoReadSinceAudioSeconds` how far it moved on since audio was last fed. That distance, and not the
    /// one between the two timestamps, shows a hole: a source may send its audio seconds behind its video for
    /// as long as it plays, and after a stall such a session has to wait for its audio.
    ///
    /// `clockRunning` is whether the output last commanded a running clock (`AudioOutput.isCommandedToRun`),
    /// not the synchronizer's own rate. That one can still read as running just after the pause that began
    /// the hold, and the hold would then end at the underrun point with no host call. A host `play()` or
    /// `setRate` during the hold restarts the clock while the hold is still on, and such a clock is judged by
    /// the underrun rule again: still dry and under the point it pauses, at or over it the hold is over. A source
    /// that delivers exactly in real time never builds `rebufferResumeLeadSeconds` under a running clock,
    /// so waiting for that lead there would report a rebuffer for as long as it plays. `pauseLeadSeconds` is
    /// that underrun point, and the start lead for as long as a live start is held, so a host `play()` that
    /// follows the load does not cut the hold short. `sourceDry` is read only when the lead is under the
    /// point, since it takes the read-ahead's lock.
    static func directLiveClockAction(
        rebuffering: Bool,
        clockRunning: Bool,
        lastFedAudioPTS: Double,
        newestVideoPTS: Double = .nan,
        videoReadSinceAudioSeconds: Double = 0,
        clockSeconds: Double,
        pauseLeadSeconds: Double = underrunPauseLeadSeconds,
        resumeLeadSeconds: Double = rebufferResumeLeadSeconds,
        sourceDry: () -> Bool
    ) -> ClockAction {
        guard lastFedAudioPTS.isFinite, clockSeconds.isFinite else { return .none }
        let lead = lastFedAudioPTS - clockSeconds
        let videoLead = newestVideoPTS - clockSeconds
        let audioIsMissing = videoReadSinceAudioSeconds >= missingAudioSeconds
        if rebuffering {
            if lead >= resumeLeadSeconds { return .resume }
            if audioIsMissing, videoLead >= missingAudioSeconds { return .resume }
            guard clockRunning else { return .none }
            if lead >= pauseLeadSeconds { return .resume }
        }
        if audioIsMissing, videoLead >= underrunPauseLeadSeconds { return .none }
        return lead < pauseLeadSeconds && sourceDry() ? .pauseForRebuffer : .none
    }

    /// This much video read without any audio in between means the source has no audio for that stretch,
    /// rather than audio that is late: a constant offset between the tracks still brings audio all the time.
    static let missingAudioSeconds = 1.0

    /// Moves the mark `videoReadSinceAudioSeconds` is measured from when the video steps from `previous` to
    /// `newest`. One long step (a radio channel's still pictures, or lost video) is not video read without
    /// audio, so the mark goes along with it. Otherwise every still picture would end a rebuffer early.
    static func audioMark(_ mark: Double, videoSteppedFrom previous: Double, to newest: Double) -> Double {
        guard mark.isFinite, previous.isFinite else { return newest }
        let step = newest - previous
        return step >= missingAudioSeconds ? mark + step : mark
    }

    enum LiveStartHold: Equatable {
        case wait
        case hold
        case over
    }

    /// Whether a ringless live start is held for `LoadOptions.liveStartAudioLeadSeconds`: once, after
    /// the first picture is due, so the viewer has a still picture during the hold and not a black one.
    /// A start that had the lead, or that found the source with packets queued for
    /// `startHoldWindowSeconds`, plays on without one.
    static func liveStartHold(
        startLeadSeconds: Double, lead: Double, firstPicturePTS: Double, clockSeconds: Double
    ) -> LiveStartHold {
        let shown = clockSeconds - firstPicturePTS
        guard shown >= startPictureSeconds else { return .wait }
        return lead >= startLeadSeconds || shown > startHoldWindowSeconds ? .over : .hold
    }

    /// The PTS `liveStartHold` measures from, given the one so far (NaN before it) and the PTS of the video
    /// packet just read. A live source is joined between two keyframes as a rule. The video in front of the
    /// first one never becomes a picture, and counting from it would end the hold before it began, or stop
    /// the clock on a black screen.
    static func firstPicture(_ mark: Double, videoRead: Double, awaitsKeyframe: Bool) -> Double {
        mark.isNaN && !awaitsKeyframe ? videoRead : mark
    }

    static let startHoldWindowSeconds = 1.0

    /// The lead an underrun waits for on a session that asked for a live start lead. One late delivery
    /// waits for that lead alone, since a source that delivers in real time takes as long to build a
    /// lead as the lead is. A second one within `steadyAfterHoldSeconds` shows a source that does not
    /// keep up, and waits for `rebufferResumeLeadSeconds`. `secondsSinceHold` is NaN before the first.
    static func underrunResumeLead(startLeadSeconds: Double?, secondsSinceHold: Double) -> Double {
        guard let startLeadSeconds, !(abs(secondsSinceHold) < steadyAfterHoldSeconds) else {
            return rebufferResumeLeadSeconds
        }
        return min(startLeadSeconds, rebufferResumeLeadSeconds)
    }

    static let steadyAfterHoldSeconds = 30.0

    /// The clock runs this far past the first picture before the start hold, so the renderer has shown it.
    static let startPictureSeconds = 0.04

    /// `LoadOptions.liveStartAudioLeadSeconds`, validated: nil for a value that asks for no hold, at most
    /// the lead a rebuffer resumes at.
    static func liveStartLead(_ requested: Double?) -> Double? {
        guard let requested, requested.isFinite, requested > underrunPauseLeadSeconds else { return nil }
        return min(requested, rebufferResumeLeadSeconds)
    }

    /// The shortest source wait `sourceWaitSeconds` hands out, so a clock that is already
    /// under the underrun lead costs at most this many wakes a second until the pause lands.
    static let minimumSourceWaitSeconds = 0.05

    /// AE#1121: how long the ringless live loop may wait on an empty source before its clock reaches
    /// the underrun point. The loop is the only thread that can pause the clock, and an unbounded wait
    /// there let a stalled source run the clock past every sample it had. nil sleeps until data
    /// arrives: nothing can underrun while the clock stands (paused, held for a rebuffer, unarmed),
    /// while nothing here may pause it (background audio paces on its own renderer), or while no
    /// audio has been fed.
    ///
    /// AE#1401: the on-demand loop waits by the same rule. While its pause arm is shut it passes
    /// `starvedLeadSeconds`, the lead that opens the arm, since waking earlier could pause nothing.
    static func sourceWaitSeconds(
        clockArmed: Bool,
        clockRunning: Bool,
        lastFedAudioPTS: Double,
        clockSeconds: Double,
        rate: Float,
        pauseLeadSeconds: Double = underrunPauseLeadSeconds
    ) -> TimeInterval? {
        guard clockArmed, clockRunning, rate > 0,
              lastFedAudioPTS.isFinite, clockSeconds.isFinite else { return nil }
        let untilUnderrun = (lastFedAudioPTS - clockSeconds - pauseLeadSeconds) / Double(rate)
        return max(untilUnderrun, minimumSourceWaitSeconds)
    }

    /// How often an on-demand loop in a rebuffer hold looks up from an empty source.
    static let heldSourceWaitSeconds = 0.25

    /// A host `play()` or `setRate` in the hold starts the clock, and only the loop puts it back. Asleep
    /// until data arrives, it let the film run on for the rest of the outage.
    static func onDemandWait(_ wait: TimeInterval?, inRebufferHold: Bool) -> TimeInterval? {
        guard inRebufferHold else { return wait }
        return min(wait ?? heldSourceWaitSeconds, heldSourceWaitSeconds)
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
