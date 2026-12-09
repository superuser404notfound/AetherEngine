import AVFoundation
import Foundation
import Testing
@testable import AetherEngine

/// The display mode diagnostic reads `currentVideoFrameRate`, whose getter can block for seconds while
/// an item comes up. It must read only once the player has played for a moment, never on the main
/// thread, and give up on its own when playback never settles.
// Serialized: `oneReadInFlight` holds the process-wide read lock, which would starve the other tests.
@Suite(.serialized, .timeLimit(.minutes(3)))
@MainActor
struct DisplayModeDiagnosticFrameRateReadTests {

    /// Counts reads and notes whether any ran on the main thread.
    final class ReadProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        private var onMain = false
        func record() { lock.lock(); reads += 1; if Thread.isMainThread { onMain = true }; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
        var sawMainThread: Bool { lock.lock(); defer { lock.unlock() }; return onMain }
    }

    nonisolated static func block(_ semaphore: DispatchSemaphore) { semaphore.wait() }

    static func engineWithPlayer() throws -> AetherEngine {
        let engine = try AetherEngine()
        engine.currentAVPlayer = AVPlayer(url: URL(fileURLWithPath: "/nonexistent-display-mode-check.mp4"))
        return engine
    }

    @Test("AE#1228: no player answers nil at once")
    func noPlayerAnswersNil() async throws {
        let engine = try AetherEngine()
        let probe = ReadProbe()
        let rate = await engine.displayModeDiagnosticPlayerRate(
            gen: engine.loadGeneration, read: { _ in probe.record(); return 30 })
        #expect(rate == nil)
        #expect(probe.count == 0)
    }

    @Test("AE#1228: a player that never plays is never read, and the wait ends")
    func neverPlayingIsNeverRead() async throws {
        let engine = try Self.engineWithPlayer()
        defer { engine.currentAVPlayer = nil }
        let probe = ReadProbe()
        let rate = await engine.displayModeDiagnosticPlayerRate(
            gen: engine.loadGeneration, playWait: .milliseconds(600),
            isPlaying: { _ in false }, read: { _ in probe.record(); return 30 })
        #expect(rate == nil)
        #expect(probe.count == 0)
    }

    @Test("AE#1228: settled playback is read once, off the main thread")
    func settledPlaybackIsReadOffMain() async throws {
        let engine = try Self.engineWithPlayer()
        defer { engine.currentAVPlayer = nil }
        let probe = ReadProbe()
        let rate = await engine.displayModeDiagnosticPlayerRate(
            gen: engine.loadGeneration, settle: .milliseconds(300),
            isPlaying: { _ in true }, read: { _ in probe.record(); return 23.976 })
        #expect(rate == 23.976)
        #expect(probe.count == 1)
        #expect(!probe.sawMainThread)
    }

    @Test("AE#1228: a stall restarts the settle, so a flicker of playing is not read")
    func aStallRestartsTheSettle() async throws {
        let engine = try Self.engineWithPlayer()
        defer { engine.currentAVPlayer = nil }
        let probe = ReadProbe()
        var polls = 0
        // Playing on every other poll never stays up for the settle.
        let rate = await engine.displayModeDiagnosticPlayerRate(
            gen: engine.loadGeneration, playWait: .seconds(2), settle: .milliseconds(400),
            isPlaying: { _ in polls += 1; return polls % 2 == 0 },
            read: { _ in probe.record(); return 30 })
        #expect(rate == nil)
        #expect(probe.count == 0)
    }

    @Test("AE#1228: a new load ends the wait without a read")
    func aNewLoadEndsTheWait() async throws {
        let engine = try Self.engineWithPlayer()
        defer { engine.currentAVPlayer = nil }
        let probe = ReadProbe()
        let rate = await engine.displayModeDiagnosticPlayerRate(
            gen: engine.loadGeneration &+ 1, settle: .zero,
            isPlaying: { _ in true }, read: { _ in probe.record(); return 30 })
        #expect(rate == nil)
        #expect(probe.count == 0)
    }

    @Test("AE#1228: a read still stuck in the getter keeps a second one out")
    func oneReadInFlight() async throws {
        let item = UncheckedSendable(AVPlayerItem(url: URL(fileURLWithPath: "/nonexistent-display-mode-check.mp4")))
        let release = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let first = Task.detached {
            await AetherEngine.readFrameRateOnce(item) { _ in entered.signal(); release.wait(); return 25 }
        }
        await Task.detached { Self.block(entered) }.value
        let second = await AetherEngine.readFrameRateOnce(item) { _ in 50 }
        #expect(second == nil)
        release.signal()
        #expect(await first.value == 25)
        #expect(await AetherEngine.readFrameRateOnce(item) { _ in 50 } == 50)
    }
}
