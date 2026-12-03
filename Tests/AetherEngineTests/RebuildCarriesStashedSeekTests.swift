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

    @Test("a target before the head opens at 0, one at the end keeps the planned position")
    func stashNearTheEdges() {
        let past = AetherEngine.PendingPreReadySeek(seconds: 500, origin: .host)
        let atEnd = AetherEngine.PendingPreReadySeek(seconds: 119.5, origin: .host)
        let before = AetherEngine.PendingPreReadySeek(seconds: -3, origin: .host)
        // A producer started on the last frame has no segment to start from; the replay ends playback.
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: past, isLive: false, duration: 120) == 47.10)
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: atEnd, isLive: false, duration: 120) == 47.10)
        #expect(AetherEngine.rebuildResumePosition(
            planned: 47.10, stashed: before, isLive: false, duration: 120) == 0)
        // Duration not known yet: nothing to clamp against.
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

    @Test("only a same-title VOD rebuild keeps the stash, and only a seek a host is waiting on")
    func whichRebuildKeepsTheStash() {
        func keeps(_ stash: AetherEngine.PendingPreReadySeek?, open: Bool = true, live: Bool = false,
                   resume: Double? = nil, title: Int? = nil) -> Bool {
            AetherEngine.rebuildKeepsStashedSeek(stash, hostSeekOpen: open, isLive: live,
                                                 resumeOverride: resume, discTitleIDOverride: title)
        }
        #expect(keeps(Self.hostSeek))
        #expect(keeps(AetherEngine.PendingPreReadySeek(seconds: 30, origin: .remoteCommand)))
        // A title switch starts the new title at its head; the old title's target means nothing there.
        #expect(!keeps(Self.hostSeek, resume: 0))
        #expect(!keeps(Self.hostSeek, title: 3))
        // The engine's own stashes: the live rejoin, and the sequential origin's seek to 0, which is
        // stashed as `.host` but opens no ticket.
        #expect(!keeps(AetherEngine.PendingPreReadySeek(seconds: 30, origin: .liveRejoin)))
        #expect(!keeps(AetherEngine.PendingPreReadySeek(seconds: 0, origin: .host), open: false))
        // Live: the teardown resets the window and the axis a DVR target was measured on.
        #expect(!keeps(Self.hostSeek, live: true))
        #expect(!keeps(nil))
    }

    @MainActor
    @Test("a host seek during load opens the ticket the rebuild keys on")
    func hostSeekOpensTicket() async throws {
        let engine = try AetherEngine()
        #expect(!engine.hostSeekStashedDuringLoad)
        engine.state = .loading
        await engine.seek(to: 15.25)
        #expect(engine.hostSeekStashedDuringLoad)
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
    /// into an idle session, where it ends at once with a standalone rejection carrying the stash's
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
