import Foundation

/// Which audio streams a software live session has read, program by program, and from that the one that belongs at a
/// place on the timeline.
///
/// A live MPEG-TS source can restart its clock for a program whose audio streams differ from the ones the session
/// opened with: two tracks before, one of them in an ad, two again behind it. A clock step of the picture starts a new
/// program here. Without one a stream that goes silent is only pausing.
///
/// The read loops fill it. They are ahead of the playhead, with a DVR window by minutes, and the viewer can seek both
/// ways, so nothing is acted on when it is read. `SoftwarePlaybackHost` asks again and again what belongs where the
/// playhead is.
final class LiveAudioPresence: @unchecked Sendable {
    enum Answer: Equatable, Sendable {
        /// The chosen stream belongs here.
        case chosen
        /// It is absent here while `streams` deliver. `program` counts the clock steps before it.
        case standIn(streams: [Int32], program: Int)
        /// Not known yet, or nothing else delivers: leave it as it is.
        case unknown
    }

    private struct Stream {
        /// The delivery since the last gap.
        var runStart: Double
        var lastAt: Double
        /// Where it first delivered steadily.
        var steadyFrom: Double?
        /// The time of its last sound. It is read behind the picture it belongs to, so this is before `lastAt`.
        var soundAt = -Double.infinity
    }

    private enum Status {
        case present(from: Double)
        case absent
        /// Read last, and it can still turn out to be there.
        case open
    }

    private struct Program {
        let number: Int
        let start: Double
        /// What the clock stepped by, on a 33-bit clock: how far the old program's times read from this one's.
        let clockStep: Double
        var streams: [Int32: Stream] = [:]
    }

    /// Video time a program can start without the chosen stream before it counts as absent. Longer than the sound of a
    /// program stays away around a clock restart, short of what a viewer takes for a fault that will not mend.
    static let silenceSeconds = 3.0
    /// How long a stream has to deliver without a gap to count as carrying the sound.
    static let steadySeconds = 1.0
    /// Video time without a packet that ends a steady delivery.
    static let steadyGapSeconds = 1.0
    /// How far before the end of the chosen stream a session with a ring leaves it: its clock stops for more sound as
    /// soon as the queue runs low, and the picture with it.
    static let ringLeadSeconds = 0.5
    /// The same when that clock hardly moves any more. Then it waits there for sound that does not come.
    static let standingClockSeconds = 2.0
    private static let programLimit = 512
    private static let wrapSeconds = Double(1 << 33) / 90_000

    private let lock = NSLock()
    private var programs = [Program(number: 0, start: -.infinity, clockStep: 0)]
    private var videoAt = Double.nan
    private var videoRaw = Double.nan

    private static func onOneClock(_ seconds: Double) -> Double {
        let apart = abs(seconds).truncatingRemainder(dividingBy: wrapSeconds)
        return min(apart, wrapSeconds - apart)
    }

    /// The picture's clock stepped by `delta`; the first picture behind it is at `seconds` on the session's timeline.
    /// A step by a whole 33-bit wrap is libavformat's own and starts no program, and neither does a short one.
    func videoClockStepped(by delta: Double, atSeconds seconds: Double) {
        let step = Self.onOneClock(delta)
        guard seconds.isFinite, step >= LiveTimelineFold.thresholdSeconds else { return }
        lock.withLock {
            programs.append(Program(number: (programs.last?.number ?? 0) + 1, start: seconds, clockStep: step))
            if programs.count > Self.programLimit { programs.remove(at: 1) }
        }
    }

    /// A video packet at `seconds` on the session's timeline, `raw` on the source's clock.
    func video(atSeconds seconds: Double, raw: Double) {
        guard seconds.isFinite else { return }
        lock.withLock {
            videoAt = seconds
            videoRaw = raw
        }
    }

    /// A packet of an audio stream, `raw` on the source's clock. One of the old program that trails the picture across
    /// a step reads nearer to the old clock and counts there.
    func audio(_ stream: Int32, raw: Double) {
        lock.withLock {
            guard !videoAt.isNaN else { return }
            var index = programs.count - 1
            if index > 0, raw.isFinite, Self.onOneClock(raw - videoRaw) > programs[index].clockStep / 2 { index -= 1 }
            var entry = programs[index].streams[stream] ?? Stream(runStart: videoAt, lastAt: videoAt)
            if videoAt - entry.lastAt > Self.steadyGapSeconds { entry.runStart = videoAt }
            entry.lastAt = videoAt
            let ahead = (raw - videoRaw).remainder(dividingBy: Self.wrapSeconds)
            if abs(ahead) < LiveTimelineFold.thresholdSeconds { entry.soundAt = max(entry.soundAt, videoAt + ahead) }
            if entry.steadyFrom == nil, videoAt - entry.runStart >= Self.steadySeconds { entry.steadyFrom = entry.runStart }
            programs[index].streams[stream] = entry
        }
    }

    /// Whether `stream` is in the program at `index`, and from where. Called with the lock held.
    private func status(of stream: Int32, in index: Int) -> Status {
        let program = programs[index], isLast = index == programs.count - 1
        guard let entry = program.streams[stream] else {
            return isLast && videoAt - program.start < Self.silenceSeconds ? .open : .absent
        }
        if let from = entry.steadyFrom { return .present(from: from) }
        // A run that began in time: still growing, or cut short by the next program.
        let end = isLast ? videoAt : programs[index + 1].start
        if entry.runStart - program.start < Self.silenceSeconds, end - entry.lastAt <= Self.steadyGapSeconds {
            return isLast ? .open : .present(from: entry.runStart)
        }
        return isLast && videoAt - program.start < Self.silenceSeconds ? .open : .absent
    }

    /// What belongs at `position`. `onAxis` puts a time of the session's timeline on the axis of `position`.
    /// The chosen stream is left `lead` before its sound ends.
    func answer(chosen: Int32, at position: Double, lead: Double = 0, onAxis: (Double) -> Double) -> Answer {
        lock.withLock {
            var current = 0
            var hasDelivered = false
            // Where the sound of the chosen stream ends in the program before, infinite when it had none.
            var endsAt = Double.infinity
            for index in programs.indices {
                let program = programs[index]
                if index > 0, hasDelivered {
                    var start = onAxis(program.start)
                    switch status(of: chosen, in: index) {
                    case .present(let from) where from - program.start < Self.silenceSeconds: break
                    case .open: break
                    default: start = onAxis(min(program.start, endsAt)) - lead
                    }
                    if start <= position { current = index }
                }
                if let entry = program.streams[chosen] {
                    hasDelivered = true
                    endsAt = entry.soundAt.isFinite ? entry.soundAt : entry.lastAt
                } else {
                    endsAt = .infinity
                }
            }
            guard current > 0 else { return .chosen }
            switch status(of: chosen, in: current) {
            case .open: return .unknown
            case .present(let from) where from - programs[current].start < Self.silenceSeconds || onAxis(from) <= position:
                return .chosen
            default: break
            }
            let others = programs[current].streams.filter { $0.key != chosen && $0.value.steadyFrom != nil }.keys.sorted()
            return others.isEmpty ? .unknown : .standIn(streams: others, program: programs[current].number)
        }
    }
}
