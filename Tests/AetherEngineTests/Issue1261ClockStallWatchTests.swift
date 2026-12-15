import Testing
import Foundation
@testable import AetherEngine

/// AE#1261: a live resume over AirPlay left the synchronizer at rate 1.00 and 10779.72 s for six seconds
/// with 4 s of audio queued. The watch stops such a clock, waits, and starts it again where it stands.
@Suite("AE#1261 clock stall watch", .timeLimit(.minutes(3)))
struct Issue1261ClockStallWatchTests {

    /// Feeds one reading every 0.1 s, the pump's pace while video waits, and returns every non-idle action.
    private func run(_ watch: inout RendererClockStallWatch, from start: Double, seconds: Double,
                     clock: (Double) -> Double, rate: (Double) -> Float = { _ in 1 },
                     lead: Double = 4, eligible: Bool = true) -> [(Double, RendererClockStallWatch.Action)] {
        var out: [(Double, RendererClockStallWatch.Action)] = []
        for i in 0..<Int((seconds * 10).rounded()) {
            let t = start + Double(i) / 10
            let a = watch.observe(clockSeconds: clock(t), rate: rate(t), leadSeconds: lead,
                                  eligible: eligible, now: t)
            if a != .none { out.append((t, a)) }
        }
        return out
    }

    @Test("the reported stall parks after three seconds and restarts half a second later")
    func reportedStallRestarts() throws {
        var w = RendererClockStallWatch()
        let actions = run(&w, from: 0, seconds: 3.1, clock: { _ in 10779.72 })
        let park = try #require(actions.first)
        #expect(actions.count == 1)
        #expect(park.1 == .park)
        #expect(abs(park.0 - 3) < 0.15)
        let next = run(&w, from: 4, seconds: 1, clock: { _ in 10779.72 }, rate: { _ in 0 })
        #expect(next.map(\.1) == [.restart(attempt: 1)])
    }

    @Test("a running clock is never touched")
    func runningClockIdle() {
        var w = RendererClockStallWatch()
        #expect(run(&w, from: 0, seconds: 60, clock: { 100 + $0 }).isEmpty)
    }

    /// An AirPlay route reports 2 s of output latency; a start that takes that long is not a stall.
    @Test("a start that holds for the route latency is not a stall")
    func latencyIsNotStall() {
        var w = RendererClockStallWatch()
        #expect(run(&w, from: 0, seconds: 10, clock: { max(50, 50 + $0 - 2.5) }).isEmpty)
    }

    @Test("a stopped clock, a rebuffer hold or an empty queue is left alone")
    func notOurs() {
        var w = RendererClockStallWatch()
        #expect(run(&w, from: 0, seconds: 10, clock: { _ in 5 }, rate: { _ in 0 }).isEmpty)
        #expect(run(&w, from: 10, seconds: 10, clock: { _ in 5 }, eligible: false).isEmpty)
        #expect(run(&w, from: 20, seconds: 10, clock: { _ in 5 }, lead: 0.2).isEmpty)
    }

    /// A host play that lands while the watch has the clock parked owns the start.
    @Test("a clock someone else started during the park gets no second start")
    func noDoubleStart() {
        var w = RendererClockStallWatch()
        let first = run(&w, from: 0, seconds: 3.1, clock: { _ in 7 })
        #expect(first.map(\.1) == [.park])
        let after = run(&w, from: 3.1, seconds: 1, clock: { _ in 7 }, rate: { _ in 1 })
        #expect(!after.contains { if case .restart = $0.1 { return true } else { return false } })
    }

    @Test("a clock that never moves gets three restarts and one give-up line")
    func givesUp() {
        var w = RendererClockStallWatch()
        var parkedUntil = -1.0
        var actions: [RendererClockStallWatch.Action] = []
        for i in 0..<400 {
            let t = Double(i) / 10
            let rate: Float = t < parkedUntil ? 0 : 1
            let a = w.observe(clockSeconds: 9, rate: rate, leadSeconds: 4, eligible: true, now: t)
            if a == .park { parkedUntil = t + RendererClockStallWatch.parkSeconds + 0.15 }
            if a != .none { actions.append(a) }
        }
        #expect(actions == [.park, .restart(attempt: 1), .park, .restart(attempt: 2),
                            .park, .restart(attempt: 3), .gaveUp])
    }

    @Test("a clock that moves after a restart starts a fresh count")
    func movementResets() {
        var w = RendererClockStallWatch()
        _ = run(&w, from: 0, seconds: 3.1, clock: { _ in 7 })
        _ = run(&w, from: 3.1, seconds: 0.6, clock: { _ in 7 }, rate: { _ in 0 })
        #expect(run(&w, from: 3.7, seconds: 20, clock: { 7 + $0 - 3.7 }).isEmpty)
        let again = run(&w, from: 23.7, seconds: 3.5, clock: { _ in 30 })
        #expect(again.map(\.1) == [.park])
    }
}
