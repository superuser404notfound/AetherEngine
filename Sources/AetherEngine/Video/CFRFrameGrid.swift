import Foundation
import AetherLibavutil

/// AE#886: the exact frame grid of a constant-frame-rate video track whose container time base is
/// too coarse to carry it. Matroska stores 1 ms ticks, so a 23.976 fps track arrives as 41 and 42 ms
/// steps, and the fMP4 the native path builds kept that quantization (the muxer adopted the source
/// time base as 1/16000). At a 59.94 Hz output every second 23.976 frame sits exactly on a refresh
/// boundary, so up to half a millisecond of rounding moves frames to the neighbouring vsync and the
/// 3:2 cadence breaks into 3, 2, 2, 3 bursts.
///
/// The grid gives the muxer a time base that holds one frame in a whole number of ticks
/// (1/24000 with 1001 ticks a frame for 23.976) and puts every timestamp that lies within one
/// source tick of a grid slot onto that slot. Anything farther away keeps its own time, so a
/// variable-rate or edited stretch is passed through rather than bent onto a grid it does not have.
///
/// That is the anchored grid. The producers use a tracking copy (`trackingCopy()`), which replaces
/// the one-tick test with a band per segment, so a track that drifts against the grid stays on it.
struct CFRFrameGrid {
    let sourceTimeBase: AVRational
    /// Source-axis PTS of slot 0, the stream's start time.
    let originPts: Int64
    /// The muxer's video time base: 1 / (frame rate numerator scaled to at least 10000).
    let outputTimeBase: AVRational
    /// One frame in `outputTimeBase` ticks.
    let frameTicks: Int64

    /// Where a track's frames really sit against the grid, set afresh for every segment.
    ///
    /// The grid is anchored at the stream's start, and a real track's frame is not always exactly
    /// 1001/24000 s: a Blu-ray remux measured 41.70839 ms a frame against 41.70833, which is 1.3 ms
    /// of drift 12 minutes in and 6 ms after an hour. Anchored, such a track ends up more than one
    /// source tick from every slot, most of its frames pass through unsnapped between neighbours
    /// that did snap, and the fragments the muxer cuts from that mix join a frame apart: the first
    /// frame of a fragment is pulled a frame early, on top of its neighbour, with a hole behind it.
    ///
    /// So a tracked grid does not ask "within one tick of the anchored slot". It asks whether the
    /// frame sits in the same narrow band against the grid as the frames before it in this segment:
    /// the segment's first frame opens the band, and a frame joins it while the band stays within two
    /// source ticks (rounding spans one, the drift inside one segment is hundredths of a millisecond).
    /// A frame outside it is irregular and keeps its own time. Frames keep their own slot numbers.
    ///
    /// Two guards keep a band from doing harm. If the frame after the opener does not fit, the opener
    /// stood alone (an irregular keyframe) and the band opens once more on that frame, instead of
    /// taking the whole segment off the grid. And a frame only snaps where it stays in presentation
    /// order with every recent frame of the segment, snapped or not, and moves less than the smallest
    /// spacing the segment has shown so far (so it cannot pass a frame still to come either): a band
    /// can move a frame by more than a third of a frame, which in a variable-rate stretch could
    /// otherwise land it on or past its neighbour.
    ///
    /// The band starts empty at every segment (`beginSegment`), and the segment's first frame opens it
    /// on that segment's own packets. Apart from `offRate`, the one thing a segment takes from the one before is which side of
    /// a slot boundary the track sits on (`carried`, AE#1273): a track drifting through half a slot
    /// would otherwise flip between two slots from segment to segment, since the first frame's rounding
    /// alone decides, and each flip puts one fragment's first frame on top of its neighbour. So a band
    /// that follows on from the last one stays on its side up to five eighths of a slot
    /// (`carryLimit`), then moves on one slot, once. A producer restarted inside that stretch has no
    /// side to follow and takes the later slot, so the join to its predecessor is at worst one frame
    /// long, never two frames on one time. Behind an `offRate` segment a restarted
    /// producer opens a band where the continuous one has none. Everywhere else a restarted segment is
    /// written exactly as its continuous twin. Bounds are residuals in the units of `snap`'s exact fraction.
    ///
    /// A band only means something while the frames come at the grid's rate (AE#1376). In a 29.97 section
    /// of a 23.976 track every fifth frame has the same residual, so a band opened there fits those and
    /// moves them by up to 3/8 of a slot, away from the four in between. So once `missLimit` of the last
    /// eight frames fall outside the band, the segment is `offRate`: the rest of it, and the segment that
    /// follows on, get the anchored one-tick test. The band is still followed there without placing
    /// anything, and a segment that never misses that often gives the next one its band back.
    ///
    /// A reference type on purpose: every copy of one tracking grid shares it, the producer's and the
    /// pulldown retimer's. Pump thread only.
    final class Phase: @unchecked Sendable {
        var low: Int64 = 0
        var high: Int64 = 0
        var isSet = false
        var members = 0
        var reopened = false
        var segment = Int.min
        /// The previous segment's band middle when this segment follows straight on from it.
        var carried: Int64?
        /// The previous segment's last frames, for the order check only, while this segment follows on.
        var carriedRecent: [(source: Int64, placed: Int64)] = []
        /// A band of this segment reached to within two source ticks of half a slot, where a restarted
        /// producer may take the other one (AE#1273). `previous` keeps the flag of the segment before.
        var contested = false
        var previous: (segment: Int, contested: Bool)?
        /// The segment's recent presentation times, source and placed, in `snap`'s units.
        var recent: [(source: Int64, placed: Int64)] = []

        /// Whether this segment's frames are placed by the band. False from the start of a segment that
        /// follows on from an `offRate` one, and from the point where this one turned out to be.
        var usesBand = true
        /// This segment's frames missed the band too often to be running at the grid's rate.
        var offRate = false
        /// A frame joined the band after its opener while the segment was only followed.
        var followedFit = false
        /// The last eight frames against the band, newest in the lowest bit, set for a miss.
        private var misses: UInt8 = 0

        static let recentCapacity = 32
        /// Three of eight. A lone irregular frame is one miss, and the closest standard-rate pattern
        /// (2:3, every other frame on the band) already gives four.
        static let missLimit = 3

        func noteFit(_ fits: Bool) {
            misses = misses << 1 | (fits ? 0 : 1)
            if misses.nonzeroBitCount >= Self.missLimit {
                offRate = true
                usesBand = false
            }
        }

        func resetFits(usesBand: Bool) {
            misses = 0
            offRate = false
            followedFit = false
            self.usesBand = usesBand
        }

        func open(at residual: Int64) {
            low = residual
            high = residual
            isSet = true
            members = 0
        }

        /// `placed` keeps this frame on the same side of every recent frame as `source`, at least
        /// `gap` away from each.
        func keepsOrder(source: Int64, placed: Int64, gap: Int64) -> Bool {
            (recent + carriedRecent).allSatisfy {
                ($0.source < source) == ($0.placed < placed) && abs($0.placed - placed) >= gap
            }
        }

        /// The smallest gap between two of the segment's recent presentation times, nil with fewer than two.
        func smallestSpacing() -> Int64? {
            guard recent.count >= 2 else { return nil }
            let sorted = recent.map(\.source).sorted()
            return zip(sorted.dropFirst(), sorted).map { $0 - $1 }.min()
        }

        func record(source: Int64, placed: Int64) {
            recent.append((source, placed))
            if recent.count > Self.recentCapacity { recent.removeFirst() }
        }
    }

    /// One source tick, and one slot, in the units of `snap`'s exact fraction.
    var scale: Int64 { Int64(sourceTimeBase.num) * Int64(outputTimeBase.den) }
    var slotSpan: Int64 { Int64(sourceTimeBase.den) * frameTicks }

    /// The furthest from the anchored grid a segment's first frame opens the band on its own and snaps:
    /// three eighths of a slot. Further out it could be an irregular frame as much as drift, so it
    /// opens the band on the later slot but keeps its own time (`opening`).
    var maximumPhase: Int64 { slotSpan / 8 * 3 }

    /// How far a band that follows on from the previous segment's may sit from its slot: five eighths.
    /// Past half a slot on purpose, so a track drifting through the boundary moves on one slot once
    /// instead of flipping at every segment (AE#1273).
    var carryLimit: Int64 { slotSpan / 8 * 5 }

    /// Nil: the anchored grid, exactly as before. Set by `trackingCopy()`.
    private(set) var phase: Phase?

    /// This grid, following the track's drift segment by segment. One per producer, since the band
    /// is mutable state on the pump thread.
    func trackingCopy() -> CFRFrameGrid {
        var copy = self
        copy.phase = Phase()
        return copy
    }

    /// The packets that follow go into segment `index`. A new index empties the band, so the
    /// segment's first frame opens it afresh. A no-op on an anchored grid.
    func beginSegment(_ index: Int) {
        guard let phase, phase.segment != index else { return }
        let followsOn = phase.isSet && phase.segment != Int.min && index == phase.segment + 1
        // A section at another rate leaves no side of a slot to follow.
        phase.carried = followsOn && !phase.offRate ? phase.low / 2 + phase.high / 2 : nil
        phase.previous = phase.segment == Int.min ? nil : (phase.segment, phase.contested)
        // A restarted producer does not know what came before and starts on the band, so a segment that
        // starts without one is not interchangeable with a restart's either.
        let usesBand = !(followsOn && phase.offRate)
        phase.contested = !usesBand
        phase.resetFits(usesBand: usesBand)
        phase.segment = index
        phase.isSet = false
        phase.reopened = false
        // Following on, the previous segment's last frames stay in the order check, so a band that moves
        // on one slot cannot put a frame on the last one the previous segment wrote. Only there: the
        // spacing rule reads this segment's own frames, so an edit at the cut does not hold it back.
        phase.carriedRecent = followsOn ? phase.recent : []
        phase.recent.removeAll(keepingCapacity: true)
    }

    /// Whether segment `index` had a band reaching to within two source ticks of half a slot (AE#1273), or
    /// started without one behind a section at another rate (AE#1376). There a producer restarted at the
    /// segment may place frames differently, so the segment is not interchangeable with
    /// what another producer wrote. False on an anchored grid and for a segment it no longer knows.
    func bandWasContested(segment index: Int) -> Bool {
        guard let phase else { return false }
        if phase.segment == index { return phase.contested }
        if let previous = phase.previous, previous.segment == index { return previous.contested }
        return false
    }

    /// The rates the grid is built for, as exact rationals.
    static let standardRates: [AVRational] = [
        AVRational(num: 24000, den: 1001), AVRational(num: 24, den: 1), AVRational(num: 25, den: 1),
        AVRational(num: 30000, den: 1001), AVRational(num: 30, den: 1),
        AVRational(num: 48000, den: 1001), AVRational(num: 48, den: 1), AVRational(num: 50, den: 1),
        AVRational(num: 60000, den: 1001), AVRational(num: 60, den: 1),
    ]

    /// A probe has to sit this close (relative) to a standard rate: a tenth of the 0.1% gap
    /// between 24 and 23.976, so the two are never confused.
    static let rateTolerance = 1e-4

    /// The coarsest tick that still carries a frame exactly enough to leave alone (0.1 ms). MPEG-TS
    /// (90 kHz) and MP4 (usually 1/framerate multiples) are finer and never get a grid.
    static let coarseTickSeconds = 1e-4

    /// Nil unless `frameRate` is a standard rate, the source tick is coarse, and one frame is not
    /// a whole number of source ticks (25 and 50 fps fit 1 ms exactly and need nothing).
    static func make(sourceTimeBase tb: AVRational, frameRate: AVRational, startPts: Int64) -> CFRFrameGrid? {
        guard tb.num > 0, tb.den > 0, frameRate.num > 0, frameRate.den > 0 else { return nil }
        guard Double(tb.num) / Double(tb.den) >= coarseTickSeconds else { return nil }
        let measured = Double(frameRate.num) / Double(frameRate.den)
        guard let rate = standardRates.first(where: {
            let exact = Double($0.num) / Double($0.den)
            return abs(measured - exact) / exact <= rateTolerance
        }) else { return nil }
        // One frame = rate.den / rate.num seconds = rate.den * tb.den / (rate.num * tb.num) source ticks.
        let frameNumerator = Int64(rate.den) * Int64(tb.den)
        let frameDenominator = Int64(rate.num) * Int64(tb.num)
        guard frameNumerator % frameDenominator != 0 else { return nil }
        let scale: Int64 = rate.num < 10000 ? 1000 : 1
        return CFRFrameGrid(
            sourceTimeBase: tb,
            originPts: startPts == Int64.min ? 0 : startPts,
            outputTimeBase: AVRational(num: 1, den: Int32(Int64(rate.num) * scale)),
            frameTicks: Int64(rate.den) * scale
        )
    }

    /// `ticks` (source time base) in `outputTimeBase`, rounded to the nearest tick.
    func rescale(_ ticks: Int64) -> Int64 {
        av_rescale_q_rnd(ticks, sourceTimeBase, outputTimeBase, AV_ROUND_NEAR_INF)
    }

    /// The grid slot for a source-axis timestamp, in `outputTimeBase`, or nil when it lies more
    /// than one source tick from every slot (or is NOPTS).
    ///
    /// On a tracked grid the test is the segment's band instead (`Phase`).
    ///
    /// - Parameter tracking: false for a time that must not open or widen the band. A decode time is
    ///   one: it is placed against the band the presentation times found, but a DTS that sits a
    ///   constant step off the PTS axis (a sanitized Matroska DTS) must not stretch it. It snaps
    ///   within two source ticks of the band's middle, and the muxer's sanitizer keeps it rising.
    func snap(_ sourcePts: Int64, tracking: Bool = true) -> Int64? {
        guard sourcePts != Int64.min else { return nil }
        // Offset from the origin in output ticks, kept as the exact fraction N / D. One source tick
        // is `scale` in it, one slot `slotSpan`.
        let d = Int64(sourceTimeBase.den)
        let (delta, o1) = sourcePts.subtractingReportingOverflow(originPts)
        let (n, o2) = delta.multipliedReportingOverflow(by: scale)
        let (slotSpan, o3) = d.multipliedReportingOverflow(by: frameTicks)
        guard !o1, !o2, !o3, slotSpan > 0 else { return nil }
        if let phase {
            return snapTracked(n, slotSpan: slotSpan, phase: phase, tracking: tracking)
        }
        let slot = Self.roundedQuotient(n, slotSpan)
        let (onGrid, o4) = slot.multipliedReportingOverflow(by: slotSpan)
        guard !o4 else { return nil }
        // One source tick is `scale` in the N / D fraction.
        guard abs(n - onGrid) <= scale else { return nil }
        return rescale(originPts) &+ slot &* frameTicks
    }

    /// `snap` on a tracking grid, `n` already in the exact fraction's units.
    private func snapTracked(_ n: Int64, slotSpan: Int64, phase: Phase, tracking: Bool) -> Int64? {
        // The slot nearest `n` on the anchored grid, and how far `n` sits from it.
        func nearest(_ shift: Int64) -> (slot: Int64, residual: Int64)? {
            let slot = Self.roundedQuotient(n - shift, slotSpan)
            let (onGrid, overflow) = slot.multipliedReportingOverflow(by: slotSpan)
            return overflow ? nil : (slot, n - onGrid)
        }
        if tracking, !phase.usesBand { follow(phase: phase, nearest: nearest) }
        if tracking, phase.usesBand, !phase.isSet, let opening = opening(phase: phase, nearest: nearest) {
            phase.open(at: opening.residual)
            noteContested(phase)
            if opening.provisional {
                phase.record(source: n, placed: n)
                return nil
            }
            if let previousSlot = opening.previousSlot {
                // The band moved on one slot. If this frame would land on one the previous segment wrote
                // (a track that runs fast), it stays on the previous slot, and the next frame takes the
                // short step at its own time inside the fragment, where movenc keeps it.
                if let placed = admit(n, slot: opening.slot, slotSpan: slotSpan, phase: phase, tracking: true,
                                      recordsRefusal: false) {
                    return placed
                }
                return admit(n, slot: previousSlot, slotSpan: slotSpan, phase: phase, tracking: true)
            }
        }
        guard phase.isSet, phase.usesBand else {
            // No band yet (the frames so far sat too far out), or none to trust: the anchored test.
            guard let anchored = nearest(0), abs(anchored.residual) <= scale else {
                if tracking { phase.record(source: n, placed: n) }
                return nil
            }
            return admit(n, slot: anchored.slot, slotSpan: slotSpan, phase: phase, tracking: tracking)
        }
        guard var fit = nearest(phase.low / 2 + phase.high / 2) else { return nil }
        if !tracking {
            let middle = phase.low / 2 + phase.high / 2
            guard abs(fit.residual - middle) <= 2 * scale else { return nil }
            return rescale(originPts) &+ fit.slot &* frameTicks
        }
        var low = min(phase.low, fit.residual)
        var high = max(phase.high, fit.residual)
        let fits = high - low <= 2 * scale
        phase.noteFit(fits)
        if !fits {
            // The opener stood alone, so it was the irregular frame: open the band once more here.
            guard phase.members <= 1, !phase.reopened, let opening = opening(phase: phase, nearest: nearest) else {
                phase.record(source: n, placed: n)
                return nil
            }
            phase.open(at: opening.residual)
            phase.reopened = true
            noteContested(phase)
            // Two frames that do not fit each other say nothing about which one is right, so this one opens
            // the band but only moves within a tick (AE#1376).
            if opening.provisional || abs(opening.residual) > scale {
                phase.record(source: n, placed: n)
                return nil
            }
            fit = (opening.slot, opening.residual)
            low = opening.residual
            high = opening.residual
        }
        guard let placed = admit(n, slot: fit.slot, slotSpan: slotSpan, phase: phase, tracking: true) else {
            return nil
        }
        phase.low = low
        phase.high = high
        noteContested(phase)
        return placed
    }

    /// Follows the band through a segment that is not placed by it, only to learn whether its frames run
    /// at the grid's rate again.
    private func follow(phase: Phase, nearest: (Int64) -> (slot: Int64, residual: Int64)?) {
        guard phase.isSet else {
            if let opening = opening(phase: phase, nearest: nearest) { phase.open(at: opening.residual) }
            return
        }
        guard let fit = nearest(phase.low / 2 + phase.high / 2) else { return }
        let low = min(phase.low, fit.residual)
        let high = max(phase.high, fit.residual)
        let fits = high - low <= 2 * scale
        phase.noteFit(fits)
        guard fits else {
            // As with a band that places frames: an irregular keyframe stood alone, so open once more. Without
            // this a track whose keyframes are all irregular would never get its band back.
            if !phase.followedFit, !phase.reopened, let opening = opening(phase: phase, nearest: nearest) {
                phase.open(at: opening.residual)
                phase.reopened = true
            }
            return
        }
        phase.followedFit = true
        phase.low = low
        phase.high = high
    }

    /// Where a frame with no band yet opens one. Following on from the previous segment, the band that
    /// is within two source ticks of that segment's middle, up to `carryLimit` from its slot, and past
    /// that the nearest slot (one move per drift cycle). Otherwise
    /// the nearest slot up to `maximumPhase`. Further out the frame opens the band on the later slot but
    /// is `provisional`: it keeps its own time, because if it is an irregular frame rather than drift,
    /// the later slot is the next frame's.
    private func opening(
        phase: Phase, nearest: (Int64) -> (slot: Int64, residual: Int64)?
    ) -> (slot: Int64, residual: Int64, provisional: Bool, previousSlot: Int64?)? {
        if let carried = phase.carried, let fit = nearest(carried), abs(fit.residual - carried) <= 2 * scale {
            if abs(fit.residual) <= carryLimit { return (fit.slot, fit.residual, false, nil) }
            // Drifted past the limit: the band moves on one slot. A track that runs slow leaves one frame step
            // of two slots. One that runs fast loses a slot: the frame that would land on the previous
            // segment's last one is refused by the carried order check and keeps its own time. The opener is
            // snapped either way, never left to its own time: movenc pulls a fragment's first decode time
            // onto the previous one's end and its presentation time with it, which put an unsnapped opener
            // 0.7 ms from a neighbour (measured).
            guard let anchored = nearest(0) else { return nil }
            return (anchored.slot, anchored.residual, false, fit.slot)
        }
        guard let anchored = nearest(0) else { return nil }
        if abs(anchored.residual) <= maximumPhase { return (anchored.slot, anchored.residual, false, nil) }
        if anchored.residual > 0 { return (anchored.slot + 1, anchored.residual - slotSpan, true, nil) }
        return (anchored.slot, anchored.residual, true, nil)
    }

    /// Judged on the band's edges with two source ticks to spare: a frame's rounding moves it by up to
    /// half a tick, so a band right at half a slot can have its opener on one side and later frames on
    /// the other, and a restarted producer could then read the other slot without either being marked.
    private func noteContested(_ phase: Phase) {
        if (max(abs(phase.low), abs(phase.high)) + 2 * scale) * 2 >= slotSpan { phase.contested = true }
    }

    /// Puts a tracked presentation time on `slot` if that keeps it in order with the segment's recent
    /// frames, and records where it went.
    private func admit(_ n: Int64, slot: Int64, slotSpan: Int64, phase: Phase, tracking: Bool,
                       recordsRefusal: Bool = true) -> Int64? {
        let target = slot &* slotSpan
        guard tracking else { return rescale(originPts) &+ slot &* frameTicks }
        // One output tick, so two frames never round onto the same output time.
        let gap = Int64(sourceTimeBase.den)
        // The order check only sees frames that already came. A frame that has not come yet is at least
        // the segment's smallest spacing away, so a move shorter than that cannot pass it either.
        let spacing = phase.smallestSpacing()
        guard phase.keepsOrder(source: n, placed: target, gap: gap),
              spacing.map({ abs(target - n) < $0 - gap }) ?? true else {
            if recordsRefusal { phase.record(source: n, placed: n) }
            return nil
        }
        phase.record(source: n, placed: target)
        phase.members += 1
        return rescale(originPts) &+ slot &* frameTicks
    }

    /// A video packet on the output axis: `pts` and `dts` are item-axis (source minus `shift`), in
    /// the source time base. Nil when the PTS is off the grid, in which case the caller rescales
    /// the packet as it always did. The DTS takes its slot when it has one and never passes the PTS;
    /// a duration within one source tick of a frame becomes exactly one frame.
    func place(pts: Int64, dts: Int64, duration: Int64, shift: Int64) -> (pts: Int64, dts: Int64, duration: Int64)? {
        let unshift = shift == Int64.min ? 0 : shift
        guard pts != Int64.min, let gridPts = snap(pts &+ unshift) else { return nil }
        let shiftOut = rescale(unshift)
        let outPts = gridPts &- shiftOut
        var outDts = dts
        if dts != Int64.min {
            outDts = (snap(dts &+ unshift, tracking: false).map { $0 &- shiftOut } ?? rescale(dts))
            outDts = min(outDts, outPts)
        }
        let durationOut = rescale(duration)
        let oneTick = rescale(1)
        let outDuration = duration > 0 && abs(durationOut - frameTicks) <= oneTick ? frameTicks : durationOut
        return (outPts, outDts, outDuration)
    }

    static func roundedQuotient(_ n: Int64, _ d: Int64) -> Int64 {
        let q = n / d
        let r = n % d
        if 2 * abs(r) >= d { return r < 0 ? q - 1 : q + 1 }
        return q
    }
}
