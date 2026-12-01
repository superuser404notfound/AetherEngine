import Foundation
import Testing
@testable import AetherEngine

/// A local proxy that reads its provider over one connection answers a detour block it already holds at
/// once, and anything else only behind the pump's own range. A 4K MP4 whose sparse `mov_text` track puts
/// a sample for time 0 at 51 MB opened 4 s late there (`detour=0(4005ms,1fetch)`), and the reconnect
/// after the budget served in 5 ms. `setSourceDetourBlockBudget(seconds:)` lets such a host cap the wait.
@Suite("Host cap on a detour block fetch")
struct DetourBlockBudgetTests {
    @Test("a host cap shortens the block budget and never lengthens it")
    func hostCapOnlyShortens() {
        #expect(AVIOReader.detourBlockBudget(chunkRequestTimeout: 35, cap: 4, host: nil) == 4)
        #expect(AVIOReader.detourBlockBudget(chunkRequestTimeout: 35, cap: 4, host: 0.3) == 0.3)
        #expect(AVIOReader.detourBlockBudget(chunkRequestTimeout: 35, cap: 4, host: 9) == 4)
        #expect(AVIOReader.detourBlockBudget(chunkRequestTimeout: 0.2, cap: 4, host: 0.3) == 0.2)
    }

    @Test("the tail prefetch budget is not the host's to shorten")
    func tailPrefetchKeepsItsBudget() {
        #expect(AVIOReader.effectiveDetourBudget(chunkRequestTimeout: 35) == 4)
    }

    @Test("a requested cap is held at the floor, and nil or a non-finite value means no cap")
    func requestedCapIsSanitised() {
        #expect(AVIOReader.hostDetourBlockBudget(requested: nil) == nil)
        #expect(AVIOReader.hostDetourBlockBudget(requested: .infinity) == nil)
        #expect(AVIOReader.hostDetourBlockBudget(requested: .nan) == nil)
        #expect(AVIOReader.hostDetourBlockBudget(requested: 0) == AVIOReader.hostDetourBlockBudgetFloorSeconds)
        #expect(AVIOReader.hostDetourBlockBudget(requested: -1) == AVIOReader.hostDetourBlockBudgetFloorSeconds)
        #expect(AVIOReader.hostDetourBlockBudget(requested: 0.3) == 0.3)
    }
}
