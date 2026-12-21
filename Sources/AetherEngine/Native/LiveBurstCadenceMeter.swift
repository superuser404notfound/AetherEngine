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
/// transport does, so a gap it sees is the source's. The one wait the engine puts on it (a DVR
/// recovery or a seek window) is reported through `interrupt()` and closes no gap.
///
/// Value type; the host keeps it under its own lock.
struct LiveBurstCadenceMeter: Equatable, Sendable {
    /// A gap shorter than this is a continuous source's ordinary chunking. The 4 s continuous lead
    /// already covers it (`1.5 x 2 + 1 = 4`), so it is not reported as a unit.
    static let minimumGapSeconds: Double = 2
    /// Closed gaps kept. The max over them is the unit, so the estimate recovers once a source
    /// stops bursting for this many gaps.
    static let windowSize = 8

    private var newestPts = -Double.infinity
    private var lastAdvanceAt: TimeInterval?
    private var gaps: [Double] = []

    /// Notes a packet at source PTS `pts` read at `now` (seconds on a monotonic clock). Returns the
    /// gap it closed, nil when it closed none.
    @discardableResult
    mutating func observe(pts: Double, at now: TimeInterval) -> Double? {
        guard pts.isFinite, now.isFinite, pts > newestPts else { return nil }
        newestPts = pts
        defer { lastAdvanceAt = now }
        guard let last = lastAdvanceAt else { return nil }
        let gap = now - last
        guard gap >= Self.minimumGapSeconds else { return nil }
        gaps.append(gap)
        if gaps.count > Self.windowSize { gaps.removeFirst(gaps.count - Self.windowSize) }
        return gap
    }

    /// The engine held the reader. The time it was held says nothing about the source, so the next
    /// advance starts a fresh interval instead of closing one.
    mutating func interrupt() {
        lastAdvanceAt = nil
    }

    /// The longest recent gap, nil for a source that has shown none of `minimumGapSeconds` or more.
    var deliveryUnitSeconds: Double? { gaps.max() }
}
