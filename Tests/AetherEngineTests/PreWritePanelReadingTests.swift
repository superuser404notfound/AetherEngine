import Testing
@testable import AetherEngine

// What the play gate of a rate-only criteria write does with the panel reading taken before that write:
// the write waits a moment for the reading (AE#1522), and a multiple of the requested rate that the panel held
// before the write needs no dwell after it (AE#1523).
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

    // MARK: - AE#1523: a multiple held since before the write

    private let doubled = DisplayCriteriaController.PanelRateRelation.multiple(panelRate: 59.944, factor: 2)

    private func record(_ relation: DisplayCriteriaController.PanelRateRelation, switchInFlight: Bool = false,
                        rangeWasSDR: Bool = true) -> DisplayCriteriaController.PreWriteRecord {
        .init(armGeneration: 1, relation: relation, switchInFlight: switchInFlight, writtenAtNanos: 0,
              rangeWasSDR: rangeWasSDR)
    }

    /// Whether the gate opens on its first reading of 59.94 Hz for a 29.97 fps title.
    private func opensAtOnce(after record: DisplayCriteriaController.PreWriteRecord?) -> Bool {
        DisplayCriteriaController.rateOnlySwitchIsSettled(
            attribution: .engineRateOnly, relation: doubled, heldForMs: 0, preWrite: record?.relation,
            heldSinceBeforeWrite: DisplayCriteriaController.multipleHeldSinceBeforeWrite(
                relation: doubled, record: record))
    }

    @Test("AE#1523 29.97 fps on a panel that ran 59.94 Hz SDR before the write opens on the first reading")
    func multipleFromBeforeTheWriteNeedsNoDwell() {
        // The per-tick figure moves in the fourth decimal, so the two readings are never equal.
        #expect(opensAtOnce(after: record(.multiple(panelRate: 59.9401, factor: 2))))
    }

    @Test("AE#1523 the dwell stays where the reading before the write does not vouch for the panel")
    func dwellStaysWithoutThatEvidence() {
        #expect(!opensAtOnce(after: nil))
        #expect(!opensAtOnce(after: record(.unmeasured)))
        #expect(!opensAtOnce(after: record(.multiple(panelRate: 119.88, factor: 4))))
        // The reset of the title before is still switching back, and its rate is the reading.
        #expect(!opensAtOnce(after: record(doubled, switchInFlight: true)))
        // From an HDR home screen the write is a real switch, at the same rate.
        #expect(!opensAtOnce(after: record(doubled, rangeWasSDR: false)))
        #expect(DisplayCriteriaController.rateOnlySwitchIsSettled(
            attribution: .engineRateOnly, relation: doubled,
            heldForMs: DisplayCriteriaController.panelMultipleDwellMs, preWrite: doubled))
    }

    @Test("AE#1523 an HDR write is never settled by a held rate")
    func hdrWriteKeepsWaiting() {
        #expect(!DisplayCriteriaController.rateOnlySwitchIsSettled(
            attribution: .engineHDR, relation: doubled, heldForMs: 0, preWrite: doubled, heldSinceBeforeWrite: true))
    }

    @Test("AE#1523 only a panel without any sign of HDR counts as SDR before the write",
          arguments: [(false, false, false, true), (true, false, false, false),
                      (false, true, false, false), (false, false, true, false)])
    func rangeBeforeTheWrite(headroom: Bool, proven: Bool, lastWasHDR: Bool, sdr: Bool) {
        #expect(DisplayCriteriaController.rangeBeforeWriteWasSDR(
            headroomAboveOne: headroom, panelProvenToEngageHDR: proven, lastAppliedWasHDR: lastWasHDR) == sdr)
    }
}
