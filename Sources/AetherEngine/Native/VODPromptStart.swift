import AVFoundation
import Foundation
import ObjectiveC

/// How fast a player's buffer is filling, from the last two times it grew: the evidence a prompt
/// start is decided on. Pure, so the decision is tested without a player.
///
/// The clock runs between two arrivals, not from the seek: AVPlayer reports a flushed buffer only
/// together with the first media that replaces it, so the time a landing spent connecting is not
/// observable here, and is not what the question is about. Whether playback can be sustained is
/// how fast one segment follows another.
struct PromptStartFill: Equatable {
    /// One growth of the stretch being filled: when, and how far the stretch reached.
    struct Growth: Equatable {
        var at: Double
        var end: Double
    }

    private(set) var previous: Growth?
    private(set) var latest: Growth?
    /// The landing rolled. Nothing more to decide until media appears somewhere else.
    private(set) var isSpent = false

    /// The item changed or its buffer was flushed: a landing begins.
    mutating func emptied() {
        self = PromptStartFill()
    }

    /// The item's loaded ranges changed, at `now` seconds on any monotonic clock.
    mutating func loaded(_ ranges: [(start: Double, end: Double)], now: Double) {
        guard let range = ranges.max(by: { $0.end < $1.end }) else {
            emptied()
            return
        }
        guard let latest else {
            self.latest = Growth(at: now, end: range.end)
            return
        }
        // The same stretch, trimmed behind the playhead or unchanged.
        guard range.end > latest.end else {
            if range.end < latest.end - Self.joinTolerance { restart(at: now, end: range.end) }
            return
        }
        // Media that does not join what was there: a landing somewhere else.
        guard range.start <= latest.end + Self.joinTolerance else {
            restart(at: now, end: range.end)
            return
        }
        previous = latest
        self.latest = Growth(at: now, end: range.end)
    }

    private mutating func restart(at now: Double, end: Double) {
        self = PromptStartFill()
        latest = Growth(at: now, end: end)
    }

    /// The rate rolled: this landing is over.
    mutating func spend() {
        isSpent = true
    }

    /// Seconds of media gained per second of wall time between the last two growths. nil until
    /// the stretch has grown twice.
    var rate: Double? {
        guard let previous, let latest, latest.at > previous.at else { return nil }
        return (latest.end - previous.end) / (latest.at - previous.at)
    }

    /// Two ranges this close are one stretch (segment boundaries are not exact to the sample).
    static let joinTolerance = 0.25
}

/// Starts a VOD item as soon as it holds enough to roll and the source has shown it delivers
/// faster than the title plays, instead of waiting out AVPlayer's stall-avoidance hold.
///
/// *Why:* after a start or a seek AVPlayer shows the first frame and then holds it
/// (`AVPlayerWaitingToMinimizeStallsReason`) until it has three to four seconds buffered, whatever
/// the link. Measured on an 80 Mbit/s remux over a link doing 300 to 480 Mbit/s: 0.25 to 0.5 s of
/// still picture after every seek and 0.4 s at the start, with the buffer filling at five to
/// twenty times the playing rate throughout. Upstream cuts the same hold short for a live join
/// (AE#440) on buffer depth alone, because a live source fills at 1x and depth is all it has. A
/// file has better evidence: how fast one segment follows another.
///
/// *When it starts:* the player is waiting to minimise stalls, the item is not live, the buffer
/// holds at least `minimumBufferAhead` contiguous seconds past the playhead, and its last growth
/// came at `minimumFillRate` times the wall clock or faster. It asks when the hold begins and each
/// time the buffer grows, and stops asking once the rate rolls: a stall in the middle of playback
/// keeps AVPlayer's own policy, as upstream's live lever does.
///
/// *Not asked of the item: that it be ready.* Upstream's live lever asks, because under an
/// `EXT-X-START` placement an unready item's playhead is where the loader began, not where
/// playback will (AE#684). A VOD mount is placed by a seek, the playhead reads the target, and
/// the depth is measured contiguously from it: a playhead outside the loaded media reads as no
/// depth and is refused. Measured at the start of a remux: the item turns ready 60 ms after the
/// call, where left alone it turned ready with its fourth segment.
///
/// *What it costs:* a source that delivered quickly and then collapses within the first second
/// stalls where it would have started later. AVPlayer then waits as it always does.
///
/// Everything is driven by the player's own key-value changes; nothing here waits or polls.
/// The object is owned by the player it watches (an associated object), so the host's only part
/// is `attach(to:)`.
@MainActor
final class VODPromptStart {
    /// Off unless a host turns it on (`AetherEngine.vodStartsPromptly`).
    nonisolated(unsafe) static var isEnabled = false

    /// Contiguous seconds past the playhead a prompt start needs. Below it AVPlayer does not take
    /// the start: measured at 1.28 s the call was answered with the same hold (`AVPlayer.h`: over
    /// too little media it "will act as if the buffer became empty"), at 1.53 s and above the
    /// rate rolled within 30 ms. The same floor upstream found for a live join.
    nonisolated static let minimumBufferAhead = 1.5

    /// How much faster than it plays the buffer must have filled.
    nonisolated static let minimumFillRate = 1.5

    nonisolated static func shouldStart(
        enabled: Bool,
        isSpent: Bool,
        isWaitingToMinimizeStalls: Bool,
        itemIsLive: Bool,
        playbackBufferEmpty: Bool,
        bufferedAheadSeconds: Double,
        fillRate: Double?
    ) -> Bool {
        guard enabled, !isSpent, isWaitingToMinimizeStalls, !itemIsLive else { return false }
        guard !playbackBufferEmpty, bufferedAheadSeconds.isFinite,
              bufferedAheadSeconds >= minimumBufferAhead else { return false }
        guard let fillRate else { return false }
        return fillRate >= minimumFillRate
    }

    private nonisolated(unsafe) static var associationKey: UInt8 = 0

    /// Watch `player` for as long as it lives.
    static func attach(to player: AVPlayer) {
        objc_setAssociatedObject(player, &associationKey, VODPromptStart(player: player), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private weak var player: AVPlayer?
    private var playerObservations: [NSKeyValueObservation] = []
    private var itemObservation: NSKeyValueObservation?
    private var fill = PromptStartFill()
    private var isWaitingToMinimizeStalls = false
    private var isReadingBuffer = false

    private init(player: AVPlayer) {
        self.player = player
        playerObservations = [
            player.observe(\.currentItem, options: [.initial]) { [weak self] player, _ in
                let item = player.currentItem
                Task { @MainActor in self?.itemChanged(to: item) }
            },
            player.observe(\.timeControlStatus, options: []) { [weak self] player, _ in
                let status = player.timeControlStatus
                let reason = player.reasonForWaitingToPlay
                Task { @MainActor in self?.transportChanged(status: status, reason: reason) }
            },
            player.observe(\.reasonForWaitingToPlay, options: []) { [weak self] player, _ in
                let status = player.timeControlStatus
                let reason = player.reasonForWaitingToPlay
                Task { @MainActor in self?.transportChanged(status: status, reason: reason) }
            },
        ]
    }

    private nonisolated static func now() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    private func itemChanged(to item: AVPlayerItem?) {
        itemObservation = nil
        fill.emptied()
        guard let item else { return }
        itemObservation = item.observe(\.loadedTimeRanges, options: []) { [weak self] item, _ in
            // Read from the object, not a decoded change (AE#998: a typed `.new` value is cast through
            // the Swift overlay on every notification, a conformance scan that held main on stop).
            let ranges = item.loadedTimeRanges.map { value -> (start: Double, end: Double) in
                let range = value.timeRangeValue
                return (range.start.seconds, (range.start + range.duration).seconds)
            }
            let now = Self.now()
            Task { @MainActor in self?.loaded(ranges, of: item, at: now) }
        }
    }

    private func loaded(_ ranges: [(start: Double, end: Double)], of item: AVPlayerItem, at now: Double) {
        guard player?.currentItem === item else { return }
        fill.loaded(ranges.filter { $0.start.isFinite && $0.end.isFinite }, now: now)
        startIfHolding()
    }

    private func transportChanged(status: AVPlayer.TimeControlStatus, reason: AVPlayer.WaitingReason?) {
        // Rolling spends the landing, as it does for upstream's live lever: past it a hold is a
        // stall, and AVPlayer's wait is the right answer to one.
        if status == .playing { fill.spend() }
        let wasHolding = isWaitingToMinimizeStalls
        isWaitingToMinimizeStalls = status == .waitingToPlayAtSpecifiedRate && reason == .toMinimizeStalls
        // Only the hold beginning is a reason to ask. A start the player declines republishes the
        // same hold, and asking again on that would be asking in a loop; the next arrival asks.
        if isWaitingToMinimizeStalls, !wasHolding { startIfHolding() }
    }

    private func startIfHolding() {
        guard Self.isEnabled, !fill.isSpent, isWaitingToMinimizeStalls, !isReadingBuffer,
              let fillRate = fill.rate, fillRate >= Self.minimumFillRate,
              let player, let item = player.currentItem else { return }
        isReadingBuffer = true
        Task { @MainActor [weak self] in
            // Off the main actor, as upstream reads it: the media server can be slow to answer
            // while a player holds (AE#422).
            let reading = await NativeAVPlayerHost.liveJoinBufferReading(item)
            let isLive = await AVFoundationOffMain.read(item, on: NativeAVPlayerHost.offMainReadQueue) {
                !$0.duration.isNumeric
            }
            guard let self else { return }
            self.isReadingBuffer = false
            // The reading took a moment: decide on what is true now.
            guard player.currentItem === item else { return }
            guard Self.shouldStart(
                enabled: Self.isEnabled,
                isSpent: self.fill.isSpent,
                isWaitingToMinimizeStalls: self.isWaitingToMinimizeStalls,
                itemIsLive: isLive,
                playbackBufferEmpty: reading.bufferEmpty,
                bufferedAheadSeconds: reading.aheadSeconds,
                fillRate: self.fill.rate
            ) else { return }
            // `defaultRate` is where the session's speed lives (upstream #436).
            let rate = player.defaultRate != 0 ? player.defaultRate : 1.0
            EngineLog.emit(String(
                format: "[VODPromptStart] cutting the stall-avoidance wait short at rate %.2f "
                    + "(buffer ahead %.2fs, filling at %.1fx)", rate, reading.aheadSeconds, fillRate),
                category: .engine)
            player.playImmediately(atRate: rate)
        }
    }
}
