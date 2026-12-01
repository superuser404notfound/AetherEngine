import Foundation
import Combine
import Testing
@testable import AetherEngine

/// An audio switch raises `.loading` before it tears the old session down, and a host seek that
/// landed in that window was stashed (#178) and then rejected by the teardown's `stopInternal`
/// (`seek#N deferred rejected(noActiveSession)`), so the rebuilt session came back at the playhead
/// the rebuild sampled before the seek. Measured on an Apple TV: reload begin `resumeAt=47.10s`,
/// `seek(to:15.25) stashed during load`, the deferred ticket rejected, the rebuilt item loaded at
/// 47.10 s and played on from there.
struct RebuildCarriesStashedSeekTests {

    @Test("a VOD rebuild reopens at the stashed seek's target")
    func vodRebuildResumesAtStash() {
        let stash = AetherEngine.PendingPreReadySeek(seconds: 15.25, origin: .host)
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: stash, isLive: false, duration: 120) == 15.25)
    }

    @Test("the stashed target is clamped to the title")
    func stashClampedToDuration() {
        let past = AetherEngine.PendingPreReadySeek(seconds: 500, origin: .host)
        let before = AetherEngine.PendingPreReadySeek(seconds: -3, origin: .host)
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: past, isLive: false, duration: 120) == 120)
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: before, isLive: false, duration: 120) == 0)
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: past, isLive: false, duration: 0) == 500)
    }

    @Test("no stash, or a live session, keeps the planned position")
    func plannedPositionKept() {
        let stash = AetherEngine.PendingPreReadySeek(seconds: 15.25, origin: .host)
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: nil, isLive: false, duration: 120) == 47.10)
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: stash, isLive: true, duration: 120) == 47.10)
    }

    @MainActor
    @Test("the rebuild's teardown no longer rejects a seek stashed before it")
    func teardownKeepsTheStash() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        await engine.seek(to: 15.25)
        let carried = engine.takeStashedSeekForRebuild()
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true)
        if let carried { engine.restoreStashedSeekAfterRebuildTeardown(carried) }

        #expect(carried != nil)
        #expect(events.map(\.outcome) == [.began])
        #expect(engine.pendingPreReadySeek?.seconds == 15.25)
        #expect(engine.isSeeking)
        #expect(engine.seekTarget == 15.25)
        #expect(engine.clock.currentTime == 15.25)
    }

    @MainActor
    @Test("without the carry the teardown rejects the stash, which is the defect")
    func teardownRejectsUncarriedStash() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        await engine.seek(to: 15.25)
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true)

        #expect(events.map(\.outcome) == [.began, .rejected(.noActiveSession)])
        #expect(engine.pendingPreReadySeek == nil)
    }

    @MainActor
    @Test("the carried stash resolves like any loading-window seek once the rebuild settles")
    func carriedStashReplaysOnSettle() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        await engine.seek(to: 15.25)
        let carried = engine.takeStashedSeekForRebuild()
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true)
        if let carried { engine.restoreStashedSeekAfterRebuildTeardown(carried) }

        engine.state = .playing
        for _ in 0..<50 {
            if engine.pendingPreReadySeek == nil { break }
            await Task.yield()
        }
        #expect(engine.pendingPreReadySeek == nil)
        #expect(engine.clock.currentTime == 15.25)
    }

    @MainActor
    @Test("a rebuild that dies after the teardown still rejects the carried stash")
    func carriedStashDiscardedOnFailure() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        await engine.seek(to: 15.25)
        let carried = engine.takeStashedSeekForRebuild()
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true)
        if let carried { engine.restoreStashedSeekAfterRebuildTeardown(carried) }
        engine.state = .error("reload failed")

        #expect(engine.pendingPreReadySeek == nil)
        #expect(events.map(\.outcome) == [.began, .rejected(.noActiveSession)])
        #expect(events.map(\.id).count == 2 && events[0].id == events[1].id)
    }

    @MainActor
    @Test("nothing to carry when no seek was stashed")
    func nothingToCarry() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        #expect(engine.takeStashedSeekForRebuild() == nil)
    }
}
