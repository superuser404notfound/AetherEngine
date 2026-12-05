import Foundation
import Testing
@testable import AetherEngine

/// A local proxy that reads its provider over one connection answers a detour block it already holds at
/// once, and anything else only behind the pump's own range. A 4K MP4 whose sparse `mov_text` track puts
/// a sample for time 0 at 51 MB opened 4 s late there (`detour=0(4005ms,1fetch)`), and the reconnect
/// after the budget served in 5 ms. `LoadOptions.detourBlockBudgetSeconds` lets such a load cap the wait.
@Suite("A load's cap on a detour block fetch")
struct DetourBlockBudgetTests {

    private static let source = URL(string: "http://127.0.0.1:9/film.mp4")!

    @Test("a cap shortens the block budget and never lengthens it")
    func capOnlyShortens() {
        #expect(AVIOReader.detourBlockBudget(chunkRequestTimeout: 35, cap: 4, host: nil) == 4)
        #expect(AVIOReader.detourBlockBudget(chunkRequestTimeout: 35, cap: 4, host: 0.3) == 0.3)
        #expect(AVIOReader.detourBlockBudget(chunkRequestTimeout: 35, cap: 4, host: 9) == 4)
        #expect(AVIOReader.detourBlockBudget(chunkRequestTimeout: 0.2, cap: 4, host: 0.3) == 0.2)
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

    @Test("a reader with the cap shortens its block fetches and keeps the tail prefetch's budget")
    func capReachesBlocksNotTheTailPrefetch() {
        let capped = AVIOReader(url: Self.source, detourBlockCap: 0.3)
        #expect(capped.blockFetchBudget == 0.3)
        #expect(capped.tailPrefetchBudget == AVIOReader.detourFetchBudgetSeconds)

        let plain = AVIOReader(url: Self.source)
        #expect(plain.blockFetchBudget == AVIOReader.detourFetchBudgetSeconds)
        #expect(plain.tailPrefetchBudget == AVIOReader.detourFetchBudgetSeconds)
    }

    @Test("the session's open profile and its restart reopens carry the cap")
    func reopensCarryTheCap() {
        let session = HLSVideoEngine(
            url: URL(fileURLWithPath: "/nonexistent/film.mp4"), dvModeAvailable: false,
            detourBlockBudgetSeconds: 0.3)
        #expect(session.openProfile.avioDetourBlockCap == 0.3)
        #expect(session.restartReopenProfile.avioDetourBlockCap == 0.3)
    }

    @Test("a non-finite cap is stored as nil, so equal options stay equal")
    func nonFiniteCapIsNil() {
        #expect(LoadOptions(detourBlockBudgetSeconds: .nan).detourBlockBudgetSeconds == nil)
        var options = LoadOptions()
        options.detourBlockBudgetSeconds = .infinity
        #expect(options.detourBlockBudgetSeconds == nil)
        #expect(options == LoadOptions())
    }

    @Test("the load's option rides the open profile")
    func optionRidesTheOpenProfile() {
        let profile = DemuxerOpenProfile.playback.withDetourBlockCap(0.3)
        #expect(profile.avioDetourBlockCap == 0.3)
        #expect(DemuxerOpenProfile.playback.avioDetourBlockCap == nil)
        #expect(LoadOptions().detourBlockBudgetSeconds == nil)
    }
}
