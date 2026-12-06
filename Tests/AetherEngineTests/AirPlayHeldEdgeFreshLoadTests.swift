import Foundation
import Testing
@testable import AetherEngine

/// AE#1213: a rebuild that does not come back with a backend keeps its external-playback edge held, and
/// the next host load settles it against the receiver route before it serves anything. A cast that ended
/// while its rebuild was superseded otherwise left `airPlayActive` true, and the next title was served on
/// the LAN address with the media playlist (SDR for an HDR title).
///
/// Structural, as `Issue227EveryRebuildHoldsTheEdgeTests`: the settle lives in a private path of a
/// `@MainActor` engine that needs an AirPlay route to exercise. What is pinned is the order the fix
/// depends on.
struct AirPlayHeldEdgeFreshLoadTests {

    private func engineSource() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AetherEngine/AetherEngine.swift")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The superseding host load enters while `sessionPreservingReloadInFlight` is still up, so the
    /// rebuild is told apart by a mark of its own. The mark is read before the entry's first throw, or
    /// a refused rebuild would leave it for the next host load to skip its settle.
    @Test("the load entry reads the rebuild mark first and settles before its session starts")
    func loadEntryReadsTheMarkFirst() throws {
        let text = try engineSource()
        let entry = try #require(text.range(of: "public func load(\n        source: MediaSource,"))
        let body = text[entry.lowerBound...]
        let mark = try #require(body.range(of: "let enteredAsRebuild = rebuildEnteringLoad"))
        let firstThrow = try #require(body.range(of: "throw CancellationError()"))
        let settle = try #require(body.range(of: "settleHeldExternalPlaybackEdgeBeforeFreshLoad(enteredAsRebuild: enteredAsRebuild)"))
        let session = try #require(body.range(of: "try await loadSession("))
        #expect(mark.lowerBound < firstThrow.lowerBound)
        #expect(settle.lowerBound < session.lowerBound)
        #expect(!text.contains("guard !sessionPreservingReloadInFlight, externalPlaybackEdgeHeld"))
    }

    @Test("the rebuild sets its mark right before its own load call")
    func rebuildMarksItsEntry() throws {
        let text = try engineSource()
        let reload = try #require(text.range(of: "public func reloadAtCurrentPosition() async throws {"))
        let body = text[reload.upperBound...]
        let mark = try #require(body.range(of: "rebuildEnteringLoad = true"))
        let load = try #require(body.range(of: "try await load(url: reopenURL,"))
        #expect(mark.lowerBound < load.lowerBound)
        // Nothing between the mark and the call may suspend, or a host load could enter first.
        #expect(!body[mark.upperBound..<load.lowerBound].contains("await"))
    }
}
