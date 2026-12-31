import AVFoundation
import Combine
import Foundation
import Testing
@testable import AetherEngine

/// AE#1426: a mid-play item failure is confirmed for a few seconds before the engine acts on it (#50, #93),
/// and AVPlayer stands at rate 0 the whole time. Nobody paused, so the session reads `.rebuffering` until
/// the failure is decided. A pause, a call or a removed output in those seconds is still a pause.
///
/// The player is a real one and the item really dies: its origin refuses the later segments.
@Suite("A mid-play failure being confirmed is not a pause", .timeLimit(.minutes(3)))
@MainActor
struct MidPlayFailureConfirmationTests {

    // MARK: - Remote HLS: watched for 5 s, then surfaced

    @Test("the session rebuffers until the failure is surfaced, and is never paused")
    func remoteFailureNeverReadsPaused() async throws {
        let session = try await DyingSession.remote()
        defer { session.close() }
        try await session.waitUntilItemDied()
        #expect(session.engine.playbackPhase == .rebuffering)
        #expect(session.engine.state == .playing)

        try await waitFor { session.engine.playbackPhase.isError }
        #expect(!session.sawPaused, "\(session.phases)")
        #expect(!session.engine.failureHoldsPlay)
        #expect(!session.engine.isBuffering)
    }

    enum Stop: CaseIterable { case enginePause, engineToggle, playerPause, interruption, routeRemoved }

    @Test("whoever stops playback while the failure is confirmed is heard at once", arguments: Stop.allCases)
    func aStopWhileConfirmingIsAPause(_ stop: Stop) async throws {
        let session = try await DyingSession.remote()
        defer { session.close() }
        try await session.waitUntilItemDied()

        let before = session.phases.count
        session.perform(stop)
        try await waitFor { session.engine.playbackPhase != .rebuffering }
        #expect(session.engine.playbackPhase == .paused)
        #expect(session.engine.state == .paused)
        // And nothing takes it back while the failure is decided.
        try await waitFor { session.engine.playbackPhase.isError }
        #expect(session.phases[before...].dropLast() == [.paused], "\(session.phases)")
    }

    @Test("the engine's own play() after a call or an unplugged output is nobody's play press",
          arguments: [Stop.interruption, .routeRemoved])
    func ownPlayAfterASystemStop(_ stop: Stop) async throws {
        let session = try await DyingSession.remote()
        defer { session.close() }
        try await session.waitUntilItemDied()
        session.perform(stop)
        if stop == .interruption { _ = session.engine.noteAudioInterruptionEnded() }
        // What the stall recoveries and the item reload do while the transport intent is still to play.
        session.engine.nativeHost?.play()
        #expect(!session.engine.failureHoldsPlay)
        #expect(session.engine.playbackPhase == .paused)
    }

    @Test("a play pressed after a call or an unplugged output waits for the failure again",
          arguments: [Stop.interruption, .routeRemoved])
    func playPressAfterASystemStop(_ stop: Stop) async throws {
        let session = try await DyingSession.remote()
        defer { session.close() }
        try await session.waitUntilItemDied()
        session.perform(stop)
        if stop == .interruption { _ = session.engine.noteAudioInterruptionEnded() }
        let before = session.phases.count
        session.engine.play()
        #expect(session.engine.playbackPhase == .rebuffering)
        try await waitFor { session.engine.playbackPhase.isError }
        #expect(!session.phases[before...].contains(.paused), "\(session.phases)")
    }

    @Test("a play pressed after an interruption that never got its ENDED waits for the failure too (by @cmcpherson274)",
          .timeLimit(.minutes(3)), arguments: [true, false])
    func playPressAfterAnInterruptionWithoutAnEnd(_ beforeTheItemDied: Bool) async throws {
        let session = try await DyingSession.remote()
        defer { session.close() }
        if beforeTheItemDied {
            session.perform(.interruption)
            session.engine.play()
        }
        try await session.waitUntilItemDied()
        if !beforeTheItemDied {
            session.perform(.interruption)
            session.engine.play()
        }
        #expect(session.engine.playbackPhase == .rebuffering)
        try await waitFor { session.engine.playbackPhase.isError }
        #expect(session.phases.dropLast().last == .rebuffering, "\(session.phases)")
    }

    @Test("a failure that does not stand leaves a playing session alone, and its next pause is a pause")
    func remoteFailureWithdrawn() async throws {
        let session = try await DyingSession.remote(dies: false)
        defer { session.close() }
        let host = try #require(session.engine.nativeHost)
        session.reportFailure()
        try await waitFor { host.failureConfirmation == .running }
        try await waitFor { host.failureConfirmation == .withdrawn }
        #expect(session.phases.allSatisfy { $0 == .playing }, "\(session.phases)")

        host.avPlayer.pause()
        try await waitFor { session.engine.playbackPhase == .paused }
    }

    @Test("a failure of a session already paused stays paused")
    func failureWhilePausedStaysPaused() async throws {
        let session = try await DyingSession.remote(dies: false)
        defer { session.close() }
        session.engine.pause()
        try await waitFor { session.engine.nativeHost?.timeControlStatus == .paused }
        session.reportFailure()
        try await waitFor { session.engine.nativeHost?.failureConfirmation == .running }
        #expect(!session.engine.failureHoldsPlay)
        #expect(session.engine.playbackPhase == .paused)
    }

    @Test("a seek back while the failure is confirmed does not turn it into a pause")
    func seekWhileConfirming() async throws {
        let session = try await DyingSession.remote()
        defer { session.close() }
        try await session.waitUntilItemDied()
        await session.engine.seek(to: 1)
        try await session.waitUntilFailedAndSeekEnded()
        #expect(!session.sawPaused, "\(session.phases)")
    }

    @Test("a failure that arrives while a seek is in flight holds too")
    func failureWhileSeeking() async throws {
        let session = try await DyingSession.remote(dies: false)
        defer { session.close() }
        let host = try #require(session.engine.nativeHost)
        var stateAtFailure: PlaybackState?
        let observations = [
            session.engine.$state.sink { if $0 == .seeking { Task { session.reportFailure() } } },
            host.$failureConfirmation.sink { if $0 == .running { stateAtFailure = session.engine.state } },
        ]
        defer { observations.forEach { $0.cancel() } }
        async let seek: Void = session.engine.seek(to: 20)
        try await waitFor { host.failureConfirmation == .running }
        #expect(stateAtFailure == .seeking)
        #expect(session.engine.failureHoldsPlay)
        await seek
    }

    @Test("a pause during a seek while the failure is confirmed is a pause")
    func pauseWhileSeekingAndConfirming() async throws {
        let session = try await DyingSession.remote()
        defer { session.close() }
        try await session.waitUntilItemDied()
        async let seek: Void = session.engine.seek(to: 1)
        try await waitFor { session.engine.state == .seeking }
        session.engine.pause()
        #expect(!session.engine.failureHoldsPlay)
        await seek
        try await session.waitUntilFailedAndSeekEnded()
    }

    enum Play: CaseIterable { case engine, player }

    @Test("a play after a pause while the failure is confirmed waits for the failure again", arguments: Play.allCases)
    func playAgainWhileConfirming(_ play: Play) async throws {
        let session = try await DyingSession.remote()
        defer { session.close() }
        try await session.waitUntilItemDied()
        session.engine.pause()
        try await waitFor { session.engine.playbackPhase == .paused }
        let before = session.phases.count
        switch play {
        case .engine: session.engine.play()
        case .player: session.engine.nativeHost?.avPlayer.play()
        }
        try await waitFor { session.engine.playbackPhase == .rebuffering }
        try await waitFor { session.engine.playbackPhase.isError }
        #expect(!session.phases[before...].contains(.paused), "\(session.phases)")
    }

    @Test("a load on the kept host while the failure is confirmed starts clean")
    func reloadWhileConfirming() async throws {
        let session = try await DyingSession.remote()
        defer { session.close() }
        try await session.waitUntilItemDied()
        let host = try #require(session.engine.nativeHost)
        session.serveEverySegment()
        try await session.loadRemote()
        #expect(session.engine.nativeHost === host)
        // What the new load publishes on its way to playing is its own.
        #expect(!session.phases.prefix { $0 != .loading }.contains(.paused), "\(session.phases)")
        try await waitFor { session.engine.playbackPhase == .playing }
        #expect(!session.engine.failureHoldsPlay)
    }

    // MARK: - Loopback: watched for 3 s, then revived

    @Test("the revive mounts a fresh item and plays on, and the session is never paused")
    func loopbackRevivePlaysOn() async throws {
        let session = try await DyingSession.loopback()
        defer { session.close() }
        try await session.waitUntilItemDied()
        #expect(session.engine.playbackPhase == .rebuffering)

        let died = session.phases.count
        let dead = session.itemAtDeath
        session.serveEverySegment()
        try await waitFor {
            session.engine.playbackPhase == .playing && session.engine.nativeHost?.avPlayer.currentItem !== dead
        }
        #expect(!session.sawPaused, "\(session.phases)")
        // Nor does it read as playing before the fresh item rolls.
        #expect(session.phases[died...] == [.playing], "\(session.phases)")
        #expect(!session.engine.failureHoldsPlay)
    }

    @Test("AE#1427: a revive after a call or an unplugged output comes up paused, and a play press starts it",
          arguments: [Stop.interruption, .routeRemoved])
    func loopbackReviveAfterASystemStopStaysPaused(_ stop: Stop) async throws {
        let session = try await DyingSession.loopback(stopAtDeath: stop)
        defer { session.close() }
        try await session.waitUntilItemDied()
        let host = try #require(session.engine.nativeHost)
        let dead = session.itemAtDeath
        session.serveEverySegment()
        try await waitFor { host.avPlayer.currentItem !== dead && host.isReady }
        try await Task.sleep(for: .seconds(1))
        #expect(host.avPlayer.timeControlStatus == .paused)
        #expect(session.engine.playbackPhase == .paused)

        if stop == .interruption { _ = session.engine.noteAudioInterruptionEnded() }
        session.engine.play()
        try await waitFor { host.avPlayer.timeControlStatus == .playing }
        #expect(session.engine.playbackPhase == .playing)
    }

    @Test("handing the session to the software path does not read as a pause on the way")
    func loopbackToSoftwarePath() async throws {
        let session = try await DyingSession.loopback()
        defer { session.close() }
        session.engine.itemDeathReviveGate = ItemDeathReviveGate(maxAttempts: 0)
        try await session.waitUntilItemDied()
        try await waitFor { session.engine.softwareHost != nil && session.engine.playbackPhase == .playing }
        #expect(!session.sawPaused, "\(session.phases)")
        #expect(!session.engine.failureHoldsPlay)
    }

    @Test("a death the host asked to see is surfaced without a pause before it")
    func loopbackDeathSurfaced() async throws {
        let session = try await DyingSession.loopback(escalates: false)
        defer { session.close() }
        session.engine.itemDeathReviveGate = ItemDeathReviveGate(maxAttempts: 0)
        try await session.waitUntilItemDied()
        try await waitFor { session.engine.playbackPhase.isError }
        #expect(!session.sawPaused, "\(session.phases)")
        #expect(!session.engine.failureHoldsPlay)
        #expect(!session.engine.isBuffering)
    }

    @Test("a loopback death that does not stand is withdrawn")
    func loopbackFailureWithdrawn() async throws {
        let session = try await DyingSession.loopback(dies: false)
        defer { session.close() }
        let host = try #require(session.engine.nativeHost)
        session.reportFailure()
        try await waitFor { host.failureConfirmation == .running }
        try await waitFor { host.failureConfirmation == .withdrawn }
        #expect(!session.engine.failureHoldsPlay)
        #expect(!session.sawPaused, "\(session.phases)")
    }

    @Test("the revive does not start playback again after a pause",
          arguments: [Stop.enginePause, .engineToggle, .playerPause])
    func reviveAfterAPauseStaysPaused(_ stop: Stop) async throws {
        let session = try await DyingSession.loopback(stopAtDeath: stop)
        defer { session.close() }
        try await session.waitUntilItemDied()
        let host = try #require(session.engine.nativeHost)
        let dead = session.itemAtDeath
        try await waitFor { session.engine.playbackPhase == .paused }
        session.serveEverySegment()
        // The fresh item re-asserts a play intent once, when it becomes ready.
        try await waitFor { host.avPlayer.currentItem !== dead && host.isReady }
        let started = try await waitFor(upTo: .seconds(2)) { host.avPlayer.timeControlStatus != .paused }
        #expect(!started)
        #expect(session.engine.playbackPhase == .paused)
    }
}

/// An engine session whose AVPlayer item dies a few seconds in.
@MainActor
private final class DyingSession {
    let engine: AetherEngine
    /// Every phase published since the item first played.
    private(set) var phases: [PlaybackPhase] = []
    private let origin: RangeFilesOrigin
    private var observation: AnyCancellable?
    private var reassertObservation: AnyCancellable?
    private var deathObservation: AnyCancellable?
    /// The item that failed, kept from the moment it did. The engine mounts a fresh one 3 s later, and a test
    /// that a busy machine lets run only then would take that one for the dead one (AE#1325).
    private(set) var itemAtDeath: AVPlayerItem?

    private init(dies: Bool) throws {
        engine = AetherEngine()
        origin = try #require(RangeFilesOrigin())
        origin.serve("/index.m3u8", Data(SilentHLSFixture.playlist.utf8),
                     contentType: "application/vnd.apple.mpegurl")
        serveEverySegment()
        if dies { for path in laterSegments { origin.withhold(path) } }
        observation = engine.$playbackPhase.sink { [weak self] phase in
            guard let self, !phases.isEmpty || phase == .playing else { return }
            phases.append(phase)
        }
    }

    static func remote(dies: Bool = true) async throws -> DyingSession {
        let session = try DyingSession(dies: dies)
        var isUp = false
        defer { if !isUp { session.close() } }
        try await session.loadRemote()
        try await session.waitUntilPlayed()
        session.watchForDeath(try #require(session.engine.nativeHost))
        if dies { session.refuseLaterSegments() }
        isUp = true
        return session
    }

    /// The loopback session's own source stays healthy: the item that dies is swapped in under its sinks.
    /// `stopAtDeath` is performed in the main-actor turn after the item died, so it cannot come after the revive.
    static func loopback(dies: Bool = true, escalates: Bool = true,
                         stopAtDeath: MidPlayFailureConfirmationTests.Stop? = nil) async throws -> DyingSession {
        let session = try DyingSession(dies: dies)
        var isUp = false
        defer { if !isUp { session.close() } }
        var options = LoadOptions()
        options.escalatesToSoftwarePath = escalates
        options.suppressDisplayCriteria = true
        _ = try await session.engine.load(
            source: .custom(DataIOReader(data: OneSecondGOPFixture.data), formatHint: "mp4"), options: options)
        try await session.waitUntilPlayed()
        #expect(session.engine.videoRoute == .loopback)
        let host = try #require(session.engine.nativeHost)
        host.swapItem(url: try session.playlistURL, startPosition: 0)
        host.play()
        #expect(!host.hasEverPlayed)
        // A stall just before the death opens a window in which the engine answers AVPlayer's stop with
        // play(), three times at most. Spent here, so the stop itself is what the session has to read.
        session.reassertObservation = host.$failureConfirmation.sink { [engine = session.engine] confirmation in
            if confirmation == .running { engine.stallRecoveryReasserts = AetherEngine.maxStallRecoveryReasserts }
        }
        try await session.waitUntilPlayed()
        session.watchForDeath(host, stop: stopAtDeath)
        if dies { session.refuseLaterSegments() }
        isUp = true
        return session
    }

    private func watchForDeath(_ host: NativeAVPlayerHost, stop: MidPlayFailureConfirmationTests.Stop? = nil) {
        deathObservation = host.$failureConfirmation.combineLatest(host.$timeControlStatus)
            .first { $0 == .running && $1 == .paused }
            .sink { [weak self, weak host] _ in
                // The next turn, when the engine's own sinks have seen it too.
                Task { @MainActor in
                    guard let self else { return }
                    self.itemAtDeath = host?.avPlayer.currentItem
                    if let stop { self.perform(stop) }
                }
            }
    }

    /// Withheld until the item has played, and refused only then. Refused from the start, they could fail
    /// the item before its first frame, since AVPlayer asks for them while it is still starting (AE#1325).
    private let laterSegments = (2..<SilentHLSFixture.segmentCount).map { "/s\($0).m4s" }

    private func refuseLaterSegments() { for path in laterSegments { origin.refuse(path) } }

    private var playlistURL: URL { get throws { try #require(URL(string: "\(origin.baseURL)/index.m3u8")) } }

    func loadRemote() async throws {
        let url = try playlistURL
        try await step("load") { _ = try await engine.load(url: url, options: LoadOptions(nativeRemoteHLS: true)) }
    }

    private func waitUntilPlayed() async throws {
        try await step("first play") {
            // An item AVPlayer refuses before its first frame never plays: say why instead of sitting out the limit.
            try await waitFor { [engine] in
                (engine.nativeHost?.hasEverPlayed == true && !phases.isEmpty)
                    || engine.nativeHost?.avPlayer.currentItem?.status == .failed
            }
            if engine.nativeHost?.hasEverPlayed != true { throw ItemRefused() }
        }
    }

    /// The item failed, AVPlayer stopped, and the engine has seen both.
    func waitUntilItemDied() async throws {
        try await step("item death") {
            try await waitFor { itemAtDeath != nil }
        }
    }

    /// The seek lands or gives up on its own time, before or after the failure is surfaced.
    func waitUntilFailedAndSeekEnded() async throws {
        try await step("failure surfaced and seek ended") {
            try await waitFor { [engine] in phases.contains(where: \.isError) && !engine.isSeeking }
        }
        #expect(engine.playbackPhase.isError, "\(phases)")
    }

    /// Names the step the test's time limit cut off. One CI run sat out its three minutes in here (AE#1325)
    /// and its log could not say where.
    private func step(_ name: String, _ body: () async throws -> Void) async throws {
        do { try await body() } catch {
            let host = engine.nativeHost
            let player = host?.avPlayer
            Issue.record("""
            stopped at "\(name)": \(error), phases \(phases), seeking \(engine.isSeeking), \
            phase \(engine.playbackPhase), state \(engine.state), buffering \(engine.isBuffering), \
            rolled \(engine.hasTransportRolled), host status \(host.map { "\($0.timeControlStatus.rawValue)" } ?? "-"), \
            played \(host?.hasEverPlayed ?? false), confirmation \(host.map { "\($0.failureConfirmation)" } ?? "no host"), \
            player status \(player?.timeControlStatus.rawValue ?? -1), \
            waiting for \(player?.reasonForWaitingToPlay?.rawValue ?? "nothing"), \
            item status \(player?.currentItem?.status.rawValue ?? -1), \
            item error \(player?.currentItem?.error.map { "\($0 as NSError)" } ?? "none"), clock \(player?.currentTime().seconds ?? -1)
            """)
            throw error
        }
    }

    private struct ItemRefused: Error {}

    var sawPaused: Bool { phases.contains(.paused) }

    func serveEverySegment() {
        for (name, data) in SilentHLSFixture.files { origin.serve("/\(name)", data, contentType: "video/mp4") }
    }

    /// The notification alone, on an item that goes on playing.
    func reportFailure() {
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification,
                                        object: engine.nativeHost?.avPlayer.currentItem)
    }

    func perform(_ stop: MidPlayFailureConfirmationTests.Stop) {
        switch stop {
        case .enginePause: engine.pause()
        case .engineToggle: engine.togglePlayPause()
        case .playerPause: engine.nativeHost?.avPlayer.pause()
        case .interruption: engine.noteAudioInterruptionBegan()
        case .routeRemoved: engine.noteOutputRouteRemoved()
        }
    }

    func close() {
        observation = nil
        reassertObservation = nil
        deathObservation = nil
        engine.stop()
        origin.stop()
    }
}

private extension PlaybackPhase {
    var isError: Bool { if case .error = self { true } else { false } }
}
