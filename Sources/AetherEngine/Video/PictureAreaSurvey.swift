import CoreGraphics
import Foundation

/// What a `PictureAreaSurvey` found (AE#1260).
public enum PictureAreaDetection: Sendable, Equatable, Codable {
    /// The samples agree on this area. A full-frame area means there are no bars to declare.
    case settled(PictureArea)
    /// Too little agreeing evidence within the budget. Nothing is declared.
    case unsettled

    /// The settled area, or nil.
    public var area: PictureArea? {
        if case .settled(let area) = self { return area }
        return nil
    }
}

/// A bounded pass over keyframe stills that decides, before playback starts, whether a picture area is
/// safe to declare as a clean aperture (AE#1260, `LoadOptions.declaresDetectedPictureArea`).
///
/// Stricter than `PictureAreaScanner`, because a declared box cannot grow during the session: a wider
/// passage it misses stays cropped even when the viewer never zooms. So it gives up rather than guess.
/// It settles only when enough samples answered, enough of them were bright enough to define edges, and
/// no stretch of the film between samples went without evidence. Dark frames count as evidence through
/// `PictureAreaEvidence.lit`: they can agree with the bright frames' area or widen it, never define it.
///
/// It measures at up to `analysisWidth`, not the scanner's 480: at a quarter of 1080 lines the scaler
/// blurs one analysis row of picture into the bar, and a declared box would keep those four lines of
/// black. For the same reason the area is not snapped to a cinema ratio; 1920x816 is 2.353:1, and a snap
/// to 2.35 would cost a line on each side and then two more to the even rounding.
///
/// Samples are taken in an order that stays spread over the film whatever number of them fits the
/// budget (a van der Corput sequence over `span`), so a slow source gets fewer samples, not a cluster.
/// A passage shorter than the spacing between samples can still be missed; that is the remaining risk.
///
/// A few samples outside `span` (`edgeShares`) can widen the area but never help it settle. The survey
/// ends early once the area is the full frame, because a union never shrinks again.
public enum PictureAreaSurvey {
    /// The share of the runtime whose samples decide; the first and last minutes are usually logos and credits.
    public static let span: ClosedRange<Double> = 0.05...0.95
    /// The most samples taken inside `span`. One less than a power of two, so a full pass is evenly
    /// spaced: 31 samples are 1/32 of `span` apart, where 24 left gaps of 1/16 (found by hp561).
    public static let maximumSamples = 31
    /// Shares of the runtime outside `span` that are sampled too. They only widen the area: a film can
    /// open on a wider passage, but a logo or a credit card is no evidence that it has bars. The first
    /// and last 2 % stay out, since a full-frame distributor logo there would cost the film its box.
    public static let edgeShares: [Double] = [0.02, 0.98, 0.035, 0.965]
    /// `edgeShares` samples closer than this to either end are dropped. Logos and end cards last about as
    /// long on an episode as on a film, so on a short title a share alone lands on them.
    public static let minimumEdgeSeconds: Double = 120
    /// The samples inside `span` taken before `edgeShares`: an even pass at 1/16 of `span`.
    static let samplesBeforeEdges = 15
    /// Fewer answered samples than this never settle.
    public static let minimumSamples = 12
    /// Fewer frames that define edges than this never settle, however many dark frames agree.
    public static let minimumDefiningFrames = 6
    /// The longest stretch, as a share of the runtime, allowed between two samples that gave evidence
    /// (or between one and the edge of `span`). Black frames and failed decodes are not evidence.
    public static let maximumEvidenceGap = 0.15
    /// Stills are asked for and measured at most this wide: line-exact for 1080p, two lines for UHD.
    public static let analysisWidth = 1920

    /// One answered sample: its time and what its still showed (nil when no still came back).
    /// `widensOnly` marks a sample from `edgeShares`.
    struct Sample: Sendable {
        let seconds: Double
        let evidence: PictureAreaEvidence?
        var widensOnly = false
    }

    /// Samples `source` until `budget` runs out, every planned sample was taken or the area is the full
    /// frame, then decides.
    /// A sample still running at the deadline is abandoned, not awaited, so the call returns on time.
    public static func run(source: any StillSource, duration: Double, budget: Duration) async -> PictureAreaDetection {
        await run(source: source, duration: duration, deadline: WallClockDeadline(budget: budget))
    }

    /// `run(source:duration:budget:)` against any deadline. Tests end theirs by hand, so a starved CI
    /// runner cannot run a wall-clock budget out under a survey that is not about the budget.
    static func run(source: any StillSource, duration: Double, deadline: any SurveyDeadline) async -> PictureAreaDetection {
        guard duration.isFinite, duration > 0 else { return .unsettled }
        let clock = ContinuousClock()
        let started = clock.now
        var samples: [Sample] = []
        for (t, widensOnly) in plan(duration: duration) {
            if Task.isCancelled { break }
            guard let outcome = await outcome(of: source, at: t, before: deadline) else { break }
            switch outcome {
            case .yielded:
                continue
            case .unavailable:
                samples.append(Sample(seconds: t, evidence: nil, widensOnly: widensOnly))
            case .image(let image):
                samples.append(Sample(seconds: t,
                                      evidence: PictureAreaDetector.evidence(of: image, maxWidth: analysisWidth),
                                      widensOnly: widensOnly))
            }
            if union(of: samples)?.isFullFrame == true { break }
        }
        let result = decide(samples, duration: duration)
        log(result, samples: samples, elapsed: clock.now - started)
        return result
    }

    /// Every sample in the order it is taken: an even pass over `span`, the edges, then the rest.
    static func plan(duration: Double) -> [(seconds: Double, widensOnly: Bool)] {
        let inside = sampleTimes(duration: duration).map { (seconds: $0, widensOnly: false) }
        let edges = edgeShares.map { (seconds: duration * $0, widensOnly: true) }
            .filter { min($0.seconds, duration - $0.seconds) >= minimumEdgeSeconds }
        return Array(inside.prefix(samplesBeforeEdges)) + edges + Array(inside.dropFirst(samplesBeforeEdges))
    }

    /// The sample times inside `span` in the order they are taken.
    static func sampleTimes(duration: Double, count: Int = maximumSamples) -> [Double] {
        let lo = span.lowerBound, hi = span.upperBound
        return (1...count).map { duration * (lo + (hi - lo) * radicalInverse($0)) }
    }

    /// The decision on a set of answered samples. See the type's comment for the rule.
    static func decide(_ samples: [Sample], duration: Double) -> PictureAreaDetection {
        guard duration > 0, let area = union(of: samples) else { return .unsettled }
        // No further sample could change it, and it declares nothing.
        if area.isFullFrame { return .settled(area) }
        let deciding = samples.filter { !$0.widensOnly }
        var defining = 0
        var evidenceShares: [Double] = []
        for sample in deciding {
            switch sample.evidence {
            case .defines:
                defining += 1
                evidenceShares.append(sample.seconds / duration)
            case .lit:
                evidenceShares.append(sample.seconds / duration)
            case .black, nil:
                break
            }
        }
        guard deciding.count >= minimumSamples, defining >= minimumDefiningFrames,
              largestGap(evidenceShares) <= maximumEvidenceGap else { return .unsettled }
        return .settled(area)
    }

    /// Everything the samples showed as picture, or nil while no sample inside `span` defined edges.
    static func union(of samples: [Sample]) -> PictureArea? {
        var defining: [CGRect] = []
        var widening: [CGRect] = []
        for sample in samples {
            switch sample.evidence {
            case .defines(let reading):
                if sample.widensOnly { widening.append(reading.rect) } else { defining.append(reading.rect) }
            case .lit(let rect):
                widening.append(rect)
            case .black, nil:
                break
            }
        }
        // No display aspect: the union as measured, never snapped (see the type's comment).
        return PictureAreaDetector.combine(rects: defining, lit: widening, displayAspect: 0)
    }

    /// The longest stretch without evidence, edges of `span` included, as a share of the runtime.
    static func largestGap(_ shares: [Double]) -> Double {
        let points = [span.lowerBound] + shares.sorted() + [span.upperBound]
        return zip(points, points.dropFirst()).map { $1 - $0 }.max() ?? 1
    }

    /// Base-2 van der Corput: 1/2, 1/4, 3/4, 1/8, 5/8, ... Any prefix is spread over (0, 1).
    static func radicalInverse(_ n: Int) -> Double {
        var n = n, value = 0.0, unit = 0.5
        while n > 0 {
            if n & 1 == 1 { value += unit }
            n >>= 1
            unit /= 2
        }
        return value
    }

    /// The still at `t`, or nil when the deadline passed first (or the caller was cancelled). The
    /// request itself is cancelled and left to finish on its own; awaiting it would overrun the budget,
    /// because a decode blocked on the network does not stop until its read returns.
    private static func outcome(of source: any StillSource, at t: Double,
                                before deadline: any SurveyDeadline) async -> StillOutcome? {
        guard !deadline.hasPassed else { return nil }
        let first = FirstAnswer()
        let work = Task {
            first.give(await source.thumbnailOutcome(at: t, maxWidth: analysisWidth))
        }
        let timer = Task {
            await deadline.wait()
            first.give(nil)
        }
        let answer = await withTaskCancellationHandler {
            await first.wait()
        } onCancel: {
            first.give(nil)
        }
        work.cancel()
        timer.cancel()
        return answer
    }

    private static func log(_ result: PictureAreaDetection, samples: [Sample], elapsed: Duration) {
        var defining = 0, lit = 0, black = 0, failed = 0
        // Edge samples count apart, so the counts are the ones the thresholds were held against.
        let deciding = samples.filter { !$0.widensOnly }
        for sample in deciding {
            switch sample.evidence {
            case .defines: defining += 1
            case .lit: lit += 1
            case .black: black += 1
            case nil: failed += 1
            }
        }
        let verdict: String
        switch result {
        case .unsettled:
            verdict = "unsettled"
        case .settled(let area):
            let r = area.rect
            verdict = String(format: "settled rect=(%.4f,%.4f,%.4f,%.4f)", r.minX, r.minY, r.width, r.height)
                + (area.isFullFrame ? " full frame" : "")
        }
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        EngineLog.emit("[PictureArea] AE#1260 survey: samples=\(deciding.count) defining=\(defining) lit=\(lit) "
                       + "black=\(black) failed=\(failed) edges=\(samples.count - deciding.count) \(verdict) took=\(Int(ms))ms", category: .engine)
    }
}

/// When a survey's budget runs out. `wait()` returns at the deadline, or early when its task is cancelled.
protocol SurveyDeadline: Sendable {
    var hasPassed: Bool { get }
    func wait() async
}

/// The production deadline: `budget` from now on the continuous clock.
struct WallClockDeadline: SurveyDeadline {
    private let clock = ContinuousClock()
    private let instant: ContinuousClock.Instant

    init(budget: Duration) {
        instant = clock.now.advanced(by: budget)
    }

    var hasPassed: Bool { clock.now >= instant }

    func wait() async {
        try? await Task.sleep(until: instant, clock: clock)
    }
}

/// The first value given wins; later ones are dropped. Bridges the still request and the deadline
/// timer to one waiter.
private final class FirstAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var value: StillOutcome??
    private var waiter: CheckedContinuation<StillOutcome?, Never>?

    func give(_ answer: StillOutcome?) {
        lock.lock()
        guard value == nil else { lock.unlock(); return }
        value = .some(answer)
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: answer)
    }

    func wait() async -> StillOutcome? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let value {
                lock.unlock()
                continuation.resume(returning: value)
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }
}
