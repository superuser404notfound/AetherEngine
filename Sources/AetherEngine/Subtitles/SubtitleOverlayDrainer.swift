import Foundation

/// #112 rework: playhead-paced decode planning for the subtitle overlay. The drainer
/// replaces the embedded side reader's positioning/pacing half: it reads packets from
/// the SubtitlePacketStore near the playhead and decodes them into the existing
/// applySubtitleEvent path, so the PGS stale-arrival gate, trim state machine, and
/// retention semantics stay playhead-relative and untouched.
struct SubtitleDrainCursor: Sendable {
    /// Source PTS (seconds) of the last packet handed to the decoder.
    var lastDecodedPts: Double
    /// #362: harvest sequence of that packet, 0 when the cursor sits on a window boundary rather
    /// than on a packet. What the next tick compares its first entry against, to see whether the
    /// two were read by the same run or whether a hole opened right at the cursor.
    var lastDecodedSequence: UInt64 = 0
    /// Playhead at the previous tick; a jump beyond the threshold means the user
    /// seeked (or the producer re-anchored) and the decoder must be rebuilt.
    var lastPlayhead: Double
    /// #250: where the current contiguous decoded run started, i.e. the window start of the last
    /// `.resetAndDecode`. Steady ticks decode forward from the cursor, so the tick's own window
    /// start says nothing about how far back determination reaches. nil until the first reset.
    var coverageStart: Double? = nil
    /// #276: the retained run, i.e. the same span folded ACROSS seeks for as long as the runs keep
    /// touching. Lives on the cursor because the cursor's lifetime is exactly the claim's: both are
    /// cleared by `stopSubtitleDrainer` and by every track switch, and those are the same points
    /// that empty the channel's cue array.
    var retained: SubtitleResolutionStatement.Retention? = nil
    /// #362: the near side of a hole in the stored window this tick stopped at.
    var harvestGap: SubtitleOverlayDrainer.HarvestGapHold? = nil
}

enum SubtitleDrainPlan: Equatable, Sendable {
    /// Continue decoding forward from the cursor (exclusive) through the lead edge.
    case decode(from: Double, through: Double)
    /// Discontinuity: rebuild the decoder, then decode the window around the playhead.
    case resetAndDecode(from: Double, through: Double)
    /// Caught up; nothing worth scanning this tick.
    case idle
}

enum SubtitleOverlayDrainer {
    /// Sub-second forward windows are not worth a store scan; the next tick accumulates.
    /// The cursor only ever advances to an actually-decoded packet's PTS, so deferring
    /// the scan never skips late-arriving packets.
    static let minimumScanWindowSeconds: Double = 1.0

    /// #271: `elapsedSinceLastPlan` is the wall time between this plan and the previous one. Steady
    /// playback advances the playhead by roughly that much, so a tick that itself took longer than
    /// `jumpThreshold` would otherwise read its own duration as a seek and reset onto a fresh,
    /// disjoint window: a positive feedback loop where one slow tick guarantees the next one is
    /// slower. Only FORWARD drift is forgiven; playback never moves the playhead backwards, so a
    /// backward delta is a seek at any tick duration. Rate is not modelled: above 1x a pathologically
    /// slow tick can still trip the threshold, which costs a redundant window decode, not correctness.
    static func drainPlan(cursor: SubtitleDrainCursor?, playhead: Double,
                          lead: Double, backscan: Double,
                          jumpThreshold: Double,
                          elapsedSinceLastPlan: Double = 0) -> SubtitleDrainPlan {
        let through = playhead + lead
        guard let cursor else {
            return .resetAndDecode(from: playhead - backscan, through: through)
        }
        let delta = playhead - cursor.lastPlayhead
        let allowance = delta > 0 ? jumpThreshold + max(0, elapsedSinceLastPlan) : jumpThreshold
        if abs(delta) > allowance {
            return .resetAndDecode(from: playhead - backscan, through: through)
        }
        guard through - cursor.lastDecodedPts >= minimumScanWindowSeconds else {
            return .idle
        }
        return .decode(from: cursor.lastDecodedPts.nextUp, through: through)
    }

    /// #271: how far into a PTS-ordered store window one tick may decode. The window is bounded in
    /// seconds of content (backscan + lead) and never in packets, so its size is set by the file's
    /// subtitle density; a typeset ASS track puts thousands of packets in one window and the decode
    /// loop has no suspension point. `cap` bounds the batch, and the boundary is then extended
    /// forward to the end of the run sharing the last packet's PTS.
    ///
    /// That extension is required, not a nicety: the drain cursor is a bare PTS advanced by
    /// `lastDecodedPts.nextUp`, so a cut INSIDE a same-PTS run would skip its remainder rather than
    /// resume it on the next tick. Bitmap tracks put one composition on a PTS and never notice;
    /// dense ASS deliberately keeps hundreds of distinct payloads on one timestamp and would lose
    /// every one of them past the cut. A single run longer than the cap is therefore decoded whole.
    static func batchEnd(count: Int, cap: Int, ptsAt: (Int) -> Double) -> Int {
        guard cap > 0 else { return count }
        guard count > cap else { return count }
        let boundary = ptsAt(cap - 1)
        var end = cap
        while end < count, ptsAt(end) == boundary { end += 1 }
        return end
    }

    /// AE#1174: whether a tick the cap cut short runs again right away instead of on the loop's
    /// next 0.5 s beat. On its own the cap is a throughput ceiling of about 512 packets a second,
    /// and a typeset ASS passage at 60 events a frame needs about 1,440, so the cursor fell behind
    /// the playhead and every later line of the passage was published past its end (reported on
    /// the tvOS simulator: a 6 s passage drew for 2.5 s).
    ///
    /// Only while the cursor is short of `playhead + horizon`: past that the window's remainder is
    /// not due yet and fills over the following beats, as #271 intends. Not when a harvest hole
    /// stopped the tick (the store has nothing to give until the reader fills it) and not when the
    /// window was decoded whole. Each chained tick still decodes off the MainActor and applies one
    /// capped batch, so the actor is handed back between batches.
    static func needsCatchUp(decodeEnd: Int, batchEnd: Int, count: Int, gapHeld: Bool,
                             lastDecodedPts: Double, playhead: Double, horizon: Double) -> Bool {
        guard !gapHeld, decodeEnd > 0, decodeEnd == batchEnd, batchEnd < count else { return false }
        return lastDecodedPts < playhead + horizon
    }

    /// #362: where a tick has to stop because the stored window has a hole the harvest is still
    /// filling, rather than a stretch the author left empty. Returns how many entries may decode,
    /// the position the hold is anchored on and the harvest sequence there, or nil when the window
    /// reads as one run.
    ///
    /// After a seek the pump restarts behind the landing and fills forward while the store still
    /// holds an island the previous run harvested further ahead, so the window reads as "packets,
    /// hole, packets". Decoding straight across it advances the cursor to the far side, and the
    /// cursor only ever moves forward: the hole's packets land a second later and are never read,
    /// leaving a stretch of the film with no subtitles at all until some later seek resets the
    /// window behind it (report: eleven authored sets between 2966.6 s and 2988.5 s delivered as
    /// two).
    ///
    /// The size of the gap cannot tell the two apart, and a threshold on it is actively harmful: a
    /// PGS set is separated from its own clear by its display duration, so a 3 s rule stopped the
    /// tick at every authored line and delivery fell to a sixth of the sets in a fixture run.
    /// **Harvest ORDER tells them apart.** A run reads a stream forwards, so its entries carry
    /// ascending PTS and ascending sequence; where a PTS-ascending pair's sequence descends, the
    /// far side was written by an EARLIER run, which means the run that wrote the near side has not
    /// reached the far side yet and the span between them is unread. An authored silence looks
    /// contiguous in sequence and never stops anything, however long it is.
    ///
    /// Stopping at the near side costs nothing visible: the drain runs a 60 s lead ahead of the
    /// playhead, a hole is only honoured while its FAR side lies past `notBefore` (the playhead plus
    /// a short release lead), so everything at or behind the playhead decodes whole and the landing
    /// region with it. #941 moved this from the near side: a refill at about 1x keeps the playhead
    /// just behind the filling run, past the last packet before the hole while the hole itself is
    /// still ahead. What it does change is the cursor's claim: a tick that stopped at a hole no longer
    /// reports determination past it, which is the honest reading and the one #250 asks for.
    ///
    /// `resumeFrom` is the packet the cursor sits on, i.e. the last one a steady tick decoded, and
    /// it is not optional detail: a hole that opens right at the cursor leaves a window holding
    /// nothing but the island, so there is no pair inside it to compare and the tick would decode
    /// the island and carry the cursor past the hole. That is the reported shape exactly (a set at
    /// 280 s closed at 295 s, the four packets between them never read). Pass nil on a reset, whose
    /// window starts at a backscan boundary rather than at something that was read.
    ///
    /// #941: `isRead` is the #416 ledger, and it covers the half order cannot. A run re-anchored
    /// FORWARD hangs its island behind the stretch it skipped with ascending sequences, so after a
    /// seek past the front and straight back the window reads "old run, hole, newer island" and no
    /// pair descends. Any pair whose span no reader has read is a hole whatever its order says.
    ///
    /// #1021: and the converse. Where the ledger speaks, it decides alone: a pair whose span some
    /// run read is not a hole whatever its order says. A track selected at load starts the forward
    /// prefetch with the session, the main reader then re-harvests each of its packets a few
    /// seconds ahead of the playhead with a fresh sequence, and every pair at that front descends.
    /// Read by order, the drain stopped at each one and never got more than about 4 s ahead.
    /// Order stays the rule only where the ledger is silent (`isRead` nil): a path whose readers do
    /// not report coverage behaves exactly as before.
    static func harvestGapCut(count: Int, ptsAt: (Int) -> Double,
                              sequenceAt: (Int) -> UInt64,
                              resumeFrom: (pts: Double, sequence: UInt64)?,
                              notBefore: Double,
                              isRead: ((Double, Double) -> Bool)? = nil)
        -> (index: Int, at: Double, sequence: UInt64)? {
        guard count > 0 else { return nil }
        var previous = resumeFrom
        for index in 0..<count {
            if let previous, previous.sequence > 0, ptsAt(index) > notBefore {
                let isHole = isRead.map { !$0(previous.pts, ptsAt(index)) }
                    ?? (sequenceAt(index) < previous.sequence)
                if isHole { return (index, previous.pts, previous.sequence) }
            }
            previous = (ptsAt(index), sequenceAt(index))
        }
        return nil
    }

    /// #362: the near side of a hole a tick stopped at, and the harvest sequence there.
    struct HarvestGapHold: Equatable, Sendable {
        var at: Double
        var sequence: UInt64
    }

    /// #362: how far one tick may decode through its window, given the hold the previous tick left.
    /// A hold stays while the window past it still begins with the island, until the island is
    /// due (`releaseAt`, the playhead plus the release lead) or the filling run has read up to it;
    /// otherwise the window is checked for a hole afresh.
    ///
    /// #941: there is no tick budget. Ticks run on wall time and kept counting while the playhead
    /// stood still in a seek or a rebuffer, so the hold gave up and decoded the island over the sets
    /// the refill was about to harvest (reported: 50..68 s lost, the set at 71 s published at
    /// 44.86 s). The release lead already ends a hold exactly when its far side is due, and nothing
    /// before that is on screen, so a hole the harvest never closes costs no visible delay either.
    ///
    /// AE#1104: `resetFrom` is the window start when this tick is a reset, nil on a steady tick.
    /// A reset checks the ground in front of its first entry too, from that start clamped at 0
    /// like every reader's read start. A backward seek past the
    /// session's earliest reading leaves the store holding only what an earlier run read further
    /// on, so the first stored entry is that island and the stretch from the window start to it is
    /// unread. Decoding the island put the cursor on its far side, and the cues the readers then
    /// found from the landing on were stored behind the cursor and never decoded (reported: opened
    /// at 46.2 s, sought to 0, the cues from 7.25 to 25.25 s never arrived). Only where the ledger
    /// speaks: harvest order has no pair to compare at a window boundary.
    static func harvestGapStep(count: Int, ptsAt: (Int) -> Double,
                               sequenceAt: (Int) -> UInt64,
                               held: HarvestGapHold?,
                               resumeFrom: (pts: Double, sequence: UInt64)?,
                               resetFrom: Double?, releaseAt: Double,
                               isRead: ((Double, Double) -> Bool)?) -> (decodeEnd: Int, hold: HarvestGapHold?) {
        let isReset = resetFrom != nil
        if let held, !isReset, count > 0, ptsAt(0) > releaseAt,
           !harvestGapHoldResumes(firstSequence: sequenceAt(0), heldSequence: held.sequence,
                                  firstPts: ptsAt(0), heldAt: held.at, isRead: isRead) {
            return (0, held)
        }
        if let resetFrom, let isRead, count > 0, ptsAt(0) > releaseAt {
            let from = max(0, resetFrom)
            if !isRead(from, ptsAt(0)) { return (0, HarvestGapHold(at: from, sequence: 0)) }
        }
        if let cut = harvestGapCut(count: count, ptsAt: ptsAt, sequenceAt: sequenceAt,
                                   resumeFrom: isReset ? nil : resumeFrom,
                                   notBefore: releaseAt, isRead: isRead) {
            return (cut.index, HarvestGapHold(at: cut.at, sequence: cut.sequence))
        }
        return (count, nil)
    }

    /// #362: whether a tick holding at a hole may resume. The window it now sees starts past the
    /// hold position, so the near side is no longer in it and the pair that revealed the hole
    /// cannot be re-formed; what answers instead is the first entry's provenance. A sequence newer
    /// than the one held at means the filling run has reached this position and everything from
    /// the hold to here is read; an older one is still the island on the far side of the hole.
    ///
    /// #941: a newer sequence is not sufficient. A later reader re-harvesting the island stamps it
    /// newer too, so the ledger has to agree that the ground from the hold up to that entry was
    /// read. #1021: nor is it necessary. Where the ledger speaks it decides alone, the same rule as
    /// `harvestGapCut`, so a run that read across the hold before the hold was taken releases it.
    static func harvestGapHoldResumes(firstSequence: UInt64?, heldSequence: UInt64,
                                      firstPts: Double? = nil, heldAt: Double = 0,
                                      isRead: ((Double, Double) -> Bool)? = nil) -> Bool {
        if let isRead, let firstPts { return isRead(heldAt, firstPts) }
        guard let firstSequence else { return false }
        return firstSequence > heldSequence
    }

    /// Whether a reconstruction pass should be finalized after its drain window has decoded.
    /// A renderable composition at/after the playhead ends the pass inside
    /// `admitDuringReconstruction`. If the pass is still active with a seeded candidate, only
    /// non-rendering packets such as a PGS clear were decoded ahead, or no successor was present.
    static func shouldFinalizeReconstruction(reconstructing: Bool,
                                             hasCandidate: Bool) -> Bool {
        reconstructing && hasCandidate
    }
}
