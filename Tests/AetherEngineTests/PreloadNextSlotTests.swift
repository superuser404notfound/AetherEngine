import Testing
import Foundation
import Combine
@testable import AetherEngine

@Suite("Preload next slot (AE#1288)", .serialized)
@MainActor
struct PreloadNextSlotTests {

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

    private func item(_ token: String) -> PreloadItem {
        PreloadItem(url: URL(fileURLWithPath: "/tmp/\(token).flac"), token: token)
    }

    /// An engine holding a real audio-only VOD session (a generated FLAC, no autoplay).
    private func engineWithAudioSession() async throws -> AetherEngine {
        let url = try GaplessAudioFixture.writeFLAC(seconds: 2)
        let engine = try AetherEngine()
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        _ = try await engine.load(url: url, options: options)
        #expect(engine.playbackBackend == .audio)
        return engine
    }

    @Test("endOfItemAction maps every slot state", .timeLimit(.minutes(3)))
    func endOfItemActionTable() {
        #expect(AetherEngine.endOfItemAction(for: .none) == .publishEnded)
        #expect(AetherEngine.endOfItemAction(for: .failed(token: "a")) == .publishEnded)
        #expect(AetherEngine.endOfItemAction(for: .preparing(token: "a")) == .awaitPreparationThenAdvance)
        #expect(AetherEngine.endOfItemAction(for: .ready(token: "a", join: .gapless)) == .advance(.gapless))
        #expect(AetherEngine.endOfItemAction(for: .ready(token: "a", join: .fallback)) == .advance(.fallback))
    }

    @Test("preloadNext without an audio-only session fails", .timeLimit(.minutes(3)))
    func preloadNextOnNonAudioSessionFails() throws {
        let engine = try AetherEngine()
        engine.preloadNext(item("a"))
        #expect(engine.preloadedNext == .failed(token: "a"))
    }

    @Test("a second preload replaces the first", .timeLimit(.minutes(3)))
    func secondPreloadReplacesFirst() async throws {
        let engine = try await engineWithAudioSession()
        defer { engine.stop() }
        engine.preloadNext(item("a"))
        #expect(engine.preloadedNext == .preparing(token: "a"))
        engine.preloadNext(item("b"))
        #expect(engine.preloadedNext == .preparing(token: "b"))
    }

    @Test("cancelPreloadedNext clears the slot", .timeLimit(.minutes(3)))
    func cancelClearsSlot() async throws {
        let engine = try await engineWithAudioSession()
        defer { engine.stop() }
        engine.preloadNext(item("a"))
        engine.cancelPreloadedNext()
        #expect(engine.preloadedNext == .none)
    }

    @Test("load clears the slot", .timeLimit(.minutes(3)))
    func loadClearsSlot() async throws {
        let engine = try await engineWithAudioSession()
        defer { engine.stop() }
        engine.preloadNext(item("a"))
        let url = try GaplessAudioFixture.writeFLAC(seconds: 1)
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        _ = try await engine.load(url: url, options: options)
        #expect(engine.preloadedNext == .none)
    }

    @Test("a load that is still running has already cleared the slot", .timeLimit(.minutes(3)))
    func loadInFlightClearsSlot() async throws {
        let engine = try await engineWithAudioSession()
        defer { engine.stop() }
        engine.preloadNext(item("a"))
        let gate = Gate()
        defer { gate.release() }
        engine.beforeAudioHostBuildForTesting = { await gate.wait() }
        defer { engine.beforeAudioHostBuildForTesting = nil }
        let url = try GaplessAudioFixture.writeFLAC(seconds: 1)
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        options.preferredDecodePath = .software
        let task = Task { @MainActor in _ = try await engine.load(url: url, options: options) }
        while !gate.isWaiting { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(engine.preloadedNext == .none)
        engine.stop()
        gate.release()
        _ = try? await task.value
    }

    @Test("stop clears the slot", .timeLimit(.minutes(3)))
    func stopClearsSlot() async throws {
        let engine = try await engineWithAudioSession()
        engine.preloadNext(item("a"))
        engine.stop()
        #expect(engine.preloadedNext == .none)
    }

    @Test("advanceToPreloaded clears the slot and sends the token", .timeLimit(.minutes(3)))
    func advanceSendsToken() async throws {
        let engine = try await engineWithAudioSession()
        defer { engine.stop() }
        var seen: [String] = []
        let sub = engine.didAdvanceToPreloaded.sink { seen.append($0) }
        defer { sub.cancel() }
        engine.preloadNext(item("a"))
        engine.advanceToPreloaded(token: "a", generation: engine.loadGeneration)
        #expect(seen == ["a"])
        #expect(engine.preloadedNext == .none)
    }

    @Test("a load between scheduling and running drops the advance event", .timeLimit(.minutes(3)))
    func loadDuringAdvanceDropsEvent() async throws {
        let engine = try await engineWithAudioSession()
        defer { engine.stop() }
        var seen: [String] = []
        let sub = engine.didAdvanceToPreloaded.sink { seen.append($0) }
        defer { sub.cancel() }
        engine.preloadNext(item("a"))
        let scheduledAt = engine.loadGeneration
        let advance = Task { @MainActor in
            engine.advanceToPreloaded(token: "a", generation: scheduledAt)
        }
        let url = try GaplessAudioFixture.writeFLAC(seconds: 1)
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        _ = try await engine.load(url: url, options: options)
        await advance.value
        #expect(seen.isEmpty)
        #expect(engine.preloadedNext == .none)
    }

    @Test("a stale generation drops the advance and leaves the slot alone", .timeLimit(.minutes(3)))
    func staleGenerationDropsAdvance() async throws {
        let engine = try await engineWithAudioSession()
        defer { engine.stop() }
        var seen: [String] = []
        let sub = engine.didAdvanceToPreloaded.sink { seen.append($0) }
        defer { sub.cancel() }
        engine.preloadNext(item("a"))
        engine.advanceToPreloaded(token: "a", generation: engine.loadGeneration &- 1)
        #expect(seen.isEmpty)
        #expect(engine.preloadedNext == .preparing(token: "a"))
    }
}
