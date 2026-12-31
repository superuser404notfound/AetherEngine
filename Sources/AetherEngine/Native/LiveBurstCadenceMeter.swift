import Foundation

/// How a live source on the software host's ring reader actually delivers: the wall-clock gaps
/// between the moments its newest media moved forward.
///
/// `SoftwareLiveHoldback` sizes the join lead, the rebuffer cushion and the catch-up band from the
/// unit a source delivers in. A live HLS ingest knows its unit from the segments. A raw MPEG-TS
/// stream over HTTP did not, so it was always treated as continuous (about a second at a time) and
/// held 4 s behind the newest media. Some IPTV panels send such a stream in bursts instead: 49 s at
/// connect, then about 10 s of media every 10 s (reported on a 1080i channel with a 2.5 s cushion). A
/// 4 s lead runs dry before every burst, and the catch-up after each rebuffer moved the picture back
/// to 4 s, so the session stalled three times in 40 s while KSPlayer, 22 to 27 s behind, played on.
///
/// The meter is fed by the ring reader only. That reader runs ahead of playback whatever the
/// transport does, so a gap it sees is the source's. The waits the engine puts on it (a DVR
/// recovery, a seek window, or a ring-headroom hold before evicting unplayed media) are reported
/// through `interrupt()` and close no gap.
///
/// Value type; the host keeps it under its own lock.
struct LiveBurstCadenceMeter: Equatable, Sendable {
    /// A gap shorter than this is a continuous source's ordinary chunking. The 4 s continuous lead
    /// already covers it (`1.5 x 2 + 1 = 4`), so it is not reported as a unit.
    static let minimumGapSeconds: Double = 2
    /// Closed gaps kept. The max over them is the unit, so the estimate recovers once a source
    /// stops bursting for this many gaps.
    static let windowSize = 8

    /// A source that has advanced this long without a gap is continuous, and its origin is remembered
    /// so (`LiveSourceCadenceMemory`): the next join there starts at once. Past
    /// `SoftwareLiveHoldback.assumedBurstUnitSeconds`, so a source bursting at that rhythm shows a gap first.
    static let continuousProofSeconds: Double = 12
    /// A longer silence is an outage or a reconnect, not a burst rhythm: no panel holds its media back
    /// that long, and a 30 s unit would already ask for the 45 s cushion ceiling. It closes no gap.
    static let maximumGapSeconds: Double = 30
    /// A step back in source time larger than this is a discontinuity (encoder restart, 33-bit wrap),
    /// and the meter starts over from it instead of waiting for the old newest PTS.
    static let discontinuitySeconds: Double = 10
    /// Steady delivery counts only near real time. Media arriving faster than this (a connect backlog
    /// still landing over a slow link) restarts the steady interval, so it proves nothing.
    static let steadyRateCeiling: Double = 1.5

    private var newestPts = -Double.infinity
    private var lastAdvanceAt: TimeInterval?
    private var steadySince: TimeInterval?
    private var steadySincePts: Double?
    private var gaps: [Double] = []
    /// A unit taken on trust until the first gap is measured: the remembered unit of the origin, or
    /// `SoftwareLiveHoldback.assumedBurstUnitSeconds` for a join that found the source silent.
    private var provisionalUnitSeconds: Double?

    /// Notes a packet at source PTS `pts` read at `now` (seconds on a monotonic clock). Returns the
    /// gap it closed, nil when it closed none.
    @discardableResult
    mutating func observe(pts: Double, at now: TimeInterval) -> Double? {
        guard pts.isFinite, now.isFinite else { return nil }
        if pts < newestPts - Self.discontinuitySeconds {
            interrupt()
        } else if pts <= newestPts {
            return nil
        }
        newestPts = pts
        defer { lastAdvanceAt = now }
        guard let last = lastAdvanceAt else {
            restartSteady(at: now, pts: pts)
            return nil
        }
        let gap = now - last
        guard gap >= Self.minimumGapSeconds else {
            if let since = steadySince, let sincePts = steadySincePts,
               pts - sincePts > Self.steadyRateCeiling * (now - since) + Self.minimumGapSeconds {
                restartSteady(at: now, pts: pts)
            }
            return nil
        }
        restartSteady(at: now, pts: pts)
        guard gap <= Self.maximumGapSeconds else { return nil }
        gaps.append(gap)
        if gaps.count > Self.windowSize { gaps.removeFirst(gaps.count - Self.windowSize) }
        return gap
    }

    /// The engine held the reader. The time it was held says nothing about the source, so the next
    /// advance starts a fresh interval instead of closing one.
    mutating func interrupt() {
        lastAdvanceAt = nil
        steadySince = nil
        steadySincePts = nil
    }

    private mutating func restartSteady(at now: TimeInterval, pts: Double) {
        steadySince = now
        steadySincePts = pts
    }

    /// Takes `unit` on trust until a gap is measured. A measured gap always wins.
    mutating func assume(unitSeconds unit: Double?) {
        provisionalUnitSeconds = unit.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    /// How long the source has advanced without a gap, measured from its first advance or its last gap.
    func steadySeconds(at now: TimeInterval) -> Double {
        guard let steadySince, lastAdvanceAt != nil else { return 0 }
        return max(0, now - steadySince)
    }

    /// Whether any gap of `minimumGapSeconds` or more has been measured.
    var hasMeasuredGap: Bool { !gaps.isEmpty }

    /// Whether the rhythm showed more than once. Only then is it remembered for the origin: one gap
    /// can be a hiccup, and a remembered unit steers every later join there.
    var hasRepeatedGap: Bool { gaps.count >= 2 }

    /// The longest recent gap, else the unit taken on trust, else nil (a continuous source).
    var deliveryUnitSeconds: Double? { gaps.max() ?? provisionalUnitSeconds }
}
