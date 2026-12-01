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
@Suite(.timeLimit(.minutes(3)))
struct RebuildCarriesStashedSeekTests {

    private static let hostSeek = AetherEngine.PendingPreReadySeek(seconds: 15.25, origin: .host)

    @Test("a VOD rebuild reopens at the stashed seek's target")
    func vodRebuildResumesAtStash() {
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: Self.hostSeek, isLive: false, duration: 120) == 15.25)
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
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: nil, isLive: false, duration: 120) == 47.10)
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: Self.hostSeek, isLive: true, duration: 120) == 47.10)
    }

    @Test("only a same-title rebuild keeps the stash, and only a seek bound by the host's contract")
    func whichRebuildKeepsTheStash() {
        #expect(AetherEngine.rebuildKeepsStashedSeek(Self.hostSeek, resumeOverride: nil, discTitleIDOverride: nil))
        let remote = AetherEngine.PendingPreReadySeek(seconds: 30, origin: .remoteCommand)
        #expect(AetherEngine.rebuildKeepsStashedSeek(remote, resumeOverride: nil, discTitleIDOverride: nil))
        // A title switch starts the new title at its head; the old title's target means nothing there.
        #expect(!AetherEngine.rebuildKeepsStashedSeek(Self.hostSeek, resumeOverride: 0, discTitleIDOverride: nil))
        #expect(!AetherEngine.rebuildKeepsStashedSeek(Self.hostSeek, resumeOverride: nil, discTitleIDOverride: 3))
        // The engine's own rejoin was armed against placement state the teardown resets.
        let rejoin = AetherEngine.PendingPreReadySeek(seconds: 30, origin: .liveRejoin)
        #expect(!AetherEngine.rebuildKeepsStashedSeek(rejoin, resumeOverride: nil, discTitleIDOverride: nil))
        #expect(!AetherEngine.rebuildKeepsStashedSeek(nil, resumeOverride: nil, discTitleIDOverride: nil))
    }

    @MainActor
    @Test("a teardown that keeps the stash rejects nothing and never drops isSeeking")
    func teardownKeepsTheStash() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        var events: [SeekEvent] = []
        var seekingSeen: [Bool] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        await engine.seek(to: 15.25)
        let seeking = engine.$isSeeking.sink { seekingSeen.append($0) }
        defer { sub.cancel(); seeking.cancel() }

        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true, keepsStashedSeek: true)

        #expect(events.map(\.outcome) == [.began])
        #expect(engine.pendingPreReadySeek?.seconds == 15.25)
        #expect(engine.isSeeking)
        #expect(engine.seekTarget == 15.25)
        #expect(!seekingSeen.contains(false))
    }

    @MainActor
    @Test("a teardown that does not keep the stash rejects it, as before")
    func teardownRejectsUnkeptStash() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        await engine.seek(to: 15.25)
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true)

        #expect(events.map(\.outcome) == [.began, .rejected(.noActiveSession)])
        #expect(engine.pendingPreReadySeek == nil)
        #expect(!engine.isSeeking)
    }

    /// The kept stash resolves the way every loading-window seek does: the transition out of `.loading`
    /// replays it as a seek of its own. The engine here has no host to land that seek on, so it is sent
    /// into an ended session, where it ends at once with a standalone rejection carrying the stash's
    /// target. Without the carry the teardown already rejected the stash and nothing is replayed.
    @MainActor
    @Test("the kept stash replays once the rebuild settles")
    func keptStashReplaysOnSettle() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        await engine.seek(to: 15.25)
        let deferredID = try #require(events.first?.id)
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true, keepsStashedSeek: true)
        engine.state = .playing
        #expect(engine.pendingPreReadySeek == nil)
        engine.state = .idle

        try await waitFor {
            events.contains { $0.id != deferredID && $0.outcome == .rejected(.noActiveSession) && $0.target == 15.25 }
        }
        #expect(!events.contains { $0.id == deferredID && $0.outcome == .rejected(.noActiveSession) })
    }

    @MainActor
    @Test("a rebuild that dies after the teardown still rejects the kept stash")
    func keptStashDiscardedOnFailure() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        await engine.seek(to: 15.25)
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true, keepsStashedSeek: true)
        engine.state = .error("reload failed")

        #expect(engine.pendingPreReadySeek == nil)
        #expect(events.map(\.outcome) == [.began, .rejected(.noActiveSession)])
        #expect(events.map(\.id).count == 2 && events[0].id == events[1].id)
    }
}
