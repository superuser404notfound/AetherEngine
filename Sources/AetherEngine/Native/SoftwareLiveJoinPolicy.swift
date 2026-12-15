import Foundation

/// Where a live session on the software host starts playing, once what the source sends at connect
/// has landed.
///
/// A continuous live stream over HTTP (an IPTV panel's MPEG-TS form of a channel) opens with a burst:
/// the panel sends what it holds of the channel, 8 to 18 s of media measured on one panel, at link
/// speed, and real time after that. The feeder used to arm the clock on the first packet of that
/// burst, and since nothing on the software path ever catches up, the picture then ran the whole
/// burst behind the broadcast for as long as the channel played: 17 s on a channel whose native-path
/// session, which AVPlayer places a holdback behind the newest segment, ran 6 s behind. For live
/// sport that is the difference other players are judged by.
///
/// So a live join on the software host waits for the burst to land, then starts `leadSeconds` behind
/// the newest media, on the keyframe at or before that moment. The burst is landed when the ring has
/// grown no faster than real time over `calmWindowSeconds` (a source that delivers in real time is
/// calm from its first packets and starts after `minimumSettleSeconds`), or after
/// `maximumSettleSeconds` on a link that is still catching up, where the start takes what has
/// arrived. A ring holding less than `leadSeconds + minimumSkipSeconds` is played from its start:
/// there is nothing worth skipping. The media behind the start stays in the rewind ring.
///
/// Pure, so the rule is testable without a session; `SoftwarePlaybackHost` feeds it the ring's
/// first and newest PTS from the feeder thread until it decides.
struct SoftwareLiveJoinPolicy: Equatable {
    /// How far behind the newest media the picture starts. The audio pump keeps this much decoded
    /// audio ahead of the clock (`AudioLookaheadPolicy.targetLeadSeconds`), and a panel that hands
    /// over about a second of media at a time leaves the lead swinging within it.
    static let leadSeconds: Double = 4
    /// The burst is given at least this long to begin landing before the ring's growth is judged.
    static let minimumSettleSeconds: TimeInterval = 0.3
    /// After this long the start takes what has arrived, calm or not.
    static let maximumSettleSeconds: TimeInterval = 1.5
    /// Growth is judged over windows this long.
    static let calmWindowSeconds: TimeInterval = 0.25
    /// A ring that grew by more than this multiple of the wall clock over a window is still landing
    /// the burst.
    static let calmGrowthRatio: Double = 1.5
    /// A start is moved only when it skips at least this much; less is not worth a later keyframe.
    static let minimumSkipSeconds: Double = 2

    enum Decision: Equatable {
        /// Play from the ring's first packet.
        case fromStart
        /// Start on the keyframe at or before this source PTS.
        case place(targetPts: Double)
    }

    private var firstObservedAt: TimeInterval?
    private var windowStartPts: Double?
    private var windowStartAt: TimeInterval?

    /// Notes the ring's first and newest PTS at `now` (seconds on any monotonic clock); nil while the
    /// burst is still landing, then the decision, once. `leadSeconds` is the source's join lead,
    /// `SoftwareLiveHoldback.joinLeadSeconds` (AE#813). `minimumSpanSeconds` is a host's
    /// `liveEdgeCushionSeconds`: a settled ring shallower than that keeps waiting, at 1x on a realtime
    /// source, for at most `maximumSettleSeconds` plus the cushion, and then starts on what it holds.
    mutating func observe(firstPts: Double, newestPts: Double, at now: TimeInterval,
                          leadSeconds: Double = Self.leadSeconds,
                          minimumSpanSeconds: Double? = nil) -> Decision? {
        guard let firstObservedAt, let windowStartPts, let windowStartAt else {
            self.firstObservedAt = now
            self.windowStartPts = newestPts
            self.windowStartAt = now
            return nil
        }
        let elapsed = now - firstObservedAt
        var settled = elapsed >= Self.maximumSettleSeconds
        if !settled, elapsed >= Self.minimumSettleSeconds, now - windowStartAt >= Self.calmWindowSeconds {
            let grew = newestPts - windowStartPts
            let wall = now - windowStartAt
            if grew <= wall * Self.calmGrowthRatio {
                settled = true
            } else {
                self.windowStartPts = newestPts
                self.windowStartAt = now
            }
        }
        guard settled else { return nil }
        let span = newestPts - firstPts
        if let minimum = minimumSpanSeconds, !(span >= minimum),
           elapsed < Self.maximumSettleSeconds + minimum {
            return nil
        }
        guard span.isFinite, span >= leadSeconds + Self.minimumSkipSeconds else { return .fromStart }
        return .place(targetPts: newestPts - leadSeconds)
    }

    // MARK: - Keyframe alignment (AE#844)

    /// What a join that kept its cursor does before the first packet is fed.
    ///
    /// `.fromStart` and a `.place` with no keyframe past the cursor start on the ring's first packet,
    /// which a source joined mid-GOP puts ahead of its first keyframe. The audio pump arms the clock
    /// on that packet's audio, and the first picture only decodes at the keyframe: measured on an Apple
    /// TV 4K over Plex Live TV (HDHomeRun, H.264 1080i), 1.3 to 2.9 s of sound over a black screen on
    /// every join, on HDMI and AirPlay alike. So the start moves to the first keyframe, and nothing
    /// before it is decoded.
    ///
    /// The move takes media off the session's lead over the newest packet, and nothing on the software
    /// path wins it back. So once the keyframe is in, the start waits, the clock not yet armed, until
    /// the lead stands where the unmoved start had it, at most `AudioLookaheadPolicy.rebufferResumeLeadSeconds`.
    /// Both waits end at `maximumAlignmentWaitSeconds`: a stream with no keyframe by then starts where
    /// it stood, as before, and a keyframe without its lead starts anyway.
    enum Alignment: Equatable {
        /// Start where the cursor stands.
        case stay
        /// Move the cursor to the keyframe and start there.
        case snap
        /// Ask again shortly.
        case wait
    }

    static let maximumAlignmentWaitSeconds: TimeInterval = 3
    /// Media a live join without a ring drops before it gives up on a keyframe.
    static let maximumAlignmentSkipSeconds: Double = 6

    /// The same move on a live session without a DVR ring, which reads the source in order and cannot
    /// skip ahead: audio read before the first video keyframe is dropped instead of decoded, so the
    /// clock arms with the picture. `waited` is the time since the first dropped packet,
    /// `droppedSpanSeconds` the media it covered. A stream that flags no keyframe keeps its audio
    /// after `maximumAlignmentWaitSeconds`, or sooner on a burst.
    static func dropsAudioBeforeFirstKeyframe(waited: TimeInterval, droppedSpanSeconds: Double) -> Bool {
        waited < maximumAlignmentWaitSeconds && !(droppedSpanSeconds >= maximumAlignmentSkipSeconds)
    }

    /// The lead a move has to keep: what the unmoved start had over the newest media when the join
    /// was decided, at most the rebuffer resume lead. nil when either end is unknown.
    static func alignmentLead(cursorPts: Double?, newestPts: Double) -> Double? {
        guard let cursorPts, cursorPts.isFinite, newestPts.isFinite else { return nil }
        return min(AudioLookaheadPolicy.rebufferResumeLeadSeconds, max(0, newestPts - cursorPts))
    }

    /// `cursorSeq` is where the join stands, `keyframe` the first keyframe at or after it,
    /// `wantedLead` the join's `alignmentLead`, `newestPts` the newest media now, `waited` the time
    /// since the join was decided.
    static func alignment(cursorSeq: Int, keyframe: (seq: Int, pts: Double)?, wantedLead: Double?,
                          newestPts: Double, waited: TimeInterval, sourceEnded: Bool) -> Alignment {
        let giveUp = sourceEnded || waited >= maximumAlignmentWaitSeconds
        guard let keyframe else { return giveUp ? .stay : .wait }
        guard keyframe.seq > cursorSeq else { return .stay }
        guard !giveUp, let wantedLead, newestPts.isFinite else { return .snap }
        return newestPts - keyframe.pts >= wantedLead ? .snap : .wait
    }
}

/// AE#813: how far behind the newest media a software live session holds, from the unit its source
/// delivers in.
///
/// `SoftwareLiveJoinPolicy.leadSeconds` suits a continuous TS panel that hands over about a second at
/// a time. A live HLS ingest hands over a whole segment at a time, so on 10 s segments a 4 s lead ran
/// dry before the next segment landed: measured on an iPhone, `live source underrun` once per segment,
/// the audio lead falling 4 -> 3 -> 2 -> 1 -> 0 between them. The rebuffer then resumed at
/// `AudioLookaheadPolicy.rebufferResumeLeadSeconds` of audio, which the late segment supplies the
/// moment it lands, so the playhead never gained a cushion and the stall repeated on every segment.
///
/// So where the unit is known, the session holds one and a half units plus a second behind the newest
/// media (the ingest joins with the same `1.5 x` cover for the same reason), a rebuffer resumes only
/// once more than a unit stands ahead of the clock, a landing near the frontier is held back as far as
/// a join, and the live-edge verdict counts that distance plus one unit as the edge. A continuous source has no unit
/// and keeps every value it had before.
struct SoftwareLiveHoldback: Equatable, Sendable {
    /// Seconds of media the source delivers at once, nil for a continuous source.
    let deliveryUnitSeconds: Double?
    /// `LoadOptions.liveEdgeCushionSeconds`, validated: a floor under the join lead, the landing
    /// holdback and the rebuffer resume cushion, on a continuous source as on a segmented one.
    let edgeCushionSeconds: Double?

    static let continuous = SoftwareLiveHoldback(deliveryUnitSeconds: nil)

    /// Upper bound on the join lead, whatever the unit.
    static let maximumLeadSeconds: Double = 45
    /// Margin over one unit before a rebuffer resumes.
    static let resumeSlackSeconds: Double = 2

    init(deliveryUnitSeconds: Double?, edgeCushionSeconds: Double? = nil) {
        if let unit = deliveryUnitSeconds, unit.isFinite, unit > 0 {
            self.deliveryUnitSeconds = unit
        } else {
            self.deliveryUnitSeconds = nil
        }
        self.edgeCushionSeconds = LiveEdgePolicy.edgeCushion(edgeCushionSeconds)
    }

    /// Where a join starts behind the newest media: 4 s for a continuous source, 4 s on 2 s segments,
    /// 10 s on 6 s segments, 16 s on 10 s segments.
    var joinLeadSeconds: Double {
        let own = deliveryUnitSeconds.map {
            Swift.min(Swift.max(SoftwareLiveJoinPolicy.leadSeconds, 1.5 * $0 + 1), Self.maximumLeadSeconds)
        } ?? SoftwareLiveJoinPolicy.leadSeconds
        return Swift.max(own, edgeCushionSeconds ?? 0)
    }

    /// How far behind the frontier a seek is held at least (Sodalite#104 round 3).
    var landingHoldbackSeconds: Double {
        deliveryUnitSeconds == nil && edgeCushionSeconds == nil
            ? AudioLookaheadPolicy.rebufferResumeLeadSeconds : joinLeadSeconds
    }

    /// Media that has to stand ahead of the clock before a rebuffer resumes, nil when the audio lead
    /// alone decides (a continuous source).
    var resumeCushionSeconds: Double? {
        let own = deliveryUnitSeconds.map { Swift.min($0 + Self.resumeSlackSeconds, joinLeadSeconds) }
        return [own, edgeCushionSeconds].compactMap { $0 }.max()
    }

    /// AE#1267: `resumeCushionSeconds`, capped to what a ring `ringSeconds` deep can stand ahead of a held
    /// clock. A ring evicts the held cursor once more than its depth lies ahead of it, so a target past
    /// that is never met: a stall closes an arrival gap as long as itself, and a 6 s cushion's 21 s ring
    /// was asked for 43.2 s. The slack keeps the resume ahead of the eviction. A nil depth (no keyframe
    /// retained yet, or a lease without a window) leaves the target alone. The depth is the configured
    /// window: a ring that evicts earlier by its byte budget is caught by the eviction recovery instead.
    func resumeCushionSeconds(retainingSeconds ringSeconds: Double?) -> Double? {
        guard let cushion = resumeCushionSeconds else { return nil }
        guard let ringSeconds, ringSeconds.isFinite else { return cushion }
        return Swift.max(0, Swift.min(cushion, ringSeconds - Self.resumeSlackSeconds))
    }

    /// AE#1267: how far behind the newest media a cursor a cushion ring evicted lands. The oldest retained
    /// keyframe is the ring's eviction pivot, so landing there is evicted again within a GOP and leaves the
    /// picture a whole ring behind live. The join lead, kept a continuous join lead short of the ring's
    /// depth so a long-GOP keyframe at or before it still lies inside.
    func evictionRecoveryLeadSeconds(retainingSeconds ringSeconds: Double) -> Double {
        Swift.max(0, Swift.min(joinLeadSeconds, ringSeconds - SoftwareLiveJoinPolicy.leadSeconds))
    }

    /// The distance behind the frontier the live-edge verdict counts as the edge, nil for a
    /// continuous source. One unit more than the lead: the lead is measured from the newest media at
    /// the moment of placement, and the next segment can land right after it, so a session holding
    /// the lead sits anywhere up to `lead + unit` behind (measured: 25.5 s after a landing at 17 s on
    /// 10 s segments).
    var edgeHoldbackSeconds: Double? {
        if let unit = deliveryUnitSeconds { return joinLeadSeconds + unit }
        return edgeCushionSeconds == nil ? nil : joinLeadSeconds
    }

    /// How far behind the newest media a resumed edge rebuffer has to stand before the feeder moves
    /// it up (AE#882): past the band the live-edge verdict counts as the edge, by the join's minimum
    /// skip. A rebuffer resumes at most a cushion plus one unit behind, and the cushion never exceeds
    /// the join lead, so an ordinary resume on a segmented source is never followed by a seek.
    var resumeCatchUpSpanSeconds: Double {
        (edgeHoldbackSeconds ?? joinLeadSeconds) + SoftwareLiveJoinPolicy.minimumSkipSeconds
    }

    /// The unit a live ingest delivers in: the longest segment it served or the longest gap it has
    /// closed between arrivals, whichever is larger. nil until either is known.
    static func deliveryUnit(segmentDuration: Double?, closedCadence: Double?) -> Double? {
        let known = [segmentDuration, closedCadence].compactMap { $0 }.filter { $0.isFinite && $0 > 0 }
        return known.max()
    }
}

/// AE#1261: whether an edge rebuffer's resume starts the clock at once, or holds it for the catch-up
/// the backlog is already sure to need.
///
/// A source that hands its whole backlog over at once used to get two clock moves within a moment:
/// the resume started the clock where the hold stopped it, and the catch-up then flushed the audio
/// and jumped it up behind the newest media. On an AirPlay route (Belkin Soundform 2) the pause had
/// just torn the receiver's stream down, the second move landed while it was still coming back, and
/// the speaker stayed silent with 3 to 4 s of audio queued and the clock running. HDMI played on.
/// When the backlog at the resume already passes the catch-up span, the catch-up is certain (the
/// clock stands still, so the span only grows), and the resume leaves the start to it: one move.
enum SoftwareLiveResumeStart {
    /// How long a held resume waits for its catch-up before it starts the clock where it stands. The
    /// placement settles within `maximumSettleSeconds`; the rest covers the engine's seek hop. A seek
    /// that never comes (a viewer seek retired it, the target did not map) must not freeze the picture.
    static let maximumHoldSeconds: TimeInterval = SoftwareLiveJoinPolicy.maximumSettleSeconds + 1.5

    /// Hold the clock for the catch-up instead of starting it now. Not for a source that ended, which
    /// resumes to drain what is queued and has nothing to catch up to.
    static func holdsForCatchUp(bufferedAheadSeconds: Double, catchUpSpanSeconds: Double,
                                sourceEnded: Bool) -> Bool {
        guard !sourceEnded, bufferedAheadSeconds.isFinite, catchUpSpanSeconds.isFinite else { return false }
        return bufferedAheadSeconds >= catchUpSpanSeconds
    }

    /// A held resume that waited this long starts the clock itself.
    static func holdExpired(heldSince: TimeInterval, now: TimeInterval) -> Bool {
        now - heldSince >= maximumHoldSeconds
    }
}

/// AE#1261: a master clock that runs at a rate above zero and does not move.
///
/// `RendererClockResume` (AE#549) only catches a clock whose rate fell to zero. Field log (NowSeen 2.7,
/// Apple TV 4K, tvOS 27.3, Belkin Soundform 2 over AirPlay): the second resume of a live rebuffer set
/// rate 1 at 10779.719 s, CoreMedia re-anchored the timebase at 15.721 s, and the synchronizer then read
/// rate 1.00 and 10779.72 s for six seconds with 4 s of audio queued. No frame was displayed and nothing
/// noticed. A pause and play by hand brought the session back, so this does the same: stop the clock,
/// wait `parkSeconds`, start it again where it stands.
///
/// The wait before acting is longer than an AirPlay route's 2 s output latency, so an ordinary start on
/// that route is never mistaken for a stall. The attempts per stall are capped: a clock that will not
/// move after that has a cause a restart does not reach, and the log says so instead of looping.
struct RendererClockStallWatch {

    enum Action: Equatable {
        case none
        /// Stop the clock where it stands.
        case park
        /// Start the clock it stopped, where it stands.
        case restart(attempt: Int)
        /// The last attempt did not move the clock either. Reported once per stall.
        case gaveUp
    }

    static let stallSeconds: TimeInterval = 3
    static let parkSeconds: TimeInterval = 0.5
    static let minimumLeadSeconds = 0.5
    static let maximumAttempts = 3
    /// A clock reading that moved less than this since the last one has not moved.
    static let movementEpsilon = 0.01

    private var lastClock = Double.nan
    private var stillSince: TimeInterval?
    private var parkedAt: TimeInterval?
    private var attempts = 0
    private var reportedGivingUp = false

    /// - Parameters:
    ///   - eligible: the clock is armed and nobody else owns its rate (no host pause, no rebuffer hold).
    ///   - rate: the synchronizer's own rate.
    mutating func observe(clockSeconds clock: Double, rate: Float, leadSeconds lead: Double,
                          eligible: Bool, now: TimeInterval) -> Action {
        guard eligible else {
            self = RendererClockStallWatch()
            return .none
        }
        if let parkedAt {
            guard now - parkedAt >= Self.parkSeconds else { return .none }
            self.parkedAt = nil
            attempts += 1
            lastClock = clock
            stillSince = now
            // A clock that runs again was started by someone else meanwhile (a host play after a
            // pause). A second start on top of theirs is the doubled start that left an AirPlay
            // synchronizer 43 s stale. The rate is read a park later than the stop, so it has landed.
            return rate == 0 ? .restart(attempt: attempts) : .none
        }
        guard rate > 0, clock.isFinite else {
            lastClock = .nan
            stillSince = nil
            return .none
        }
        guard lastClock.isFinite else {
            lastClock = clock
            stillSince = now
            return .none
        }
        if abs(clock - lastClock) > Self.movementEpsilon {
            // Only a clock that really moved ends the stall and its count; a rate that read 0 for a
            // moment after a restart does not.
            lastClock = clock
            stillSince = now
            attempts = 0
            reportedGivingUp = false
            return .none
        }
        guard let stillSince, now - stillSince >= Self.stallSeconds,
              lead.isFinite, lead >= Self.minimumLeadSeconds else { return .none }
        guard attempts < Self.maximumAttempts else {
            if reportedGivingUp { return .none }
            reportedGivingUp = true
            return .gaveUp
        }
        parkedAt = now
        return .park
    }
}
