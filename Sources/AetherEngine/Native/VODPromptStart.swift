import Foundation

/// When a native VOD session may end AVPlayer's stall-avoidance hold after a start or a seek
/// (`LoadOptions.vodStartsPromptly`). Pure: `NativeAVPlayerHost` feeds it the edges and asks.
///
/// A landing is the mount or the last seek the engine issued. AVPlayer shows its first frame and then
/// waits (`toMinimizeStalls`) until its own estimate trusts the link. A live join cuts that short on
/// buffer depth alone (AE#440), because a live source arrives at 1x and depth is all it can show. A
/// file can show more: how fast the buffer filled since the landing.
struct VODPromptStart: Sendable, Equatable {
    /// How much faster than it plays the landing must have filled. Below it the buffer gained while
    /// playing would not outgrow an ordinary dip of the link. A multiple of the playing rate: at 2x the
    /// fill has to reach 3 media seconds per second.
    static let minimumFillRate: Double = 1.5

    /// Seconds of growth the rate is read over, at least. A segment served while it is written arrives
    /// in fragments of about half a second, and two of them can land in the same millisecond.
    static let minimumMeasuredSeconds: Double = 1.0

    /// How far the clock may have moved from the landing and still be in it.
    static let landingToleranceSeconds: Double = 0.75

    private struct Growth: Sendable, Equatable {
        var at: Double
        var end: Double
    }

    let isEnabled: Bool
    /// Item seconds the landing aims at; nil while none is open.
    private(set) var landing: Double?
    /// When the landing opened, on the clock `bufferReached` is given.
    private var openedAt: Double?
    /// Where the buffer over the landing ended when it opened. Media up to here was already there, so it
    /// says nothing about the link.
    private var base: Double?
    private var first: Growth?
    private var latest: Growth?

    init(isEnabled: Bool = false) {
        self.isEnabled = isEnabled
    }

    /// A mount or a seek aims at `seconds`, at `now` seconds of the clock `bufferReached` is given, with
    /// the buffer over it already reaching `bufferedEnd`. A target that is not a number opens nothing.
    mutating func beganLanding(at seconds: Double?, now: Double? = nil, bufferedEnd: Double? = nil) {
        landing = isEnabled ? seconds.flatMap { $0.isFinite ? $0 : nil } : nil
        openedAt = landing == nil ? nil : now.flatMap { $0.isFinite ? $0 : nil }
        base = landing.map { max($0, bufferedEnd.flatMap { $0.isFinite ? $0 : nil } ?? $0) }
        first = nil
        latest = nil
    }

    /// The landing is over: the item rolled, or the hold was ended. What stalls later is a rebuffer, and
    /// AVPlayer's wait is the right answer to one.
    mutating func endedLanding() {
        landing = nil
        openedAt = nil
        base = nil
        first = nil
        latest = nil
    }

    /// The contiguous buffer over the landing reaches `end`, at `now` seconds of a monotonic clock.
    mutating func bufferReached(_ end: Double, now: Double) {
        guard let landing, end.isFinite, now.isFinite else { return }
        // Read before the landing opened, and still on its way to the main actor when it did: no growth of
        // this landing, but what it shows over the landing was already there.
        if let openedAt, now < openedAt {
            if end > landing, let base { self.base = max(base, end) }
            return
        }
        guard end > landing else {
            // Flushed: what arrived before says nothing about what comes now, and what comes now is all new.
            first = nil
            latest = nil
            base = landing
            return
        }
        guard let last = latest else {
            first = Growth(at: now, end: end)
            latest = first
            return
        }
        if end > last.end { latest = Growth(at: now, end: end) }
    }

    /// Seconds of media gained per second. Read from the landing's first media once
    /// `minimumMeasuredSeconds` arrived after it, so the wait for the connection is not in it.
    ///
    /// Until then, from the moment the landing opened, once that much arrived past what was buffered then
    /// (AE#1312). AVPlayer asks for the next segment only after it rolls, so a landing whose first segment
    /// arrived whole grows in one step and then not again until the hold is over. Counted from the
    /// landing, that step still shows how fast it came, and the connection's wait only makes the reading
    /// slower. Media buffered before the landing is not counted: a seek into it shows nothing new.
    var fillRate: Double? {
        guard let latest else { return nil }
        if let first, latest.end - first.end >= Self.minimumMeasuredSeconds {
            let elapsed = latest.at - first.at
            return elapsed > 0 ? (latest.end - first.end) / elapsed : .infinity
        }
        guard let base, let openedAt, latest.end - base >= Self.minimumMeasuredSeconds else { return nil }
        let elapsed = latest.at - openedAt
        return elapsed > 0 ? (latest.end - base) / elapsed : .infinity
    }

    /// Whether to end the hold now.
    ///
    /// Not asked: that the item is ready. The live lever asks, because under an `EXT-X-START` an unready
    /// item's clock is where the loader began and not where playback will (AE#684). A VOD landing is an
    /// exact seek the engine issued, so the place is known before the item is ready and the depth is
    /// measured from it. Asking would cost the start most of its gain: on a slow link AVPlayer calls the
    /// item ready only when it is about to roll by itself.
    ///
    /// - Parameters:
    ///   - playbackRate: the rate the start would play at. The fill rate and the depth both scale with it,
    ///     the depth never below its 1x value.
    ///   - isHolding: AVPlayer waits to minimise stalls, read from the player for this decision.
    ///   - engineHoldInFlight: a seek has not landed yet, or a premature-end recovery is under way.
    ///   - playhead: where playback will begin, in item seconds. The caller takes it from the landing until
    ///     the item's own clock has got there.
    ///   - bufferedEnd: the end of the contiguous buffer over `playhead`.
    func shouldStart(
        hostWantsToPlay: Bool,
        playbackRate: Double = 1,
        isHolding: Bool,
        engineHoldInFlight: Bool,
        playhead: Double,
        bufferedEnd: Double
    ) -> Bool {
        guard isEnabled, hostWantsToPlay, isHolding, !engineHoldInFlight else { return false }
        guard playbackRate.isFinite, playbackRate > 0 else { return false }
        guard let landing, playhead.isFinite, bufferedEnd.isFinite,
              abs(playhead - landing) <= Self.landingToleranceSeconds,
              bufferedEnd - playhead >= NativeAVPlayerHost.minimumLiveJoinBufferAhead * max(1, playbackRate),
              let fillRate else { return false }
        return fillRate >= Self.minimumFillRate * playbackRate
    }
}
