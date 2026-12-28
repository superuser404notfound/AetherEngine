import Foundation
import Testing
@testable import AetherEngine

/// AE#1496: a source that is down used up every revive within 20 to 80 ms.
@Suite("Revives while the source sends nothing (AE#1496)")
struct BarrenReviveBudgetTests {

    private func at(_ seconds: Double) -> DispatchTime {
        DispatchTime(uptimeNanoseconds: 1_000_000_000_000 + UInt64(seconds * 1_000_000_000))
    }

    @Test("deaths without a new byte wait longer each time, and end after the budget", .timeLimit(.minutes(3)))
    func barrenDeathsArePaced() {
        var gate = BarrenReviveBudget(budgetSeconds: 60)
        #expect(gate.noteDeath(sourceBytes: 5_000, now: at(0)) == .ordinary)
        #expect(gate.noteDeath(sourceBytes: 5_000, now: at(0)) == .wait(2))
        #expect(gate.noteDeath(sourceBytes: 5_000, now: at(2)) == .wait(4))
        #expect(gate.noteDeath(sourceBytes: 5_000, now: at(6)) == .wait(8))
        #expect(gate.noteDeath(sourceBytes: 5_000, now: at(14)) == .wait(15))
        #expect(gate.noteDeath(sourceBytes: 5_000, now: at(29)) == .wait(15))
        #expect(gate.noteDeath(sourceBytes: 5_000, now: at(44)) == .wait(15))
        #expect(gate.noteDeath(sourceBytes: 5_000, now: at(59)) == .wait(1), "never past the budget")
        #expect(gate.noteDeath(sourceBytes: 5_000, now: at(60)) == .spent)
    }

    @Test("new bytes start over, a whole ladder in between does not", .timeLimit(.minutes(3)))
    func onlyBytesStartOver() {
        var gate = BarrenReviveBudget(budgetSeconds: 60)
        _ = gate.noteDeath(sourceBytes: 5_000, now: at(0))
        #expect(gate.noteDeath(sourceBytes: 5_000, now: at(0)) == .wait(2))
        #expect(gate.noteDeath(sourceBytes: 5_001, now: at(300)) == .ordinary)
        #expect(gate.noteDeath(sourceBytes: 5_001, now: at(300)) == .wait(2))
        #expect(gate.noteDeath(sourceBytes: 5_001, now: at(450)) == .spent)
    }

    @Test("a source that does not count its bytes keeps the ordinary budget", .timeLimit(.minutes(3)))
    func uncountedSource() {
        var gate = BarrenReviveBudget()
        for second in 0..<4 { #expect(gate.noteDeath(sourceBytes: 0, now: at(Double(second))) == .ordinary) }
        #expect(gate.attempts == 0)
    }
}
