import Foundation

/// A progressing audio/item clock is not proof of a progressing video presentation.
/// The caller excludes PiP (its inline layer may legitimately be unready), external
/// playback, seeks, hidden surfaces and source starvation before offering an observation.
struct VideoPresentationProgress {
    enum Action: String { case nudge, reload }
    private var suspectClock: Double?
    private var suspectAt: Double?
    private var healthyAt: Double?
    private var lastClock: Double?
    private var lastObservation: Double?
    private(set) var attempts = 0

    mutating func rearm() { attempts = 0; suspectClock = nil; suspectAt = nil }

    /// The action `observe` returned last could not be carried out.
    mutating func withdraw() { attempts = Swift.max(0, attempts - 1) }

    mutating func observe(clock: Double, now: Double, eligible: Bool,
                          missingVideo: Bool, frameDuration: Double?,
                          hasHealthyVideo: Bool = true, nudgesSooner: Bool = false) -> Action? {
        defer { lastClock = clock; lastObservation = now }
        guard eligible, clock.isFinite, now.isFinite else {
            suspectClock = nil; suspectAt = nil; healthyAt = nil
            return nil
        }
        if let lastClock, let lastObservation,
           clock < lastClock || clock - lastClock > 1 || now - lastObservation > 1 {
            suspectClock = nil; suspectAt = nil; healthyAt = nil
        }
        guard missingVideo else {
            suspectClock = nil; suspectAt = nil
            guard hasHealthyVideo else { healthyAt = nil; return nil }
            if healthyAt == nil { healthyAt = now }
            // A momentary ready flag after a seek does not buy unlimited repair attempts.
            if now - (healthyAt ?? now) >= 5 { attempts = 0 }
            return nil
        }
        healthyAt = nil
        if suspectAt == nil { suspectAt = now; suspectClock = clock }
        let duration = frameDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        // `nudgesSooner`: the caller has watched for a while already and the first step is a cheap one.
        // The second is for a decoder that only needs a moment to catch up after a seek.
        let threshold = nudgesSooner && attempts == 0 ? 1 : Swift.max(3, 6 * duration)
        guard attempts < 2, now - (suspectAt ?? now) >= threshold,
              clock - (suspectClock ?? clock) >= threshold * 0.8 else { return nil }
        attempts += 1
        suspectAt = nil; suspectClock = nil
        return attempts == 1 ? .nudge : .reload
    }
}

/// Decoded-output observations, not a count of frames physically displayed by AVPlayerLayer.
struct VideoFrameProgress {
    enum Event: Equatable {
        case began(age: Double, clockAdvance: Double)
        case ended(age: Double)
    }
    private(set) var samples = 0
    private(set) var frameTime: Double?
    private var changedAt: Double?
    private var clockAtChange: Double?
    private var lastClock: Double?
    private var gapReported = false
    private(set) var recoveryPending = false

    mutating func beginRecovery() { recoveryPending = samples >= 3 || recoveryPending }

    mutating func reset(preservingRecovery: Bool = false) {
        let pending = preservingRecovery && recoveryPending
        self = Self()
        recoveryPending = pending
    }

    func age(at now: Double) -> Double? { changedAt.map { Swift.max(0, now - $0) } }

    /// Require both a progressing clock and fresh observations. A suspended sampler
    /// or an output which never produced pictures cannot diagnose a stalled decoder.
    func isStalled(at now: Double, lastSampleAt: Double?, frameDuration: Double?) -> Bool {
        guard samples >= 3 || recoveryPending, let lastSampleAt, now >= lastSampleAt,
              now - lastSampleAt <= 0.25, let changedAt, let clockAtChange, let lastClock else { return false }
        let duration = frameDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        let threshold = Swift.max(0.35, 3 * duration)
        return now - changedAt >= threshold && lastClock - clockAtChange >= threshold * 0.8
    }

    mutating func observe(frame: Double?, clock: Double, now: Double,
                          eligible: Bool, frameDuration: Double?) -> Event? {
        guard eligible, clock.isFinite, now.isFinite else { reset(); return nil }
        if let lastClock, clock < lastClock || clock - lastClock > 1 {
            reset() // seek/item swap or a delayed sampling task, never a decoder verdict
        }
        lastClock = clock
        if let frame, frame.isFinite, frame != frameTime {
            let age = changedAt.map { Swift.max(0, now - $0) }
            let recovered = gapReported
            recoveryPending = false
            samples += 1; frameTime = frame; changedAt = now; clockAtChange = clock
            gapReported = false
            return recovered ? .ended(age: age ?? 0) : nil
        }
        // An internal repair can briefly pause/detach the output. Preserve its verified
        // stall, but start a fresh grace period on resumed observation, never while waiting.
        if recoveryPending, changedAt == nil { changedAt = now; clockAtChange = clock }
        guard samples >= 3 || recoveryPending, let changedAt, let clockAtChange else { return nil }
        let age = Swift.max(0, now - changedAt)
        let advance = clock - clockAtChange
        let duration = frameDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        let threshold = Swift.max(0.35, 3 * duration)
        guard !gapReported, age >= threshold, advance >= threshold * 0.8 else { return nil }
        gapReported = true
        return .began(age: age, clockAdvance: advance)
    }
}

/// AE#1346: output that keeps arriving, but only one picture per GOP. AVPlayer can fall into this after
/// a seek and stay there. Every keyframe ends the gap before it, so `VideoFrameProgress` never sees a
/// stall that lasts.
struct VideoCadenceProgress {
    /// Pictures in a row that each came alone before the output counts as sparse.
    static let sparseRun = 3
    /// Closely spaced pictures in a row that show the output is running normally.
    static let steadyRun = 20
    private var steady = 0
    /// The last pictures that each came alone, with the one before them in front.
    private var lone: [Double] = []
    /// Normal since the last interrupt. Few pictures after that are the source's own (a slide in a
    /// screen recording), not the state a seek leaves behind.
    private var steadySinceInterrupt = false
    private var last: (frame: Double, at: Double)?

    /// The item times of the lone pictures, once there are enough of them. Whether that is a defect depends on
    /// what the source has between them (`VideoPictureTimes`). The output cannot tell: a session that starts in
    /// the middle can be down to its keyframes from the first picture on.
    var sparsePictures: [Double]? {
        !steadySinceInterrupt && lone.count > Self.sparseRun ? lone : nil
    }

    /// A seek, pause, return to normal speed or detached output.
    mutating func interrupt() { steady = 0; lone = []; last = nil; steadySinceInterrupt = false }

    /// Only for a picture that was not there at the previous sample, taken at `previousSampleAt`.
    mutating func observe(frame: Double, now: Double, previousSampleAt: Double?, frameDuration: Double?) {
        // Without a known rate, few pictures may simply be what the source has.
        guard frame.isFinite, now.isFinite,
              let frameDuration, frameDuration.isFinite, frameDuration > 0 else {
            steady = 0; lone = []; last = nil
            return
        }
        defer { last = (frame, now) }
        guard let last else { return }
        guard frame > last.frame, now > last.at else { steady = 0; lone = []; return }
        let threshold = Swift.max(0.2, 5 * frameDuration) - 0.001
        guard frame - last.frame >= threshold, now - last.at >= threshold else {
            lone = []; steady += 1
            if steady >= Self.steadyRun { steadySinceInterrupt = true }
            return
        }
        steady = 0
        // A busy main thread samples late and jumps over pictures that were there. Only a look shortly
        // before, which found nothing new, shows that this one came alone.
        guard let previousSampleAt, now - previousSampleAt <= threshold / 2 else { lone = []; return }
        if lone.isEmpty { lone = [last.frame] }
        lone.append(frame)
        if lone.count > Self.sparseRun + 1 { lone.removeFirst() }
    }
}

/// AE#1346: when the source has a picture, in steps of 10 ms. Kept for the whole session,
/// because a seek plays from segments an earlier producer wrote. Three hours take about 17,000 entries.
final class VideoPictureTimes: @unchecked Sendable {
    /// So many pictures between two shown ones, and they did not come alone in the source.
    static let skippedPictures = 3
    private static let limit = 100_000
    private let lock = NSLock()
    /// 64 steps each.
    private var blocks: [Int: UInt64] = [:]

    func insert(_ seconds: Double) {
        guard let step = Self.step(seconds) else { return }
        lock.lock()
        defer { lock.unlock() }
        // A live channel that runs for days. What is left behind is at least eight hours back.
        if blocks.count >= Self.limit {
            let oldest = (step >> 6) - Self.limit / 2
            blocks = blocks.filter { $0.key >= oldest }
        }
        blocks[step >> 6, default: 0] |= 1 << UInt64(step & 63)
    }

    /// Whether the source has pictures in every gap between the shown ones. A stretch nobody has written says no.
    func hasMore(between shown: [Double]) -> Bool {
        guard shown.count > 1 else { return false }
        lock.lock()
        defer { lock.unlock() }
        return zip(shown, shown.dropFirst()).allSatisfy { from, to in
            guard let from = Self.step(from), let to = Self.step(to), to - from > 4, to - from < 6000 else { return false }
            // Two steps off each end, so that rounding does not count the shown pictures themselves.
            let found = (from + 2...to - 2).lazy.filter { self.blocks[$0 >> 6, default: 0] & (1 << UInt64($0 & 63)) != 0 }
            return found.prefix(Self.skippedPictures).count == Self.skippedPictures
        }
    }

    func adoptContents(of other: VideoPictureTimes) {
        other.lock.lock()
        let adopted = other.blocks
        other.lock.unlock()
        lock.lock()
        blocks.merge(adopted) { $0 | $1 }
        lock.unlock()
    }

    private static func step(_ seconds: Double) -> Int? {
        guard seconds.isFinite, abs(seconds) < 1e12 else { return nil }
        return Int((seconds * 100).rounded())
    }
}

/// Compressed packet cadence after replay admission. A gap is evidence, not a playback command.
struct VideoPacketProgress {
    struct Gap {
        let previous: Double
        let seconds: Double
        let cadence: Double
    }
    private var last: Double?
    private var intervals: [Double] = []

    var cadence: Double? {
        let ordered = intervals.sorted()
        return ordered.isEmpty ? nil : ordered[ordered.count / 2]
    }

    mutating func observe(_ seconds: Double) -> Gap? {
        guard seconds.isFinite else { return nil }
        defer { last = seconds }
        guard let previous = last else { return nil }
        let delta = seconds - previous
        guard delta > 0 else {
            if delta < 0 { intervals.removeAll(keepingCapacity: true) }
            return nil
        }
        let cadence = self.cadence
        if intervals.count >= 4, let cadence, delta > Swift.max(0.25, 5 * cadence) {
            return Gap(previous: previous, seconds: delta, cadence: cadence)
        }
        intervals.append(delta)
        if intervals.count > 8 { intervals.removeFirst() }
        return nil
    }
}
