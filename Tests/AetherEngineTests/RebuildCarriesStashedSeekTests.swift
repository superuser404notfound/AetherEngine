import Foundation
import AVFoundation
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
        let engine = AetherEngine()
        #expect(!engine.hostSeekStashedDuringLoad)
        engine.state = .loading
        await engine.seek(to: 15.25)
        #expect(engine.hostSeekStashedDuringLoad)
    }

    @MainActor
    @Test("a teardown that keeps the stash rejects nothing and never drops isSeeking")
    func teardownKeepsTheStash() async throws {
        let engine = AetherEngine()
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
        let engine = AetherEngine()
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
        let engine = AetherEngine()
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
        let engine = AetherEngine()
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

    // MARK: - The stash lands on the rebuilt item's own roll

    /// Measured on an Apple TV: an audio switch at 35.63 s with a seek to 57.14 s mounted the rebuilt
    /// item at 57.14 s, it was ready and playing 0.79 s later, and the replayed seek to 57.14 s then
    /// dropped it back to `waitingToPlay` for another 0.48 s. The item rolling at the target is the
    /// seek carried out, so the stashed ticket lands there and nothing is replayed.

    private static let measuredSeek = AetherEngine.PendingPreReadySeek(seconds: 57.14, origin: .host, departure: 35.63)

    private static func stands(
        _ stash: AetherEngine.PendingPreReadySeek = measuredSeek, open: Bool = true,
        openedAt: AetherEngine.RebuildOpenedAtSeek? = .init(seconds: 57.14, loadGeneration: 17),
        generation: UInt64 = 17, live: Bool = false, playing: Bool = true, loopback: Bool = true,
        repositions: Bool = true, duration: Double = 62.52, itemStandsAt: Double? = 57.22
    ) -> Bool {
        AetherEngine.stashedSeekStandsWhereTheRebuildOpened(
            stash, hostSeekOpen: open, openedAt: openedAt, loadGeneration: generation, isLive: live,
            isPlaying: playing, loopbackAVPlayerOnly: loopback, sourceRepositions: repositions,
            duration: duration, itemStandsAt: itemStandsAt)
    }

    @Test("an item rolling where the rebuild opened it needs no replay")
    func rollingAtTheTargetNeedsNoReplay() {
        #expect(Self.stands())
        // The mount sits the playlist shift past the target, and the item has rolled a tick since.
        #expect(Self.stands(itemStandsAt: 57.14))
        #expect(Self.stands(itemStandsAt: 57.14 + AetherEngine.rebuildPlacementSatisfiedSeconds))
        #expect(Self.stands(AetherEngine.PendingPreReadySeek(seconds: 57.14, origin: .remoteCommand)))
    }

    @Test("an item that stands elsewhere, or was not read back, is replayed")
    func elsewhereIsReplayed() {
        // The start of the segment it decodes up from (AE#629), and the head AVPlayer reads before
        // the item is ready (AE#881).
        #expect(!Self.stands(itemStandsAt: 52.76))
        #expect(!Self.stands(itemStandsAt: 0.083))
        #expect(!Self.stands(itemStandsAt: 58.0))
        #expect(!Self.stands(itemStandsAt: nil))
        #expect(!Self.stands(itemStandsAt: .nan))
    }

    @Test("only the seek this session's rebuild opened at is settled")
    func onlyTheCarriedSeek() {
        // No rebuild carried it: a cold load's pre-ready seek.
        #expect(!Self.stands(openedAt: nil))
        // A newer seek replaced the stash while the rebuild ran.
        #expect(!Self.stands(AetherEngine.PendingPreReadySeek(seconds: 20, origin: .host), itemStandsAt: 20))
        // A record left by an earlier session.
        #expect(!Self.stands(generation: 18))
        // Nobody is waiting on it, or it is the engine's own.
        #expect(!Self.stands(open: false))
        #expect(!Self.stands(AetherEngine.PendingPreReadySeek(seconds: 57.14, origin: .liveRejoin)))
        // An exact seek states its own tolerance at the replay.
        #expect(!Self.stands(AetherEngine.PendingPreReadySeek(seconds: 57.14, origin: .host, exact: true)))
    }

    @Test("live, a paused rebuild, the software route and a forward-only source keep the replay")
    func otherSessionsKeepTheReplay() {
        #expect(!Self.stands(live: true))
        #expect(!Self.stands(playing: false))
        #expect(!Self.stands(loopback: false))
        #expect(!Self.stands(repositions: false))
    }

    @Test("the reopen is the stashed target only when the rebuild took it as asked")
    func whichReopenIsTheTarget() {
        func opens(_ seconds: Double, exact: Bool = false, duration: Double = 120) -> Bool {
            let stash = AetherEngine.PendingPreReadySeek(seconds: seconds, origin: .host, exact: exact)
            return AetherEngine.rebuildOpensAtStashedSeek(
                stash, reopenAt: AetherEngine.rebuildResumePosition(
                    planned: 47.10, stashed: stash, isLive: false, duration: duration))
        }
        #expect(opens(15.25))
        #expect(opens(0))
        // The end margin keeps the planned position and the replay ends playback.
        #expect(!opens(119.5))
        #expect(!opens(500))
        // Before the head opens at 0, which is not where the host asked.
        #expect(!opens(-3))
        #expect(!opens(.nan))
        #expect(!opens(15.25, exact: true))
    }

    @MainActor
    @Test("the landing closes the stashed ticket once, with the clock on the item")
    func landingClosesTheStashedTicket() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        var events: [SeekEvent] = []
        var clockAtLanding: (current: Double, source: Double)?
        let sub = engine.seekEvents.sink { event in
            events.append(event)
            if case .landed = event.outcome {
                clockAtLanding = (engine.clock.currentTime, engine.clock.sourceTime)
            }
        }
        defer { sub.cancel() }

        await engine.seek(to: 57.14)
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true, keepsStashedSeek: true)
        engine.rebuildOpenedAtSeek = .init(seconds: 57.14, loadGeneration: engine.loadGeneration)
        engine.positionUnderReconstruction = 57.14
        // What the shift publication left on the clock before the fresh item ticked.
        engine.clock.currentTime = 0.083

        engine.landStashedSeekWhereTheRebuildOpened(itemSeconds: 57.22)

        #expect(events.map(\.outcome) == [.began, .landed(renderedTime: 57.22)])
        #expect(events.map(\.id).count == 2 && events[0].id == events[1].id)
        #expect(events.allSatisfy { $0.origin == .deferred && $0.target == 57.14 })
        #expect(clockAtLanding?.current == 57.22)
        #expect(clockAtLanding?.source == 57.22)
        #expect(!engine.isSeeking)
        #expect(engine.seekTarget == nil)
        #expect(!engine.hostSeekStashedDuringLoad)
        #expect(engine.rebuildOpenedAtSeek == nil)
        #expect(engine.positionUnderReconstruction == nil)
    }

    @MainActor
    @Test("without a rolling item nothing is settled and the stash is left for the replay")
    func nothingSettledWithoutARollingItem() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        await engine.seek(to: 57.14)
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true, keepsStashedSeek: true)
        let record = AetherEngine.RebuildOpenedAtSeek(seconds: 57.14, loadGeneration: engine.loadGeneration)
        engine.rebuildOpenedAtSeek = record
        let stash = try #require(engine.pendingPreReadySeek)

        #expect(!engine.settleStashedSeekWhereTheRebuildOpened(stash))

        #expect(events.map(\.outcome) == [.began])
        #expect(engine.isSeeking)
        #expect(engine.seekTarget == 57.14)
        #expect(engine.clock.currentTime == 57.14)
        #expect(engine.rebuildOpenedAtSeek == record)
    }

    @MainActor
    @Test("a teardown forgets where the last rebuild opened")
    func teardownForgetsTheRecord() throws {
        let engine = try AetherEngine()
        engine.rebuildOpenedAtSeek = .init(seconds: 57.14, loadGeneration: engine.loadGeneration)
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true, keepsStashedSeek: true)
        #expect(engine.rebuildOpenedAtSeek == nil)
    }

    @MainActor
    @Test("a host with no rolling item reads back no position")
    func hostWithoutARollReadsNothing() {
        #expect(NativeAVPlayerHost().rolledItemSeconds == nil)
    }

    // MARK: - The landing is a seek to the subtitle drain

    @MainActor
    @Test("the landing moves the seek generation, as the replay it stands in for did")
    func landingFencesOffTheDrainPlannedAtTheStart() async throws {
        let engine = try AetherEngine()
        engine.state = .loading
        await engine.seek(to: 57.14)
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true, keepsStashedSeek: true)
        // A drain batch planned while the clock still read the start carries this generation, and
        // `finishSubtitleDrainTick` applies it only while the generation stands.
        let plannedUnder = engine.currentSeekGeneration

        engine.landStashedSeekWhereTheRebuildOpened(itemSeconds: 57.22)

        #expect(engine.currentSeekGeneration == plannedUnder &+ 1)
        #expect(engine.clock.sourceTime == 57.22)
    }

    @Test("the drain tick after the landing decodes the landing's own window, backscan included")
    func drainCatchesTheLandingAsAJump() {
        // The cursor the drain held at the start the fresh item read before it rolled. A line that
        // began at 50 s and is still on screen at 57.22 s lies inside the window decoded from here.
        let atTheStart = SubtitleDrainCursor(lastDecodedPts: 9.0, lastPlayhead: 0.083)
        let plan = SubtitleOverlayDrainer.drainPlan(
            cursor: atTheStart, playhead: 57.22, lead: 10,
            backscan: AetherEngine.subtitleDrainBackscanSeconds,
            jumpThreshold: AetherEngine.subtitleDrainJumpThresholdSeconds, elapsedSinceLastPlan: 0.5)
        #expect(plan == .resetAndDecode(from: 57.22 - AetherEngine.subtitleDrainBackscanSeconds, through: 67.22))
        #expect(AetherEngine.subtitleForwardPrefetchNeedsReanchor(plan: plan, hadCursor: true))
        // No tick before the landing: a fresh cursor decodes the same window.
        #expect(SubtitleOverlayDrainer.drainPlan(
            cursor: nil, playhead: 57.22, lead: 10, backscan: AetherEngine.subtitleDrainBackscanSeconds,
            jumpThreshold: AetherEngine.subtitleDrainJumpThresholdSeconds) == plan)
    }

    // MARK: - Readiness before the roll

    private static func awaits(
        playIntended: Bool = true, openedAt: AetherEngine.RebuildOpenedAtSeek? = .init(seconds: 57.14, loadGeneration: 17),
        itemMountedAt: Double? = 57.14, live: Bool = false, open: Bool = true
    ) -> Bool {
        AetherEngine.stashedSeekAwaitsTheRebuildsRoll(
            measuredSeek, hostSeekOpen: open, openedAt: openedAt, loadGeneration: 17, isLive: live,
            playIsIntended: playIntended, loopbackAVPlayerOnly: true, sourceRepositions: true,
            duration: 62.52, itemMountedAt: itemMountedAt)
    }

    @Test("a ready item mounted at the target under a host that means to play is given time to roll")
    func readyAtTheTargetWaitsForTheRoll() {
        #expect(Self.awaits())
        #expect(!Self.awaits(playIntended: false))
        #expect(!Self.awaits(itemMountedAt: nil))
        #expect(!Self.awaits(itemMountedAt: 0.083))
        #expect(!Self.awaits(openedAt: nil))
        let olderSession = AetherEngine.RebuildOpenedAtSeek(seconds: 57.14, loadGeneration: 16)
        #expect(!Self.awaits(openedAt: olderSession))
        #expect(!Self.awaits(live: true))
        #expect(!Self.awaits(open: false))
    }

    @MainActor
    private static func engineWithACarriedSeek() async throws -> (AetherEngine, AetherEngine.PendingPreReadySeek) {
        let engine = try AetherEngine()
        engine.state = .loading
        await engine.seek(to: 57.14)
        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true, keepsStashedSeek: true)
        engine.rebuildOpenedAtSeek = .init(seconds: 57.14, loadGeneration: engine.loadGeneration)
        let stash = try #require(engine.pendingPreReadySeek)
        engine.pendingPreReadySeek = nil
        return (engine, stash)
    }

    @MainActor
    @Test("the wait keeps the ticket open and the clock on the target")
    func waitKeepsTheTicketOpen() async throws {
        let (engine, stash) = try await Self.engineWithACarriedSeek()
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }
        let edges = CurrentValueSubject<AVPlayer.TimeControlStatus, Never>(.waitingToPlayAtSpecifiedRate)
        engine.clock.currentTime = 0.083

        engine.awaitRollForStashedSeek(stash, itemSeconds: 57.14, rollEdges: edges.eraseToAnyPublisher())
        defer { engine.cancelStashedSeekRollWait() }

        #expect(engine.stashedSeekAwaitingRoll?.stashed == stash)
        #expect(engine.isSeeking)
        #expect(engine.hostSeekStashedDuringLoad)
        #expect(engine.clock.currentTime == 57.14)
        #expect(engine.nativeClockSeconds == 57.14)
        #expect(events.isEmpty)
        // An edge that is not a roll changes nothing.
        edges.send(.paused)
        #expect(engine.stashedSeekAwaitingRoll?.stashed == stash)
    }

    @MainActor
    @Test("a wait overtaken by a seek ends without touching the ticket that seek now owns")
    func overtakenWaitIsSilent() async throws {
        let (engine, stash) = try await Self.engineWithACarriedSeek()
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }
        let edges = CurrentValueSubject<AVPlayer.TimeControlStatus, Never>(.waitingToPlayAtSpecifiedRate)
        engine.awaitRollForStashedSeek(stash, itemSeconds: 57.14, rollEdges: edges.eraseToAnyPublisher())

        _ = engine.advanceSeekGeneration()
        edges.send(.playing)

        #expect(engine.stashedSeekAwaitingRoll == nil)
        #expect(engine.stashedSeekRollBound == nil)
        #expect(events.isEmpty)
        #expect(engine.hostSeekStashedDuringLoad)
    }

    @MainActor
    @Test("a failure during the wait ends the seek under its own id")
    func failureEndsTheWaitingSeek() async throws {
        let (engine, stash) = try await Self.engineWithACarriedSeek()
        engine.state = .playing
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }
        let edges = CurrentValueSubject<AVPlayer.TimeControlStatus, Never>(.waitingToPlayAtSpecifiedRate)
        engine.awaitRollForStashedSeek(stash, itemSeconds: 57.14, rollEdges: edges.eraseToAnyPublisher())

        engine.state = .error("gone")

        #expect(engine.stashedSeekAwaitingRoll == nil)
        #expect(events.map(\.outcome) == [.rejected(.noActiveSession)])
        #expect(events.allSatisfy { $0.origin == .deferred && $0.target == 57.14 })
        #expect(!engine.isSeeking)
        #expect(engine.seekTarget == nil)
    }

    @MainActor
    @Test("a failure before the item is ready ends the seek waiting for it")
    func failureEndsTheSeekWaitingForReadiness() async throws {
        let (engine, stash) = try await Self.engineWithACarriedSeek()
        engine.state = .playing
        engine.pendingPreReadySeek = stash
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        engine.state = .error("gone")

        #expect(engine.pendingPreReadySeek == nil)
        #expect(events.map(\.outcome) == [.rejected(.noActiveSession)])
        #expect(!engine.isSeeking)
    }

    @MainActor
    @Test("a teardown ends the wait")
    func teardownEndsTheWait() async throws {
        let (engine, stash) = try await Self.engineWithACarriedSeek()
        let edges = CurrentValueSubject<AVPlayer.TimeControlStatus, Never>(.waitingToPlayAtSpecifiedRate)
        engine.awaitRollForStashedSeek(stash, itemSeconds: 57.14, rollEdges: edges.eraseToAnyPublisher())

        engine.stopInternal(resetDisplayCriteria: false, keepCustomReader: true, keepsStashedSeek: false)

        #expect(engine.stashedSeekAwaitingRoll == nil)
        #expect(engine.stashedSeekRollEdge == nil)
        #expect(!engine.hostSeekStashedDuringLoad)
    }

    @MainActor
    @Test("a roll that is not at the target hands the seek to its replay, once")
    func rollElsewhereReplays() async throws {
        let (engine, stash) = try await Self.engineWithACarriedSeek()
        let edges = CurrentValueSubject<AVPlayer.TimeControlStatus, Never>(.waitingToPlayAtSpecifiedRate)
        engine.awaitRollForStashedSeek(stash, itemSeconds: 57.14, rollEdges: edges.eraseToAnyPublisher())

        // No host stands behind this engine, so nothing rolls at the target: the replay follows,
        // and with the engine still loading it stashes the seek again.
        engine.state = .loading
        edges.send(.playing)
        #expect(engine.stashedSeekAwaitingRoll == nil)
        edges.send(.playing)
        await Task.yield()
        try await waitFor { engine.pendingPreReadySeek != nil }

        #expect(engine.pendingPreReadySeek == stash)
        #expect(engine.hostSeekStashedDuringLoad)
    }

    // MARK: - A reading queued before the roll

    @Test("the first reading after the hold that lies before the mount was taken before the roll")
    func staleTickIsNotAPosition() {
        #expect(NativeAVPlayerHost.tickWasReadBeforeTheRoll(0.083, mountedAt: 57.14))
        #expect(NativeAVPlayerHost.tickWasReadBeforeTheRoll(52.76, mountedAt: 57.14))
        #expect(!NativeAVPlayerHost.tickWasReadBeforeTheRoll(57.14, mountedAt: 57.14))
        #expect(!NativeAVPlayerHost.tickWasReadBeforeTheRoll(57.12, mountedAt: 57.14))
        #expect(!NativeAVPlayerHost.tickWasReadBeforeTheRoll(57.31, mountedAt: 57.14))
    }

    @Test("an item swapped in place is judged like a fresh mount, a live item and a mount without a place are not")
    func everyHeldMountHasAFloor() {
        for inPlaceSwap in [true, false] {
            let holds = NativeAVPlayerHost.mountHoldsClock(
                inPlaceSwap: inPlaceSwap, skipInitialSeek: false, startPosition: 57.14, isLive: false)
            #expect(NativeAVPlayerHost.rollFloor(holdsClock: holds, startPosition: 57.14, isLive: false) == 57.14)
        }
        #expect(NativeAVPlayerHost.rollFloor(holdsClock: true, startPosition: 57.14, isLive: true) == nil)
        #expect(NativeAVPlayerHost.rollFloor(holdsClock: true, startPosition: nil, isLive: false) == nil)
        #expect(NativeAVPlayerHost.rollFloor(holdsClock: false, startPosition: 57.14, isLive: false) == nil)
    }

    @MainActor
    @Test("a host with no ready item reports no mounted position")
    func hostWithoutAReadyItemReportsNothing() {
        #expect(NativeAVPlayerHost().readyItemSeconds == nil)
    }
}
