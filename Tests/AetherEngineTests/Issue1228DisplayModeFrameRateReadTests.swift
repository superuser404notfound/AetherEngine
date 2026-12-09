import AVFoundation
import Foundation
import Testing
@testable import AetherEngine

/// AE#1228: the display mode diagnostic read `currentVideoFrameRate` on the main actor 2.5 s into a
/// load, and while the item was still buffering the getter blocked the main thread for 3 to 4 s. The
/// read now waits for the player to actually play and runs off the main actor. A player that never
/// plays must never be read, and the wait must end on its own.
@Suite(.timeLimit(.minutes(3)))
@MainActor
struct Issue1228DisplayModeFrameRateReadTests {

    @Test func noPlayerAnswersNilAtOnce() async throws {
        let engine = try AetherEngine()
        let clock = ContinuousClock()
        let start = clock.now
        let rate = await engine.displayModeDiagnosticPlayerRate(gen: engine.loadGeneration)
        #expect(rate == nil)
        #expect(clock.now - start < .seconds(1))
    }

    @Test func aPausedPlayerIsNeverReadAndTheWaitEnds() async throws {
        let engine = try AetherEngine()
        let player = AVPlayer(url: URL(fileURLWithPath: "/nonexistent-ae1228.mp4"))
        engine.currentAVPlayer = player
        defer { engine.currentAVPlayer = nil }
        #expect(player.timeControlStatus != .playing)
        let clock = ContinuousClock()
        let start = clock.now
        let rate = await engine.displayModeDiagnosticPlayerRate(gen: engine.loadGeneration,
                                                                playWait: .milliseconds(600))
        #expect(rate == nil)
        #expect(clock.now - start < .seconds(5))
    }

    @Test func aNewLoadEndsTheWait() async throws {
        let engine = try AetherEngine()
        engine.currentAVPlayer = AVPlayer(url: URL(fileURLWithPath: "/nonexistent-ae1228.mp4"))
        defer { engine.currentAVPlayer = nil }
        let clock = ContinuousClock()
        let start = clock.now
        // A generation that is already stale stops the wait on its first check.
        let rate = await engine.displayModeDiagnosticPlayerRate(gen: engine.loadGeneration &+ 1)
        #expect(rate == nil)
        #expect(clock.now - start < .seconds(2))
    }

    @Test func noTracksAnswersNil() async {
        #expect(await AetherEngine.firstVideoFrameRate(of: UncheckedSendable([])) == nil)
    }
}
