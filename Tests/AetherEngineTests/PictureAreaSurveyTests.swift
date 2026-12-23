import CoreGraphics
import Foundation
import Testing
@testable import AetherEngine

/// A still source that answers by time, optionally after a delay, and records every ask.
private actor TimedStills: StillSource {
    var asked: [Double] = []
    private let delay: Duration
    private let frameAt: @Sendable (Double) -> CGImage?

    init(delay: Duration = .zero, frameAt: @escaping @Sendable (Double) -> CGImage?) {
        self.delay = delay
        self.frameAt = frameAt
    }

    func thumbnailOutcome(at seconds: Double, maxWidth: Int) async -> StillOutcome {
        asked.append(seconds)
        if delay > .zero {
            // The survey cancels a request it abandoned; a real extractor answers that with .yielded.
            do { try await Task.sleep(for: delay) } catch { return .yielded }
        }
        guard let image = frameAt(seconds) else { return .unavailable }
        return .image(image)
    }
}

/// A deadline that passes only when the test says so. A survey that is not about its budget never
/// races a wall clock, which a starved CI runner loses (six main runs on 2026-12-19).
private final class ManualDeadline: SurveyDeadline, @unchecked Sendable {
    private let lock = NSLock()
    private var passed = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    var hasPassed: Bool { lock.withLock { passed } }

    func pass() {
        let resumed = lock.withLock {
            passed = true
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        resumed.forEach { $0.resume() }
    }

    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now = lock.withLock {
                    if passed || Task.isCancelled { return true }
                    waiters[id] = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { waiters.removeValue(forKey: id) }?.resume()
        }
    }
}

/// A source whose requests block until released and ignore cancellation, the way a decode stuck on a
/// network read does. One request at a time, as the survey asks; `firstAsked` yields once one started.
private final class StuckStills: StillSource, @unchecked Sendable {
    private let lock = NSLock()
    private var release: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var answered = false
    let firstAsked: AsyncStream<Void>
    private let asked: AsyncStream<Void>.Continuation
    private var count = 0

    init() {
        (firstAsked, asked) = AsyncStream.makeStream(of: Void.self)
    }

    var askedCount: Int { lock.withLock { count } }
    var hasAnswered: Bool { lock.withLock { answered } }

    func thumbnailOutcome(at seconds: Double, maxWidth: Int) async -> StillOutcome {
        lock.withLock { count += 1 }
        asked.yield()
        await withCheckedContinuation { continuation in
            let now = lock.withLock {
                if released { return true }
                release = continuation
                return false
            }
            if now { continuation.resume() }
        }
        lock.withLock { answered = true }
        return .image(scope)
    }

    func unblock() {
        let waiting = lock.withLock {
            released = true
            defer { release = nil }
            return release
        }
        waiting?.resume()
    }
}

private let band = SyntheticFrame.centred(ratio: 2.39)
private let scope = SyntheticFrame.make(picture: band)
private let fullPicture = SyntheticFrame.make(picture: CGRect(x: 0, y: 0, width: 1, height: 1))
/// No picture region at all: every pixel is 0.
private let nothing = CGRect(x: 0, y: 0, width: 0, height: 0)
private let black = SyntheticFrame.make(picture: nothing)
/// White credits on black inside the band: dark, lit only where the band is.
private let credits = SyntheticFrame.make(picture: nothing,
                                          extra: [(CGRect(x: 0.35, y: 0.45, width: 0.3, height: 0.08), 0.95)])

@Suite("Picture area survey")
struct PictureAreaSurveyTests {
    private let runtime = 7200.0

    @Test("a letterboxed film settles on its band (AE#1260)", .timeLimit(.minutes(3)))
    func settlesOnBand() async throws {
        let stills = TimedStills { _ in scope }
        let result = await PictureAreaSurvey.run(source: stills, duration: runtime, deadline: ManualDeadline())
        let area = try #require(result.area)
        // As measured, never snapped: a declared box keeps every line the frames showed.
        #expect(area.snappedRatio == nil)
        #expect(abs(area.rect.minY - band.minY) < 0.01 && abs(area.rect.maxY - band.maxY) < 0.01)
        #expect(await stills.asked.count == PictureAreaSurvey.maximumSamples + PictureAreaSurvey.edgeShares.count)
    }

    @Test("any prefix of the sample order is spread over the film (AE#1260)", .timeLimit(.minutes(3)))
    func sampleOrderIsSpread() {
        let shares = PictureAreaSurvey.sampleTimes(duration: 1).prefix(PictureAreaSurvey.minimumSamples)
        #expect(PictureAreaSurvey.largestGap(Array(shares)) < PictureAreaSurvey.maximumEvidenceGap)
        let all = PictureAreaSurvey.sampleTimes(duration: 1)
        #expect(Set(all).count == all.count)
        #expect(all.allSatisfy { PictureAreaSurvey.span.contains($0) })
        // A full pass is even: no gap is twice another, as 24 samples left them.
        let width = PictureAreaSurvey.span.upperBound - PictureAreaSurvey.span.lowerBound
        #expect(abs(PictureAreaSurvey.largestGap(all) - width / 32) < 1e-9)
        let beforeEdges = Array(all.prefix(PictureAreaSurvey.samplesBeforeEdges))
        #expect(abs(PictureAreaSurvey.largestGap(beforeEdges) - width / 16) < 1e-9)
        #expect(PictureAreaSurvey.edgeShares.allSatisfy { !PictureAreaSurvey.span.contains($0) })
    }

    @Test("a wider passage only in the opening or the ending widens the area (AE#1260)", .timeLimit(.minutes(3)))
    func edgesWiden() async throws {
        for wide in [0.0...0.05, 0.95...1.0] {
            let stills = TimedStills { t in wide.contains(t / 7200) ? fullPicture : scope }
            let area = try #require(await PictureAreaSurvey.run(source: stills, duration: runtime,
                                                               deadline: ManualDeadline()).area)
            #expect(area.isFullFrame)
        }
    }

    @Test("on a short title the edge samples stay off logos and end cards (AE#1260)", .timeLimit(.minutes(3)))
    func shortTitleSkipsEdges() async throws {
        let episode = 1500.0
        // Full-frame cards in the first and last minute of a letterboxed episode.
        let stills = TimedStills { t in t < 60 || t > 1440 ? fullPicture : scope }
        let area = try #require(await PictureAreaSurvey.run(source: stills, duration: episode,
                                                           deadline: ManualDeadline()).area)
        #expect(!area.isFullFrame)
        #expect(await stills.asked.count == PictureAreaSurvey.maximumSamples)
        #expect(PictureAreaSurvey.plan(duration: 7200).count(where: \.widensOnly) == PictureAreaSurvey.edgeShares.count)
    }

    @Test("edge samples never count toward settling (AE#1260)", .timeLimit(.minutes(3)))
    func edgesDoNotSettle() {
        let reading = PictureAreaEvidence.defines(PictureAreaReading(rect: band))
        let edges = PictureAreaSurvey.edgeShares.map {
            PictureAreaSurvey.Sample(seconds: $0 * runtime, evidence: reading, widensOnly: true)
        }
        let inside = PictureAreaSurvey.sampleTimes(duration: runtime).map {
            PictureAreaSurvey.Sample(seconds: $0, evidence: reading)
        }
        #expect(PictureAreaSurvey.decide(edges, duration: runtime) == .unsettled)
        let oneShort = Array(inside.prefix(PictureAreaSurvey.minimumSamples - 1))
        #expect(PictureAreaSurvey.decide(oneShort + edges, duration: runtime) == .unsettled)
        #expect(PictureAreaSurvey.decide(Array(inside.prefix(PictureAreaSurvey.minimumSamples)),
                                         duration: runtime).area != nil)
        // Black edges say nothing and take nothing away.
        let blackEdges = PictureAreaSurvey.edgeShares.map {
            PictureAreaSurvey.Sample(seconds: $0 * runtime, evidence: .black, widensOnly: true)
        }
        #expect(PictureAreaSurvey.decide(inside + blackEdges, duration: runtime).area != nil)
    }

    @Test("a long stretch of white-on-black credits agrees instead of leaving a hole (AE#1260)",
          .timeLimit(.minutes(3)))
    func darkStretchAgrees() async throws {
        // The last 40 % of the film is credits on black.
        let stills = TimedStills { t in t > 0.6 * 7200 ? credits : scope }
        let result = await PictureAreaSurvey.run(source: stills, duration: runtime, deadline: ManualDeadline())
        let area = try #require(result.area)
        #expect(!area.isFullFrame)
        #expect(abs(area.rect.minY - band.minY) < 0.01)
    }

    @Test("the same stretch fully black leaves a hole and does not settle (AE#1260)", .timeLimit(.minutes(3)))
    func blackStretchIsUnsettled() async {
        let stills = TimedStills { t in t > 0.6 * 7200 ? black : scope }
        #expect(await PictureAreaSurvey.run(source: stills, duration: runtime, deadline: ManualDeadline()) == .unsettled)
    }

    @Test("a sampled wider passage widens the area, a dark one too (AE#1260)", .timeLimit(.minutes(3)))
    func widerPassageWidens() async throws {
        let half = PictureAreaSurvey.sampleTimes(duration: runtime)[0]
        let stills = TimedStills { t in abs(t - half) < 1 ? fullPicture : scope }
        let area = try #require(await PictureAreaSurvey.run(source: stills, duration: runtime,
                                                           deadline: ManualDeadline()).area)
        #expect(area.isFullFrame)

        let darkWide = SyntheticFrame.make(picture: nothing,
                                           extra: [(CGRect(x: 0.4, y: 0.02, width: 0.2, height: 0.05), 0.9)])
        let darkStills = TimedStills { t in abs(t - half) < 1 ? darkWide : scope }
        let widened = try #require(await PictureAreaSurvey.run(source: darkStills, duration: runtime,
                                                              deadline: ManualDeadline()).area)
        #expect(widened.rect.minY < band.minY - 0.05)
    }

    @Test("too few bright frames do not settle, however many dark ones agree (AE#1260)", .timeLimit(.minutes(3)))
    func darkFilmIsUnsettled() async {
        let times = PictureAreaSurvey.sampleTimes(duration: runtime)
        let bright = Set(times.prefix(PictureAreaSurvey.minimumDefiningFrames - 1).map { Int($0) })
        let stills = TimedStills { t in bright.contains(Int(t)) ? scope : credits }
        #expect(await PictureAreaSurvey.run(source: stills, duration: runtime, deadline: ManualDeadline()) == .unsettled)
    }

    @Test("the budget ends the survey on time and too few samples do not settle (AE#1260)",
          .timeLimit(.minutes(3)))
    func budgetBoundsTheSurvey() async {
        let stills = TimedStills(delay: .milliseconds(500)) { _ in scope }
        let result = await PictureAreaSurvey.run(source: stills, duration: runtime, budget: .seconds(2))
        #expect(result == .unsettled)
        // Twelve answers would need six seconds. Parallel suites can stretch the timers, not this count.
        #expect(await stills.asked.count < PictureAreaSurvey.minimumSamples)
    }

    @Test("a still stuck past the deadline is abandoned, not awaited (AE#1260)", .timeLimit(.minutes(3)))
    func stuckStillIsAbandoned() async {
        let stills = StuckStills()
        defer { stills.unblock() }
        let deadline = ManualDeadline()
        let survey = Task { await PictureAreaSurvey.run(source: stills, duration: runtime, deadline: deadline) }
        for await _ in stills.firstAsked { break }
        deadline.pass()
        // A survey that awaited the stuck still would never return; the time limit is the only bound,
        // and its cancellation frees the still so a regression fails instead of hanging the job.
        let result = await withTaskCancellationHandler {
            await survey.value
        } onCancel: {
            survey.cancel()
            stills.unblock()
        }
        #expect(result == .unsettled)
        #expect(!stills.hasAnswered)
        #expect(stills.askedCount == 1)
    }

    @Test("failed stills are not evidence (AE#1260)", .timeLimit(.minutes(3)))
    func failedStillsAreNotEvidence() async {
        let stills = TimedStills { t in t > 0.5 * 7200 ? nil : scope }
        #expect(await PictureAreaSurvey.run(source: stills, duration: runtime, deadline: ManualDeadline()) == .unsettled)
    }

    @Test("a film without bars settles on the full frame and stops there (AE#1260)", .timeLimit(.minutes(3)))
    func fullFrameSettles() async throws {
        let stills = TimedStills { _ in fullPicture }
        let area = try #require(await PictureAreaSurvey.run(source: stills, duration: runtime,
                                                           deadline: ManualDeadline()).area)
        #expect(area.isFullFrame)
        #expect(await stills.asked.count == 1)
    }
}
