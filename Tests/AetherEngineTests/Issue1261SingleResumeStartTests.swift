import Testing
import Foundation
@testable import AetherEngine

/// AE#1261: an edge rebuffer whose source hands its backlog over at once starts the clock once, through
/// the catch-up's seek, instead of starting it at the resume and jumping it a moment later. On a Belkin
/// Soundform 2 over AirPlay the two moves inside one receiver restart left the speaker silent.
@Suite("AE#1261 single resume start", .timeLimit(.minutes(3)))
struct Issue1261SingleResumeStartTests {

    /// Jos's log: a continuous MPEG-TS source resumed with 6.52 s ahead of a 6 s catch-up span.
    @Test("the reported resume holds its clock for the catch-up")
    func reportedResumeHolds() {
        let span = SoftwareLiveHoldback.continuous.resumeCatchUpSpanSeconds
        #expect(span == 6)
        #expect(SoftwareLiveResumeStart.holdsForCatchUp(
            bufferedAheadSeconds: 6.52, catchUpSpanSeconds: span, sourceEnded: false))
    }

    /// The common resume: the source skipped what it missed, the backlog is short, nothing jumps
    /// afterwards, and the clock starts at the resume as it always did.
    @Test("an ordinary resume starts the clock at once", arguments: [0.0, 2.5, 5.99])
    func ordinaryResumeStarts(ahead: Double) {
        #expect(!SoftwareLiveResumeStart.holdsForCatchUp(
            bufferedAheadSeconds: ahead,
            catchUpSpanSeconds: SoftwareLiveHoldback.continuous.resumeCatchUpSpanSeconds,
            sourceEnded: false))
    }

    /// A segmented source's own resume never reaches the catch-up span, so it never holds either.
    @Test("a segmented source's ordinary resume never holds", arguments: [2.0, 6.0, 10.0])
    func segmentedResumeStarts(unit: Double) throws {
        let h = SoftwareLiveHoldback(deliveryUnitSeconds: unit, edgeCushionSeconds: nil)
        let deepest = try #require(h.resumeCushionSeconds) + unit
        #expect(!SoftwareLiveResumeStart.holdsForCatchUp(
            bufferedAheadSeconds: deepest, catchUpSpanSeconds: h.resumeCatchUpSpanSeconds, sourceEnded: false))
    }

    @Test("an ended source drains instead of holding, and unreadable spans never hold")
    func endedOrUnreadableNeverHolds() {
        #expect(!SoftwareLiveResumeStart.holdsForCatchUp(
            bufferedAheadSeconds: 30, catchUpSpanSeconds: 6, sourceEnded: true))
        #expect(!SoftwareLiveResumeStart.holdsForCatchUp(
            bufferedAheadSeconds: .nan, catchUpSpanSeconds: 6, sourceEnded: false))
        #expect(!SoftwareLiveResumeStart.holdsForCatchUp(
            bufferedAheadSeconds: .infinity, catchUpSpanSeconds: 6, sourceEnded: false))
    }

    /// A held clock stands still, so the backlog only grows: the placement the hold waits for always
    /// decides `.place`, past the span, within its settle limit.
    @Test("a held resume's placement always places past the span")
    func heldPlacementAlwaysPlaces() throws {
        let clock = 55_194.32
        let span = SoftwareLiveHoldback.continuous.resumeCatchUpSpanSeconds
        var policy = SoftwareLiveJoinPolicy()
        var decision: SoftwareLiveJoinPolicy.Decision?
        var now: TimeInterval = 0
        while decision == nil, now <= 3 {
            decision = policy.observe(firstPts: clock, newestPts: clock + 6.52 + now, at: now)
            now += 0.05
        }
        guard case .place(let target)? = decision else {
            Issue.record("expected a placement, got \(String(describing: decision))")
            return
        }
        #expect(now <= SoftwareLiveJoinPolicy.maximumSettleSeconds + 0.1)
        #expect(target - clock >= span - SoftwareLiveJoinPolicy.leadSeconds)
        #expect(now < SoftwareLiveResumeStart.maximumHoldSeconds)
    }

    @Test("a hold whose catch-up never came ends on its own")
    func holdExpires() {
        let limit = SoftwareLiveResumeStart.maximumHoldSeconds
        #expect(!SoftwareLiveResumeStart.holdExpired(heldSince: 100, now: 100 + limit - 0.01))
        #expect(SoftwareLiveResumeStart.holdExpired(heldSince: 100, now: 100 + limit))
    }
}
