import Testing
import Foundation
import Combine
@testable import AetherEngine

/// AE#1288: who advances when the current audio-only item ends. Slot `.ready` or `.preparing` means the
/// engine moves on by itself; `.failed` or empty means `.ended` as before.
@Suite("Preload next at the end of the item (AE#1288)", .serialized)
@MainActor
struct PreloadNextEndOfItemTests {

    @MainActor
    private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var isWaiting = false
        func wait() async {
            if released { return }
            isWaiting = true
            await withCheckedContinuation { continuation = $0 }
        }
        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private final class StepLog: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [PreloadPreparationStep] = []
        func append(_ step: PreloadPreparationStep) { lock.lock(); steps.append(step); lock.unlock() }
        var all: [PreloadPreparationStep] { lock.lock(); defer { lock.unlock() }; return steps }
    }

    /// What the engine published, collected from its publishers.
    @MainActor
    private final class Recorder {
        var advanced: [String] = []
        var failedAdvances: [String] = []
        var states: [PlaybackState] = []
        /// `loadedURL` and `state` as a sink of the event reads them.
        var urlAtAdvance: URL?
        var stateAtAdvance: PlaybackState?
        var cancellables = Set<AnyCancellable>()
        init(_ engine: AetherEngine) {
            engine.didAdvanceToPreloaded.sink { [unowned self, unowned engine] token in
                if self.advanced.isEmpty { self.advancedAt = .now }
                self.advanced.append(token)
                self.urlAtAdvance = engine.loadedURL
                self.stateAtAdvance = engine.state
            }.store(in: &cancellables)
            engine.$state.sink { [unowned self, unowned engine] in
                self.states.append($0)
                guard $0 == .ended else { return }
                guard let advancedAt = self.advancedAt else { self.endedInPlaceOfHandover = true; return }
                // The next item's own end stands at its end (the clock reads its length) and, played at
                // 1x, comes no sooner than its length after the handover. Either is enough: the FFmpeg
                // host publishes the advance off a 0.25 s main run loop timer, so a stalled main actor
                // can deliver it late, even after the item ran out. A stale end of the item that was
                // handed over has neither.
                let length = engine.duration
                let played = advancedAt.duration(to: .now) / .seconds(1)
                let ranOut = length > 0 && (engine.currentTime >= length * 0.75 || played >= length * 0.75)
                if !ranOut { self.endedInPlaceOfHandover = true }
            }.store(in: &cancellables)
            engine.didFailAdvanceToPreloaded.sink { [unowned self] in self.failedAdvances.append($0) }
                .store(in: &cancellables)
        }
        private var advancedAt: ContinuousClock.Instant?
        private var endedInPlaceOfHandover = false
        /// An end that is not the next item running out after it played: the current item ended instead
        /// of handing over, or a stale end of it arrived after the handover. The next item's own end does
        /// not count, since a short fixture reaches it on its own when the full suite starves the main
        /// actor for a second between the advance and the check (AE#1325: `rebuildPreparesSlotAgain` read
        /// its 1 s item's end in about half the full runs).
        var ended: Bool { endedInPlaceOfHandover }
        /// Any end, the next item's own included.
        var sessionEnded: Bool { states.contains(.ended) }
        var failed: Bool { states.contains { if case .error = $0 { true } else { false } } }
    }

    private func session(_ url: URL, software: Bool = true, autoplay: Bool = false,
                         declaredDuration: Double? = nil) async throws -> AetherEngine {
        let engine = try AetherEngine()
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = autoplay
        options.declaredDurationSeconds = declaredDuration
        if software { options.preferredDecodePath = .software }
        _ = try await engine.load(url: url, options: options)
        #expect(engine.playbackBackend == .audio)
        return engine
    }

    private func settled(_ engine: AetherEngine, token: String) async throws {
        try await waitFor { engine.preloadedNext != .preparing(token: token) }
    }

    // MARK: - Review Focus 5

    @Test("failedPreloadEndsAsToday: a failed slot at the end gives .ended and no event", .timeLimit(.minutes(3)))
    func failedPreloadEndsAsToday() async throws {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 1))
        defer { engine.stop() }
        let rec = Recorder(engine)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).flac")
        engine.preloadNext(PreloadItem(url: missing, token: "b"))
        try await settled(engine, token: "b")
        #expect(engine.preloadedNext == .failed(token: "b"))
        engine.play()
        try await waitFor { rec.ended || !rec.advanced.isEmpty }
        #expect(engine.state == .ended)
        #expect(rec.advanced.isEmpty)
    }

    @Test("preparingAtEndWaitsThenAdvances: .loading while the preparation runs, then one advance",
          .timeLimit(.minutes(3)))
    func preparingAtEndWaitsThenAdvances() async throws {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 1))
        defer { engine.stop() }
        let rec = Recorder(engine)
        let gate = Gate()
        defer { gate.release() }
        engine.beforePreloadPreparationSettlesForTesting = { await gate.wait() }
        let nextURL = try GaplessAudioFixture.writeFLAC(seconds: 1)
        engine.preloadNext(PreloadItem(url: nextURL, token: "b"))
        try await waitFor { gate.isWaiting }
        engine.play()
        try await waitFor { engine.state == .loading || rec.ended }
        #expect(!rec.ended)
        #expect(engine.preloadedNext == .preparing(token: "b"))
        gate.release()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        #expect(rec.urlAtAdvance == nextURL)
        #expect(engine.state == .playing)
        #expect(!rec.ended)
    }

    @Test("pausedWhilePreparingResumesIntoNext: a pause in the wait loads the next item paused, play continues there",
          .timeLimit(.minutes(3)))
    func pausedWhilePreparingResumesIntoNext() async throws {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 1))
        defer { engine.stop() }
        let rec = Recorder(engine)
        let gate = Gate()
        defer { gate.release() }
        engine.beforePreloadPreparationSettlesForTesting = { await gate.wait() }
        // 6 s, so it still plays when the last check runs. A 2 s item had ended there in a full-suite run.
        let nextURL = try GaplessAudioFixture.writeFLAC(seconds: 6)
        engine.preloadNext(PreloadItem(url: nextURL, token: "b"))
        try await waitFor { gate.isWaiting }
        engine.play()
        try await waitFor { engine.state == .loading || rec.ended }
        engine.pause()
        // A pause does not end the wait, and a play() during it does not claim the ended item plays.
        #expect(engine.state == .loading)
        gate.release()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        try await waitFor { engine.state == .paused }
        #expect(engine.loadedURL == nextURL)
        engine.play()
        #expect(engine.state == .playing)
        try await waitFor { engine.currentTime > 0.3 }
        #expect(engine.loadedURL == nextURL)
        #expect(!rec.ended)
        #expect(rec.advanced == ["b"])
    }

    // MARK: - Fallback

    @Test("fallbackAdvanceLoadsThenFires: the engine loads the item with its URL, headers and gain, then fires",
          .timeLimit(.minutes(3)))
    func fallbackAdvanceLoadsThenFires() async throws {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 1), software: false)
        defer { engine.stop() }
        let rec = Recorder(engine)
        let nextURL = try GaplessAudioFixture.writeWAV(seconds: 1)
        let headers = ["Authorization": "Bearer b"]
        engine.preloadNext(PreloadItem(url: nextURL, token: "b", httpHeaders: headers, normalizationGainDB: -3,
                                       nowPlayingInfo: ["title": "B"]))
        try await settled(engine, token: "b")
        #expect(engine.preloadedNext == .ready(token: "b", join: .fallback))
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        // The event came after the load returned, so the engine already describes the new item.
        #expect(rec.urlAtAdvance == nextURL)
        #expect(rec.stateAtAdvance == .playing)
        #expect(engine.audioAVPlayerActive)
        #expect(engine.loadedOptions.httpHeaders == headers)
        #expect(engine.loadedOptions.normalizationGainDB == -3)
        #expect(engine.pendingAudioNowPlayingInfo["title"] as? String == "B")
        #expect(!rec.ended)
        #expect(engine.preloadedNext == .none)
    }

    @Test("fallbackLoadFailurePublishesError: a fallback load that throws publishes .error, slot .failed, no event",
          .timeLimit(.minutes(3)))
    func fallbackLoadFailurePublishesError() async throws {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 1), software: false)
        defer { engine.stop() }
        let rec = Recorder(engine)
        let nextURL = try GaplessAudioFixture.writeWAV(seconds: 1)
        engine.preloadNext(PreloadItem(url: nextURL, token: "b"))
        try await settled(engine, token: "b")
        #expect(engine.preloadedNext == .ready(token: "b", join: .fallback))
        // Gone between the preparation and the end, like an expired link.
        try FileManager.default.removeItem(at: nextURL)
        engine.play()
        try await waitFor { rec.failed || rec.ended || !rec.advanced.isEmpty }
        #expect(rec.failed)
        #expect(engine.preloadedNext == .failed(token: "b"))
        #expect(rec.advanced.isEmpty)
        #expect(!rec.ended)
        #expect(rec.failedAdvances == ["b"])
    }

    @Test("a preparation that fails while the current item plays sends no failed advance",
          .timeLimit(.minutes(3)))
    func midItemPreparationFailureSendsNoFailedAdvance() async throws {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 1))
        defer { engine.stop() }
        let rec = Recorder(engine)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).flac")
        engine.preloadNext(PreloadItem(url: missing, token: "b"))
        try await settled(engine, token: "b")
        #expect(engine.preloadedNext == .failed(token: "b"))
        #expect(rec.failedAdvances.isEmpty)
        // The end that follows is an ordinary end, not a failed advance.
        engine.play()
        try await waitFor { rec.ended || !rec.advanced.isEmpty }
        #expect(rec.ended)
        #expect(rec.failedAdvances.isEmpty)
        #expect(rec.advanced.isEmpty)
    }

    @Test("a fallback outcome warms the item again, a gapless one does not", .timeLimit(.minutes(3)))
    func fallbackOutcomeRewarms() async throws {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 2), software: false)
        defer { engine.stop() }
        let log = StepLog()
        engine.preloadPreparationObserverForTesting = { log.append($0) }
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeWAV(seconds: 1), token: "b"))
        try await settled(engine, token: "b")
        #expect(engine.preloadedNext == .ready(token: "b", join: .fallback))
        try await waitFor { log.all.contains(.fallbackRewarmStarted(token: "b")) }
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "c"))
        try await settled(engine, token: "c")
        #expect(engine.preloadedNext == .ready(token: "c", join: .gapless))
        #expect(!log.all.contains(.fallbackRewarmStarted(token: "c")))
    }

    // MARK: - Refused join

    @Test("a gapless item the host did not take at the end is loaded, not ended", .timeLimit(.minutes(3)))
    func refusedGaplessJoinFallsBack() async throws {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 1))
        defer { engine.stop() }
        let rec = Recorder(engine)
        let nextURL = try GaplessAudioFixture.writeFLAC(seconds: 1)
        engine.preloadNext(PreloadItem(url: nextURL, token: "b"))
        try await settled(engine, token: "b")
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        // The host loses the item (as a refused join leaves it) while the engine still holds the handover.
        engine.audioHost?.clearNextSource()?.close()
        #expect(engine.audioJoinHandover?.item.token == "b")
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        #expect(rec.urlAtAdvance == nextURL)
        #expect(!rec.ended)
    }

    @Test("a seek into the middle of a raw MP3 with a staged item plays on there, no early advance",
          .timeLimit(.minutes(3)))
    func midItemSeekNeverAdvancesEarly() async throws {
        let engine = try await session(try GaplessAudioFixture.writeSilentMP3(seconds: 8))
        defer { engine.stop() }
        let rec = Recorder(engine)
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 2, channels: 1), token: "b"))
        try await settled(engine, token: "b")
        engine.play()
        try await waitFor { engine.currentTime > 0.3 }
        await engine.seek(to: 4)
        // A seek that landed at 0 s on the item's clock read the rest of the file as played, and the end
        // of file it hit started the join within a few hundred ms.
        try await Task.sleep(for: .milliseconds(1500))
        #expect(rec.advanced.isEmpty)
        #expect(!rec.ended)
        #expect(engine.currentTime > 3.5 && engine.currentTime < 7.5, "currentTime \(engine.currentTime)")
    }

    @Test("an item on another audio route is staged as a fallback and loaded at the end",
          .timeLimit(.minutes(3)), arguments: [0, 1])
    func otherRouteStagesFallback(variant: Int) async throws {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 2))
        defer { engine.stop() }
        let rec = Recorder(engine)
        let host = try #require(engine.audioHost)
        // The playing FLAC decodes on `.pcm` without the Atmos activator. One variant only changes the
        // activator need, the other the route.
        host.joinRouteOverrideForTesting = variant == 0 ? (.pcm, true) : (.compressedEAC3JOC, false)
        let nextURL = try GaplessAudioFixture.writeFLAC(seconds: 1)
        engine.preloadNext(PreloadItem(url: nextURL, token: "b"))
        // The engine takes the item back in the same main-actor turn the build lands in, so a pending item
        // that stays built means the host kept it.
        try await waitFor {
            engine.preloadedNext == .ready(token: "b", join: .fallback) || host.pendingNextIsBuiltForTesting
        }
        #expect(engine.preloadedNext == .ready(token: "b", join: .fallback))
        #expect(engine.audioJoinHandover == nil)
        #expect(!host.hasPendingNextForTesting)
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        #expect(rec.urlAtAdvance == nextURL)
        #expect(host.joinCommitsForTesting == 0)
        #expect(!rec.ended)
    }

    @Test("an item on an origin that takes one request at a time is not probed and loads at the end",
          .timeLimit(.minutes(3)))
    func serialOriginStagesFallbackWithoutRequests() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/next.flac", try Data(contentsOf: try GaplessAudioFixture.writeFLAC(seconds: 1)),
                     contentType: "audio/flac")
        let nextURL = try #require(URL(string: "\(origin.baseURL)/next.flac"))
        OriginRequestBudget.shared.setHostLimit(1, for: nextURL)
        defer { OriginRequestBudget.shared.setHostLimit(nil, for: nextURL) }
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 1))
        defer { engine.stop() }
        let rec = Recorder(engine)
        let log = StepLog()
        engine.preloadPreparationObserverForTesting = { log.append($0) }
        #expect(engine.preloadNext(PreloadItem(url: nextURL, token: "b")))
        #expect(engine.preloadedNext == .ready(token: "b", join: .fallback))
        try await Task.sleep(for: .milliseconds(300))
        // No warm, no probe and no fallback rewarm.
        #expect(log.all.isEmpty)
        #expect(origin.requests(to: "/next.flac").isEmpty)
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        #expect(rec.urlAtAdvance == nextURL)
    }

    // MARK: - AVPlayer host

    @Test("an AVPlayer session joins the queued item with one event and no end", .timeLimit(.minutes(3)))
    func avPlayerJoinAdvancesWithoutEnd() async throws {
        let engine = try await session(try GaplessAudioFixture.writeWAV(seconds: 1), software: false)
        defer { engine.stop() }
        #expect(engine.audioAVPlayerActive)
        let rec = Recorder(engine)
        let host = try #require(engine.audioAVPlayerHost)
        let nextURL = try GaplessAudioFixture.writeWAV(seconds: 2)
        engine.preloadNext(PreloadItem(url: nextURL, token: "b", normalizationGainDB: -2,
                                       nowPlayingInfo: ["title": "B"]))
        try await settled(engine, token: "b")
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        try await waitFor { host.queuedItemForTesting != nil }
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        #expect(rec.urlAtAdvance == nextURL)
        #expect(rec.stateAtAdvance == .playing)
        #expect(engine.audioAVPlayerHost === host)
        #expect(engine.loadedOptions.normalizationGainDB == -2)
        #expect(engine.pendingAudioNowPlayingInfo["title"] as? String == "B")
        #expect(engine.preloadedNext == .none)
        #expect(!rec.ended)
        // The new item is the last one, so its end ends the session.
        try await waitFor { rec.sessionEnded }
        #expect(rec.advanced == ["b"])
    }

    @Test("an AVPlayer crossing describes the new item and drops the declared duration", .timeLimit(.minutes(3)))
    func avPlayerCrossingDescribesNewItem() async throws {
        let engine = try await session(try GaplessAudioFixture.writeWAV(seconds: 1, title: "A"), software: false,
                                       declaredDuration: 1)
        defer { engine.stop() }
        #expect(engine.audioAVPlayerActive)
        #expect(engine.metadata?.title == "A")
        let rec = Recorder(engine)
        let host = try #require(engine.audioAVPlayerHost)
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeWAV(seconds: 3, title: "B"), token: "b"))
        try await settled(engine, token: "b")
        try await waitFor { host.queuedItemForTesting != nil }
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        #expect(engine.metadata?.title == "B")
        #expect(engine.sourceContainerFormat == "wav")
        #expect(engine.loadedOptions.declaredDurationSeconds == nil)
        // The promoted item's status observer reports readyToPlay again. Its duration must stand.
        try await waitFor { engine.currentTime > 0.6 || rec.sessionEnded }
        #expect(abs(engine.duration - 3) < 0.05)
    }

    @Test("cancelPreloadedNext takes a queued AVPlayer item back", .timeLimit(.minutes(3)))
    func avPlayerCancelRemovesQueuedItem() async throws {
        let engine = try await session(try GaplessAudioFixture.writeWAV(seconds: 3), software: false)
        defer { engine.stop() }
        let host = try #require(engine.audioAVPlayerHost)
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeWAV(seconds: 1), token: "b"))
        try await settled(engine, token: "b")
        try await waitFor { host.queuedItemForTesting != nil }
        #expect(engine.cancelPreloadedNext())
        #expect(host.queuedItemForTesting == nil)
        #expect(host.avPlayer.items().count == 1)
        #expect(engine.preloadedNext == .none)
    }

    // MARK: - Rebuild (open item 2)

    @Test("a session rebuild prepares the slot's item again for the new host", .timeLimit(.minutes(3)))
    func rebuildPreparesSlotAgain() async throws {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 2))
        defer { engine.stop() }
        let rec = Recorder(engine)
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "b"))
        try await settled(engine, token: "b")
        #expect(engine.audioHost?.hasPendingNextForTesting == true)
        let before = engine.audioHost
        try await engine.reloadAtCurrentPosition()
        #expect(engine.audioHost !== before)
        try await settled(engine, token: "b")
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        #expect(engine.audioHost?.hasPendingNextForTesting == true)
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        #expect(!rec.ended)
    }

    // MARK: - The turn between the end and the fallback load

    /// A FLAC session on the FFmpeg host with a WAV item ready as a fallback.
    private func fallbackReadySession() async throws -> (AetherEngine, URL) {
        let engine = try await session(try GaplessAudioFixture.writeFLAC(seconds: 1), software: false)
        let nextURL = try GaplessAudioFixture.writeWAV(seconds: 2)
        engine.preloadNext(PreloadItem(url: nextURL, token: "b", nowPlayingInfo: ["title": "B"]))
        try await settled(engine, token: "b")
        #expect(engine.preloadedNext == .ready(token: "b", join: .fallback))
        return (engine, nextURL)
    }

    @Test("stopRightAfterEndCancelsFallback: a stop before the fallback's turn keeps it from loading",
          .timeLimit(.minutes(3)))
    func stopRightAfterEndCancelsFallback() async throws {
        let (engine, nextURL) = try await fallbackReadySession()
        defer { engine.stop() }
        let rec = Recorder(engine)
        engine.beforeFallbackAdvanceRunsForTesting = { engine.stop() }
        engine.play()
        try await waitFor { engine.state == .idle }
        let advanced = try await waitFor(upTo: .seconds(2)) { !rec.advanced.isEmpty || engine.state != .idle }
        #expect(!advanced)
        #expect(engine.state == .idle)
        #expect(engine.loadedURL != nextURL)
        #expect(engine.pendingAudioNowPlayingInfo["title"] as? String != "B")
    }

    @Test("hostLoadRightAfterEndWins: a host load in the fallback's turn wins and no event fires",
          .timeLimit(.minutes(3)))
    func hostLoadRightAfterEndWins() async throws {
        let (engine, nextURL) = try await fallbackReadySession()
        defer { engine.stop() }
        let rec = Recorder(engine)
        let hostURL = try GaplessAudioFixture.writeFLAC(seconds: 2)
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        let hostLoaded = Box<Bool>()
        engine.beforeFallbackAdvanceRunsForTesting = {
            _ = try? await engine.load(url: hostURL, options: options)
            hostLoaded.value = true
        }
        engine.play()
        try await waitFor { hostLoaded.value == true }
        let advanced = try await waitFor(upTo: .seconds(2)) { !rec.advanced.isEmpty }
        #expect(!advanced)
        #expect(engine.loadedURL == hostURL)
        #expect(engine.loadedURL != nextURL)
        #expect(!rec.ended)
    }

    @Test("pauseInFallbackHopLoadsPaused: a pause in the fallback's turn loads the next item paused",
          .timeLimit(.minutes(3)))
    func pauseInFallbackHopLoadsPaused() async throws {
        let (engine, nextURL) = try await fallbackReadySession()
        defer { engine.stop() }
        let rec = Recorder(engine)
        engine.beforeFallbackAdvanceRunsForTesting = { engine.pause() }
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        try await waitFor { engine.state == .paused }
        #expect(engine.loadedURL == nextURL)
        #expect(!rec.ended)
    }

    @MainActor
    private final class Box<T> { var value: T? }

    @Test("a cancel in the fallback's turn is refused and the staged item still plays",
          .timeLimit(.minutes(3)))
    func cancelInFallbackHopIsRefused() async throws {
        let (engine, nextURL) = try await fallbackReadySession()
        defer { engine.stop() }
        let rec = Recorder(engine)
        let result = Box<Bool>()
        engine.beforeFallbackAdvanceRunsForTesting = { result.value = engine.cancelPreloadedNext() }
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(result.value == false)
        #expect(rec.advanced == ["b"])
        #expect(engine.loadedURL == nextURL)
        #expect(!rec.ended)
    }

    @Test("a replacing preloadNext in the fallback's turn is refused and the staged item still plays",
          .timeLimit(.minutes(3)))
    func replaceInFallbackHopIsRefused() async throws {
        let (engine, nextURL) = try await fallbackReadySession()
        defer { engine.stop() }
        let rec = Recorder(engine)
        let otherURL = try GaplessAudioFixture.writeWAV(seconds: 1)
        let result = Box<Bool>()
        engine.beforeFallbackAdvanceRunsForTesting = {
            result.value = engine.preloadNext(PreloadItem(url: otherURL, token: "c"))
        }
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(result.value == false)
        #expect(rec.advanced == ["b"])
        #expect(engine.loadedURL == nextURL)
        #expect(!rec.ended)
    }

    @Test("an item queued after the AVPlayer end advances through the crossing, never hangs",
          .timeLimit(.minutes(3)))
    func enqueueInEndGapCrosses() async throws {
        let engine = try await session(try GaplessAudioFixture.writeWAV(seconds: 1), software: false)
        defer { engine.stop() }
        let rec = Recorder(engine)
        let host = try #require(engine.audioAVPlayerHost)
        AudioAVPlayerHost.enqueueIgnoresEndPositionForTesting = true
        defer { AudioAVPlayerHost.enqueueIgnoresEndPositionForTesting = false }
        let gate = Gate()
        defer { gate.release() }
        engine.beforePreloadPreparationSettlesForTesting = { await gate.wait() }
        // The end reached the host's handler. The preparation finishes now and queues the item behind
        // the finished one before the handler looks at the queue.
        host.beforeItemEndHandledForTesting = {
            host.beforeItemEndHandledForTesting = nil
            gate.release()
            try? await waitFor { host.queuedItemForTesting != nil }
        }
        defer { host.beforeItemEndHandledForTesting = nil }
        // Long enough that a main actor the full suite starves for a second cannot see it end before the
        // last check. At 1 s it did (`!rec.ended` failed once in a full run).
        let nextURL = try GaplessAudioFixture.writeWAV(seconds: 4)
        engine.preloadNext(PreloadItem(url: nextURL, token: "b"))
        try await waitFor { gate.isWaiting }
        let crossingsBefore = host.crossedIntoNext
        engine.play()
        try await waitFor { !rec.advanced.isEmpty || rec.ended || rec.failed }
        #expect(rec.advanced == ["b"])
        #expect(rec.urlAtAdvance == nextURL)
        // The crossing carried it, not a fallback load: same host, one crossing, still playing.
        #expect(host.crossedIntoNext == crossingsBefore + 1)
        #expect(engine.audioAVPlayerHost === host)
        #expect(rec.stateAtAdvance == .playing)
        // The first value is the subscription's replay of the paused mount, which may still read `.loading`.
        #expect(!rec.states.dropFirst().contains(.loading))
        try await waitFor { engine.currentTime > 0.2 }
        #expect(!rec.ended)
    }
}
