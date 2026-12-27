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
/// calm from its first packets and starts after `minimumSettleSeconds`), after
/// `maximumSettleSeconds` on a link that is still catching up, where the start takes what has
/// arrived, or as soon as the source itself says its burst is in (`burstLanded`). A ring holding less than `leadSeconds + minimumSkipSeconds` is played from its start:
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
    /// A source whose newest media grew by less than this multiple of the wall clock over the window
    /// that found its connect burst landed is not flowing: it delivers in bursts, or in chunks it
    /// happened to sit between. A realtime source grows about 1x.
    static let flowingGrowthRatio: Double = 0.5

    enum Decision: Equatable {
        /// Play from the ring's first packet.
        case fromStart
        /// Start on the keyframe at or before this source PTS.
        case place(targetPts: Double)
    }

    private var firstObservedAt: TimeInterval?
    private var windowStartPts: Double?
    private var windowStartAt: TimeInterval?
    private var settled = false
    private var flowingAtSettle = true
    /// Set when a join with `burstLeadSeconds` found the source not flowing once its connect burst
    /// landed and started that far back.
    private(set) var detectedBursts = false

    /// Notes the ring's first and newest PTS at `now` (seconds on any monotonic clock); nil while the
    /// burst is still landing, then the decision, once. `leadSeconds` is the source's join lead,
    /// `SoftwareLiveHoldback.joinLeadSeconds` (AE#813). `minimumSpanSeconds` is a host's
    /// `liveEdgeCushionSeconds`: a settled ring shallower than that keeps waiting, at 1x on a realtime
    /// source, for at most `maximumSettleSeconds` plus the cushion, and then starts on what it holds.
    ///
    /// `burstLeadSeconds` is for a source with no unit known yet. The window that finds the connect
    /// burst landed also says whether the source is still flowing: one that grew at about real time
    /// over it is continuous and starts `leadSeconds` back, as before. One that did not starts
    /// `burstLeadSeconds` back, out of the connect burst it already sent, so a source that delivers in
    /// bursts does not find the playhead dry at its first one. The decision costs no time: it is taken
    /// at the moment the join started anyway. A continuous source that happened to sit between two
    /// chunks only starts further back, and its origin is remembered as continuous for the next join.
    ///
    /// `burstLanded` is the source's own word that its connect burst is in: a live HLS ingest that
    /// has handed over its whole join batch and whose demuxer waits on an empty reader
    /// (`LiveIngestSourceInfo.joinIsSpent`). Nothing more arrives until the next segment, so the
    /// ring already holds everything the calm windows would wait for, and the join is placed now.
    /// Read it before `newestPts`. It stays true for the session, so it is for the join alone: the
    /// policy that watches a resume after a pause has to wait for that backlog by its growth.
    mutating func observe(firstPts: Double, newestPts: Double, at now: TimeInterval,
                          leadSeconds: Double = Self.leadSeconds,
                          minimumSpanSeconds: Double? = nil,
                          burstLeadSeconds: Double? = nil,
                          burstLanded: Bool = false) -> Decision? {
        if firstObservedAt == nil {
            firstObservedAt = now
            windowStartPts = newestPts
            windowStartAt = now
            if !burstLanded { return nil }
        }
        guard let firstObservedAt, let windowStartPts, let windowStartAt else { return nil }
        let elapsed = now - firstObservedAt
        if !settled {
            var calm = burstLanded || elapsed >= Self.maximumSettleSeconds
            if !calm, elapsed >= Self.minimumSettleSeconds, now - windowStartAt >= Self.calmWindowSeconds {
                let grew = newestPts - windowStartPts
                let wall = now - windowStartAt
                if grew <= wall * Self.calmGrowthRatio {
                    calm = true
                    flowingAtSettle = grew >= wall * Self.flowingGrowthRatio
                } else {
                    self.windowStartPts = newestPts
                    self.windowStartAt = now
                }
            }
            guard calm else { return nil }
            settled = true
        }
        let span = newestPts - firstPts
        if let minimum = minimumSpanSeconds, !(span >= minimum),
           elapsed < Self.maximumSettleSeconds + minimum {
            return nil
        }
        var lead = leadSeconds
        if let burstLeadSeconds, !flowingAtSettle {
            lead = Swift.max(leadSeconds, burstLeadSeconds)
            detectedBursts = true
        }
        guard span.isFinite, span >= lead + Self.minimumSkipSeconds else { return .fromStart }
        return .place(targetPts: newestPts - lead)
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

    /// How far behind the keyframe the first audio may lie. Interleaving puts audio up to about a second
    /// behind the picture it belongs to, and that audio starts the clock as before.
    static let maximumLateAudioSeconds: Double = 1

    /// Audio that is read after the keyframe and still belongs in front of it: a demuxer hands over a
    /// packet only when the next one of its stream begins, so after a hole in the audio the last packet
    /// from before the hole arrives behind the keyframe. One such packet would arm the clock seconds
    /// before the picture. A distance over `maximumAlignmentSkipSeconds` is taken for another time axis,
    /// where waiting for the audio to catch up would never end.
    static func dropsAudioBehindFirstKeyframe(audioPts: Double, keyframePts: Double) -> Bool {
        let behind = keyframePts - audioPts
        return behind > maximumLateAudioSeconds && behind <= maximumAlignmentSkipSeconds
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
    /// The unit a join assumes for a source it found not flowing once the connect burst landed, until
    /// the first gap is measured. Panels that burst tend to pass on HLS segments, and 10 s is the long
    /// end of those: the 16 s lead it asks covers a burst that long.
    static let assumedBurstUnitSeconds: Double = 10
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

    /// How deep a ring that only holds the cushion (no `dvrWindowSeconds`) has to be: the cushion, or
    /// the distance a session holding the join lead can fall behind before the next unit lands, plus
    /// `LiveWindowSizing.edgeCushionWindowMarginSeconds`. A continuous source keeps the cushion plus
    /// the margin it always had. On 10 s bursts that ring was 17.5 s deep for a 2.5 s cushion, and a
    /// session 26 s behind would be evicted from under its own playhead.
    func cushionRingWindowSeconds(cushion: Double) -> Double {
        let held = deliveryUnitSeconds.map { joinLeadSeconds + $0 } ?? 0
        return Swift.max(cushion, held) + LiveWindowSizing.edgeCushionWindowMarginSeconds
    }

    /// The depth a cushion-only ring starts at: deep enough for a join that finds the source bursting
    /// to start `assumedBurstUnitSeconds`' lead back. The ring fills while the connect burst lands,
    /// before the join knows, and a shallower one has already dropped the keyframe that start needs.
    static func initialCushionRingWindowSeconds(cushion: Double) -> Double {
        SoftwareLiveHoldback(deliveryUnitSeconds: assumedBurstUnitSeconds, edgeCushionSeconds: cushion)
            .cushionRingWindowSeconds(cushion: cushion)
    }

    /// The unit a live ingest delivers in: the longest segment it served or the longest gap it has
    /// closed between arrivals, whichever is larger. nil until either is known.
    static func deliveryUnit(segmentDuration: Double?, closedCadence: Double?) -> Double? {
        let known = [segmentDuration, closedCadence].compactMap { $0 }.filter { $0.isFinite && $0 > 0 }
        return known.max()
    }
}
