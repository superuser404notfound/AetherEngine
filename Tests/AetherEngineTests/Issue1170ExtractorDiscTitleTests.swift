import Foundation
import Testing
@testable import AetherEngine

/// AE#1170: the session's still extractor over a custom reader follows the selected disc title, and
/// every custom source recognizes its disc under a key of its own.
@Suite("Still extractor on a custom disc source", .serialized, .timeLimit(.minutes(3)))
struct Issue1170ExtractorDiscTitleTests {

    /// Two titles, each on a clip of its own. The longer one (00002) is the main title, so id 1 is 00001.
    private static func twoTitleFolder() -> BluRayFolderTests.MemoryFolder {
        let stream = TinyTransportStreamFixture.data
        return BluRayFolderTests.MemoryFolder([
            ("BDMV/PLAYLIST/00001.mpls", BluRayFolderTests.mpls([(id: "00001", inT: 0, outT: 900_000)])),
            ("BDMV/PLAYLIST/00002.mpls", BluRayFolderTests.mpls([(id: "00002", inT: 0, outT: 2_700_000)])),
            ("BDMV/STREAM/00001.m2ts", stream),
            ("BDMV/STREAM/00002.m2ts", stream),
        ])
    }

    private static func clipsOpened(selecting titleID: Int?) -> [String] {
        let folder = twoTitleFolder()
        let context = FrameDecodeContext(reader: folder, formatHint: nil, selectTitleID: titleID)
        // The tiny fixture may not decode to a still; the open has read the title's clip either way.
        try? context.ensureOpen()
        context.close()
        return folder.openedPaths.filter { $0.hasPrefix("BDMV/STREAM/") }
    }

    @Test("a disc folder opened for stills plays the selected title's clip")
    func selectedTitleClip() {
        let selected = Self.clipsOpened(selecting: 1)
        #expect(selected.contains("BDMV/STREAM/00001.m2ts"))
        #expect(!selected.contains("BDMV/STREAM/00002.m2ts"))
    }

    @Test("without a title the stills come from the main title, as before")
    func mainTitleClip() {
        let main = Self.clipsOpened(selecting: nil)
        #expect(main.contains("BDMV/STREAM/00002.m2ts"))
        #expect(!main.contains("BDMV/STREAM/00001.m2ts"))
    }

    @Test("each custom load recognizes its disc under its own key")
    @MainActor
    func customLoadsDoNotShareTheRecognitionKey() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(source: .custom(DataIOReader(data: try ProbeTestFixtures.combined()), formatHint: "mp4"))
        let first = try #require(engine.discRecognitionCacheKey)
        _ = try await engine.load(source: .custom(DataIOReader(data: try ProbeTestFixtures.combined()), formatHint: "mp4"))
        let second = try #require(engine.discRecognitionCacheKey)
        #expect(first != second)
        #expect(first != "aether-custom://source")
    }
}
