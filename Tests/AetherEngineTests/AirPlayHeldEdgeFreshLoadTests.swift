import Foundation
import Testing
@testable import AetherEngine

/// AE#1213: a rebuild that does not come back on the native path keeps its external-playback edge
/// held, and only a later rebuild or item swap read it again. A cast that really ended while its rebuild
/// was superseded by a host load left `airPlayActive` true, and the next title was served on the LAN
/// address with the media playlist (SDR for an HDR title). Every host load now settles the held edge
/// against the receiver route first.
struct AirPlayHeldEdgeFreshLoadTests {

    @Test("a held edge is settled by the route: a receiver gone means a local load")
    func heldEdgeFollowsTheRoute() {
        #expect(!AetherEngine.airPlayActiveForFreshLoad(edgeHeld: true, airPlayActive: true, wirelessRoute: false))
        #expect(AetherEngine.airPlayActiveForFreshLoad(edgeHeld: true, airPlayActive: false, wirelessRoute: true))
        #expect(AetherEngine.airPlayActiveForFreshLoad(edgeHeld: true, airPlayActive: true, wirelessRoute: true))
    }

    @Test("without a held edge the last edge acted on stands")
    func noHeldEdgeKeepsState() {
        #expect(AetherEngine.airPlayActiveForFreshLoad(edgeHeld: false, airPlayActive: true, wirelessRoute: false))
        #expect(!AetherEngine.airPlayActiveForFreshLoad(edgeHeld: false, airPlayActive: false, wirelessRoute: true))
    }

    /// Structural, as `Issue227EveryRebuildHoldsTheEdgeTests`: the settle has to sit at the entry every
    /// host load passes, ahead of the session work that reads `airPlayActive`, and skip the engine's own
    /// rebuilds (they reconcile when they end).
    @Test("every load settles the held edge before its session starts, except the engine's own rebuilds")
    func loadEntrySettles() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AetherEngine/AetherEngine.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let entry = try #require(text.range(of: "public func load(\n        source: MediaSource,"))
        let body = text[entry.lowerBound...]
        let settle = try #require(body.range(of: "settleHeldExternalPlaybackEdgeBeforeFreshLoad()"))
        let session = try #require(body.range(of: "try await loadSession("))
        #expect(settle.lowerBound < session.lowerBound)
        let fn = try #require(text.range(of: "private func settleHeldExternalPlaybackEdgeBeforeFreshLoad() {"))
        #expect(text[fn.upperBound...].prefix(200).contains("guard !sessionPreservingReloadInFlight, externalPlaybackEdgeHeld"))
    }
}
