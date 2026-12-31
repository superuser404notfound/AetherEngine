import Testing
@testable import AetherEngine

// What the play gate of a rate-only criteria write does with the panel reading taken before that write:
// the write waits a moment for the reading (AE#1522).
@Suite("The panel reading before a rate-only criteria write", .timeLimit(.minutes(3)))
@MainActor
struct PreWritePanelReadingTests {

    // MARK: - AE#1522: the write waits for the first tick

    @Test("AE#1522 a reading that is there already costs no wait")
    func readingPresentDoesNotWait() async {
        var looks = 0
        let arrived = await DisplayCriteriaController.awaitReading(
            budgetMs: DisplayCriteriaController.preWriteReadingWaitMs, isCurrent: { true },
            hasReading: { looks += 1; return true })
        #expect(arrived)
        #expect(looks == 1)
    }

    @Test("AE#1522 a tick that lands during the wait ends it")
    func readingThatArrivesEndsTheWait() async {
        var looks = 0
        let arrived = await DisplayCriteriaController.awaitReading(
            budgetMs: .max, isCurrent: { true }, hasReading: { looks += 1; return looks == 4 })
        #expect(arrived)
        #expect(looks == 4)
    }

    @Test("AE#1522 a panel that never ticks is written to when the budget is spent")
    func silentPanelEndsAtTheBudget() async {
        let arrived = await DisplayCriteriaController.awaitReading(
            budgetMs: DisplayCriteriaController.preWriteReadingWaitMs, isCurrent: { true },
            hasReading: { false })
        #expect(!arrived)
    }

    @Test("AE#1522 a superseded load stops waiting")
    func supersededLoadStopsWaiting() async {
        var polls = 0
        let arrived = await DisplayCriteriaController.awaitReading(
            budgetMs: .max, isCurrent: { polls += 1; return polls < 3 }, hasReading: { false })
        #expect(!arrived)
        #expect(polls == 3)
    }

    @Test("AE#1522 the write of a title at the same rate reads as unchanged, so it needs no reading")
    func sameRateNeedsNoReading() {
        func outcome(_ rate: Double?) -> DisplayCriteriaController.ApplyResult {
            let last = DisplayCriteriaController.criteriaSignature(
                format: .sdr, frameRate: 25, codecTag: nil, omitColorExtensions: false)
            return DisplayCriteriaController.applyOutcome(
                didApply: true, last: last, target: DisplayCriteriaController.criteriaSignature(
                    format: .sdr, frameRate: rate, codecTag: nil, omitColorExtensions: false))
        }
        #expect(outcome(25) == .unchanged)
        #expect(outcome(29.97) == .applied)
        #expect(outcome(nil) == .applied)
    }
}
