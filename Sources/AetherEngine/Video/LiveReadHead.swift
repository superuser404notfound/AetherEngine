import Foundation

/// AE#936: how far the cutter has read into the open live segment, and how fast that is moving.
///
/// The fastZap grace exists to let one more segment finalize. On a long GOP after a burst it cannot:
/// the backlog is drained, media now arrives at 1x, and the next keyframe is further away than the
/// whole grace. Only the read side knows that, because nothing finalizes while it is true.
struct LiveReadHead {
    private var samples: [(at: TimeInterval, ptsSeconds: Double)] = []
    private static let retainedSeconds: TimeInterval = 1.0
    /// When the reads on the current axis began. The samples keep only the last second, so their span
    /// cannot say it.
    private var startedAt: TimeInterval?

    /// Newest video presentation time read, on the same axis as the finalized segments' starts.
    var latestPtsSeconds: Double? { samples.last?.ptsSeconds }

    mutating func note(ptsSeconds: Double, at now: TimeInterval) {
        guard ptsSeconds.isFinite else { return }
        if let last = samples.last, ptsSeconds < last.ptsSeconds - 1 {
            // A discontinuity restarts the axis, and a rate across it means nothing.
            samples.removeAll(keepingCapacity: true)
            startedAt = nil
        }
        if startedAt == nil { startedAt = now }
        samples.append((now, ptsSeconds))
        let floor = now - Self.retainedSeconds
        if let keep = samples.firstIndex(where: { $0.at >= floor }), keep > 0 {
            samples.removeFirst(keep)
        }
    }

    /// Wall seconds since the reads on the current axis began, 0 before the first one.
    func secondsReading(now: TimeInterval) -> TimeInterval {
        startedAt.map { max(0, now - $0) } ?? 0
    }

    /// Media seconds read per wall second over the trailing `window`, or nil until the samples span
    /// at least `minimumSpan` (too short a span reads one demuxer chunk as a rate).
    func deliveryRate(now: TimeInterval, window: TimeInterval, minimumSpan: TimeInterval) -> Double? {
        guard let last = samples.last,
              let first = samples.first(where: { $0.at >= now - window }) else { return nil }
        let span = now - first.at
        guard span >= minimumSpan else { return nil }
        return max(0, last.ptsSeconds - first.ptsSeconds) / span
    }

    /// Media seconds read per wall second since the newest sample at least `window` old, or nil
    /// while the read head is younger than that. Unlike `deliveryRate`, a head that read nothing in
    /// the window reads 0, so a source that hands over media in chunks reads calm between them.
    func rateSinceSample(olderThan window: TimeInterval, now: TimeInterval) -> Double? {
        guard let last = samples.last,
              let base = samples.last(where: { $0.at <= now - window }) else { return nil }
        let span = now - base.at
        guard span > 0 else { return nil }
        return max(0, last.ptsSeconds - base.ptsSeconds) / span
    }
}

extension LiveEdgePolicy {
    /// The HOLD-BACK a raw live source that delivers in bursts `unitSeconds` apart is served: the software
    /// join lead for that unit (`1.5 x unit + 1 s`), and at least one unit plus a TARGETDURATION (AVPlayer
    /// sees a burst only at its next playlist reload) plus 2 s. At most `maximumEdgeCushionSeconds`.
    static func burstHoldBackSeconds(unitSeconds: Double, targetDuration: Int) -> Double {
        let lead = SoftwareLiveHoldback(deliveryUnitSeconds: unitSeconds).joinLeadSeconds
        let reload = unitSeconds + Double(targetDuration) + SoftwareLiveHoldback.resumeSlackSeconds
        return min(max(lead, reload), maximumEdgeCushionSeconds)
    }

    /// AE#936: the trailing window the grace reads the source's delivery rate over.
    static let graceRateWindowSeconds: TimeInterval = 0.5
    static let graceRateMinimumSpanSeconds: TimeInterval = 0.25
    /// How far the read head may trail the source: one demuxer read is about a third of a second of
    /// 6 Mbit/s TS, and a grace sized to exactly one GOP otherwise sits on the boundary (measured: a
    /// 1 s GOP at 1x lost its third segment and drew a -16832 without it).
    static let graceReachSlackSeconds: TimeInterval = 0.5

    /// Whether the rest of a fastZap grace can still change what the first manifest serves.
    ///
    /// Only a finalized segment adds depth, and the open one finalizes at the next keyframe. So the
    /// grace can help only if, at the rate the source is delivering (never assumed below 1x, a live
    /// source cannot sustain less), the open segment could still grow to the shortest segment seen so
    /// far. If it cannot, waiting serves the same window later. A burst still in progress reads as a
    /// high rate and keeps the grace.
    static func fastZapGraceIsFutile(
        openSegmentSeconds: Double,
        shortestSegmentSeconds: Double,
        deliveryRate: Double?,
        remainingGraceSeconds: TimeInterval
    ) -> Bool {
        guard let deliveryRate, deliveryRate.isFinite,
              openSegmentSeconds.isFinite, openSegmentSeconds >= 0,
              shortestSegmentSeconds.isFinite, shortestSegmentSeconds > 0,
              remainingGraceSeconds.isFinite, remainingGraceSeconds > 0
        else { return false }
        let reachable = openSegmentSeconds + max(1, deliveryRate) * remainingGraceSeconds
        return reachable + graceReachSlackSeconds < shortestSegmentSeconds
    }
}

extension LiveEdgePolicy {
    /// A source read faster than this multiple of real time is still landing its connect backlog.
    /// The software host judges the same burst by the same ratio (`SoftwareLiveJoinPolicy.calmGrowthRatio`).
    static let connectBacklogRateRatio: Double = 1.5
    /// The longest a first manifest waits for a connect backlog, counted from the moment it could
    /// have been served. The software host bounds its own wait for the burst the same way
    /// (`SoftwareLiveJoinPolicy.maximumSettleSeconds`).
    static let connectBacklogMaximumHoldSeconds: TimeInterval = 1.5
    /// The span the hold reads the source's rate over: media read per wall second since the newest
    /// reading at least this old. The software host judges its own burst calm over the same span
    /// (`SoftwareLiveJoinPolicy.calmWindowSeconds`).
    static let connectBacklogCalmWindowSeconds: TimeInterval = 0.25
    /// The span the slow-link check averages the read rate over: the read head's whole second. A
    /// source that hands over its backlog in chunks reads unevenly over the calm window, and one quiet
    /// moment between two chunks must not end a hold that is filling the window.
    ///
    /// The check may answer "too slowly" only once the head has been reading for this long. A connection
    /// is still speeding up before that, and its first half second reads far below what it goes on to
    /// deliver (measured on an IPTV channel: 5.8x after half a second, 24 s in by 1.7 s).
    static let connectBacklogPaceWindowSeconds: TimeInterval = 1.0

    /// Whether an initial `.fastZap` join still holds its first manifest for a connect backlog.
    ///
    /// An IPTV panel answers a connect with what it holds of the channel, at link speed, then sends
    /// in real time. A first window served while that lands is shallower than the holdback, so
    /// AVPlayer starts at its head, and the rest lands ahead of the playhead: the session then plays
    /// the backlog minus the holdback behind the live point for as long as it runs. So the serve
    /// waits while the source reads faster than `connectBacklogRateRatio` x real time, for at most
    /// `connectBacklogMaximumHoldSeconds`. A rate that cannot be read yet holds too: the reads have
    /// only just begun, which is when a backlog lands. A source that sends in real time reads about
    /// 1x by its second segment and is served at once.
    static func connectBacklogStillLanding(readRate: Double?, heldSeconds: TimeInterval) -> Bool {
        guard heldSeconds < connectBacklogMaximumHoldSeconds else { return false }
        guard let readRate, readRate.isFinite else { return true }
        return readRate > connectBacklogRateRatio
    }

    /// Whether a hold can still move where AVPlayer starts, judged on the window as the playlist would
    /// list it now (`window`). A backlog that lands more slowly than this would start the session later
    /// from the same head, further behind than serving at once, so the gate serves as it would without
    /// the hold. Two things move the start:
    ///
    /// - The segments after the head reach the holdback, so AVPlayer places the item past the head
    ///   (`LiveReloadPolicy.playerJoinsPastWindowHead`).
    /// - The window slides, so its head moves toward the live point. Only a window shorter than the
    ///   backlog does that.
    ///
    /// What lands by the bound counts in whole segments, because AVPlayer sees finalized segments only.
    /// The cutter cuts at least one segment per `longestSegmentSeconds` it reads past the last cut, and
    /// each is at least the shortest segment long. On a steady cadence the two are equal and the count
    /// is exact. On an uneven one it is low: a short first segment sets the length of every segment to
    /// come. So the media itself is counted too. At the bound one segment is still open, taken as the
    /// longest segment, or as what is open now if that is already more. Everything else read past the
    /// last cut is finalized by then. The larger count is used. What is already finalized after the head
    /// counts in full.
    ///
    /// This is an estimate, not a guarantee: both counts assume that no later GOP is longer than the
    /// longest so far. If one is, less finalizes by the bound than counted, and the hold can cost up to
    /// its bound without moving the start. No headroom is kept for that: a hold for nothing costs that
    /// much once, and a hold skipped by mistake leaves the whole session behind.
    ///
    /// The cuts are predicted on raw time, which is what the cutter reads. The depth they reach is
    /// compared as the playlist prints it, entry by entry in milliseconds, against the printed
    /// holdback: that is what `LiveReloadPolicy.playerJoinsPastWindowHead` judges the playlist on, so
    /// the two agree at the boundary. The media is counted in the least those entries can print
    /// (`leastServedMillisecondsPerSecond`), rounded down.
    static func connectBacklogCanMoveTheStart(readRate: Double, heldSeconds: TimeInterval,
                                              window: ConnectBacklogWindow, holdBackMilliseconds: Int) -> Bool {
        let remaining = max(0, connectBacklogMaximumHoldSeconds - heldSeconds)
        let unlisted = max(0, window.openSegmentSeconds) + max(0, readRate) * remaining
        guard window.longestSegmentSeconds > 0, unlisted.isFinite else { return true }
        let cuts = (unlisted / window.longestSegmentSeconds).rounded(.down)
        if Double(window.listedSegments) + cuts > Double(window.windowSegments) { return true }
        // At most `windowSegments` here, so the conversion cannot overflow.
        let bySegments = Int(cuts) * window.shortestSegmentMilliseconds
        let finalizes = max(0, unlisted - max(window.longestSegmentSeconds, window.openSegmentSeconds))
        let byMedia = Int((finalizes * leastServedMillisecondsPerSecond).rounded(.down))
        return window.finalizedMillisecondsPastHead + max(bySegments, byMedia) >= holdBackMilliseconds
    }

    /// The fewest milliseconds a playlist prints for a second of media finalized by ordinary cuts. An
    /// entry prints at most half a millisecond under its raw length, and an ordinary cut comes no sooner
    /// than the `.fastZap` cut target, half a second. A cut forced by a discontinuity can come sooner, so
    /// a run of those can print slightly less.
    static let leastServedMillisecondsPerSecond: Double = 999

    /// The first live window as a playlist build would list it now, for `connectBacklogCanMoveTheStart`.
    struct ConnectBacklogWindow: Equatable {
        /// Segments listed from the head on.
        var listedSegments: Int
        /// The most segments the playlist lists before it slides.
        var windowSegments: Int
        /// The finalized entries after the head, each as printed (`servedMilliseconds`), summed.
        var finalizedMillisecondsPastHead: Int
        /// Media the cutter has read past the last finalized segment.
        var openSegmentSeconds: Double
        /// The shortest listed segment as printed: what each projected cut adds at least.
        var shortestSegmentMilliseconds: Int
        /// The longest listed segment, raw: what predicts the cuts.
        var longestSegmentSeconds: Double
    }

    /// A duration as a playlist serves it: `EXTINF` and `HOLD-BACK` print three decimals, so this is the
    /// value AVPlayer reads, in whole milliseconds.
    static func servedMilliseconds(_ seconds: Double) -> Int {
        guard seconds.isFinite else { return 0 }
        return Int(((Double(String(format: "%.3f", seconds)) ?? seconds) * 1000).rounded())
    }
}
