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

/// AE#1223: on macOS the route is the player the picker routed. Inside the teardown window it holds while
/// that player is kept (`wirelessAirPlayRouteHolds`); after the hold it is the player's own flag
/// (`wirelessAirPlayRouteSettled`). A player is routed only by a picker and a receiver, so the tests stand
/// in for its flag (`playerExternalOverrideForTesting`) and drive the edges the KVO would deliver.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct MacAirPlayRouteTests {

    @Test("a cast that ends while its edge is held is caught when the hold settles",
          .enabled(if: fixtureExists("sdr-h264.mp4"), "run Scripts/fetch-fixtures.sh"))
    func anEndedCastIsCaughtAfterTheHold() async throws {
        let engine = try await playingEngine()
        defer { engine.stop() }
        let loopback = try #require(itemURL(engine))

        engine.playerExternalOverrideForTesting = true
        engine.handleExternalPlaybackChange(active: true)
        #expect(engine.airPlayActive)
        if HLSLocalServer.localActiveIPAddress() != nil {
            #expect(itemURL(engine)?.host != loopback.host, "the receiver was handed the loopback")
        }

        // The user picks "This Mac" inside the swap hold: the edge is held, the flag already reads false.
        engine.playerExternalOverrideForTesting = false
        engine.handleExternalPlaybackChange(active: false)
        #expect(engine.airPlayActive, "the edge inside the hold is held")
        try await waitFor { !engine.airPlayActive }
        try await waitFor { itemURL(engine)?.host == loopback.host }
    }

    @Test("a passing false edge inside the hold does not end a cast the player still holds",
          .enabled(if: fixtureExists("sdr-h264.mp4"), "run Scripts/fetch-fixtures.sh"))
    func aPassingEdgeKeepsTheCast() async throws {
        let engine = try await playingEngine()
        defer { engine.stop() }

        engine.playerExternalOverrideForTesting = true
        engine.handleExternalPlaybackChange(active: true)
        let lan = itemURL(engine)
        engine.handleExternalPlaybackChange(active: false)
        let ended = try await waitFor(upTo: .seconds(AetherEngine.airPlayItemSwapSettleSeconds + 1)) {
            !engine.airPlayActive || itemURL(engine) != lan
        }
        #expect(!ended, "a passing false edge ended a cast the player still holds")
    }

    @Test("a rebuild keeps the receiver's LAN address while the routed player's flag is down",
          .enabled(if: fixtureExists("sdr-h264.mp4"), "run Scripts/fetch-fixtures.sh"))
    func aRebuildKeepsTheLANAddress() async throws {
        let engine = try await playingEngine()
        defer { engine.stop() }
        let loopback = try #require(itemURL(engine))

        engine.playerExternalOverrideForTesting = true
        engine.handleExternalPlaybackChange(active: true)
        let lan = itemURL(engine)
        // The flag drops while the rebuild tears the item down (#227); the load must not read that as
        // the end of the cast, or the receiver is handed the loopback and the next edge rebuilds again.
        engine.playerExternalOverrideForTesting = false
        try await engine.reloadAtCurrentPosition()
        #expect(engine.airPlayActive, "the rebuild's load ended a cast the routed player still holds")
        if HLSLocalServer.localActiveIPAddress() != nil {
            #expect(itemURL(engine)?.host != loopback.host, "the rebuild handed the receiver the loopback")
            #expect(itemURL(engine)?.host == lan?.host)
        }
    }

    @Test("the route holds only while AirPlay is active on the player that was routed")
    func theLatchNeedsTheRoutedPlayer() {
        // Both players stay alive, or the second can reuse the first one's address.
        let routedPlayer = AVPlayer(), otherPlayer = AVPlayer()
        let routed = ObjectIdentifier(routedPlayer), other = ObjectIdentifier(otherPlayer)
        #expect(AetherEngine.playerRouteHolds(airPlayActive: true, routedPlayer: routed, hostPlayer: routed))
        #expect(!AetherEngine.playerRouteHolds(airPlayActive: true, routedPlayer: routed, hostPlayer: other))
        #expect(!AetherEngine.playerRouteHolds(airPlayActive: true, routedPlayer: routed, hostPlayer: nil))
        #expect(!AetherEngine.playerRouteHolds(airPlayActive: false, routedPlayer: routed, hostPlayer: routed))
        #expect(!AetherEngine.playerRouteHolds(airPlayActive: true, routedPlayer: nil, hostPlayer: routed))
        withExtendedLifetime((routedPlayer, otherPlayer)) {}
    }

    @Test("a fresh engine reads no route")
    func noRouteOnAFreshEngine() throws {
        let engine = try AetherEngine()
        #expect(!engine.wirelessAirPlayRouteHolds)
        #expect(!engine.wirelessAirPlayRouteSettled)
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
}
#endif
