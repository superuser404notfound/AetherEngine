#if os(macOS)
import AVFoundation
import Foundation
import Testing
@testable import AetherEngine

private func fixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")
        .appendingPathComponent(name)
}

private func fixtureExists(_ name: String) -> Bool {
    FileManager.default.fileExists(atPath: fixtureURL(name).path)
}

/// AE#1223: on macOS the route is the routed player's own flag (`wirelessAirPlayRouteHolds`). A player is
/// routed only by a picker and a receiver, so the tests stand in for its flag
/// (`macPlayerExternalOverrideForTesting`) and drive the edges the KVO would deliver.
@MainActor
@Suite(.serialized)
struct MacAirPlayRouteTests {

    @Test("a cast that ends while its edge is held is caught when the hold settles",
          .enabled(if: fixtureExists("sdr-h264.mp4"), "run Scripts/fetch-fixtures.sh"))
    func anEndedCastIsCaughtAfterTheHold() async throws {
        defer { AetherEngine.macPlayerExternalOverrideForTesting = nil }
        let engine = try await playingEngine()
        defer { engine.stop() }
        let loopback = try #require(itemURL(engine))

        AetherEngine.macPlayerExternalOverrideForTesting = true
        engine.handleExternalPlaybackChange(active: true)
        #expect(engine.airPlayActive)
        if HLSLocalServer.localActiveIPAddress() != nil {
            #expect(itemURL(engine)?.host != loopback.host, "the receiver was handed the loopback")
        }

        // The user picks "This Mac" inside the swap hold: the edge is held, the flag already reads false.
        AetherEngine.macPlayerExternalOverrideForTesting = false
        engine.handleExternalPlaybackChange(active: false)
        #expect(engine.airPlayActive, "the edge inside the hold is held")
        try await waitFor { !engine.airPlayActive }
        try await waitFor { itemURL(engine)?.host == loopback.host }
    }

    @Test("a passing false edge inside the hold does not end a cast the player still holds",
          .enabled(if: fixtureExists("sdr-h264.mp4"), "run Scripts/fetch-fixtures.sh"))
    func aPassingEdgeKeepsTheCast() async throws {
        defer { AetherEngine.macPlayerExternalOverrideForTesting = nil }
        let engine = try await playingEngine()
        defer { engine.stop() }

        AetherEngine.macPlayerExternalOverrideForTesting = true
        engine.handleExternalPlaybackChange(active: true)
        let lan = itemURL(engine)
        engine.handleExternalPlaybackChange(active: false)
        try await Task.sleep(nanoseconds: UInt64((AetherEngine.airPlayItemSwapSettleSeconds + 1) * 1_000_000_000))
        #expect(engine.airPlayActive)
        #expect(itemURL(engine) == lan)
    }

    @Test("without a routed player a load serves the loopback")
    func noRouteNoLAN() throws {
        AetherEngine.macPlayerExternalOverrideForTesting = nil
        let engine = try AetherEngine()
        #expect(!engine.wirelessAirPlayRouteHolds)
    }

    private func playingEngine() async throws -> AetherEngine {
        let engine = try AetherEngine()
        engine.volume = 0
        _ = try await engine.load(url: fixtureURL("sdr-h264.mp4"), options: LoadOptions())
        #expect(engine.playbackBackend == .native)
        engine.play()
        try await waitFor { engine.currentTime > 0.5 }
        return engine
    }

    private func itemURL(_ engine: AetherEngine) -> URL? {
        (engine.currentAVPlayer?.currentItem?.asset as? AVURLAsset)?.url
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !condition() {
            guard Date() < deadline else {
                Issue.record("condition not met within 20 s")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
#endif
