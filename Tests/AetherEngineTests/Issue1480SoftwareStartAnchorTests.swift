import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import Foundation
import Testing
@testable import AetherEngine

/// AE#1480 (SuperHangman): a film resumed at 700.4 s on the software path, with a text track selected
/// while the load still ran. A later seek to 657.22 s showed no line until 684.684 s, the first one
/// already stored. The first drain tick had noted the pump at playhead 0, the next at 700.42, and the
/// ledger read that as one run over the whole film in front of the resume point.
@Suite("AE#1480: a resumed software load says where it starts reading", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct Issue1480SoftwareStartAnchorTests {

    @Test("the load anchors the ledger at its start position")
    func loadAnchorsAtItsStart() async throws {
        let file = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions()
        options.preferredDecodePath = .software
        _ = try await engine.load(url: file, startPosition: 2.0, options: options)
        #expect(engine.playbackBackend == .software)
        let store = try #require(engine.softwareSubtitlePacketStore)
        #expect(store.harvestCoverageSpans.map(\.from) == [2.0])
    }

    @Test("the lines between an earlier landing and the resume point are shown")
    func reportedSessionThroughTheDrain() async throws {
        let format = try #require(avformat_alloc_context())
        defer { avformat_free_context(format) }
        let stream = try #require(avformat_new_stream(format, nil))
        stream.pointee.time_base = AVRational(num: 1, den: 1_000)
        stream.pointee.codecpar.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
        stream.pointee.codecpar.pointee.codec_id = AV_CODEC_ID_SUBRIP

        let engine = try AetherEngine()
        defer { engine.clearSubtitle() }
        engine.loadedURL = URL(string: "https://example.invalid/movie.mkv")!
        let store = SubtitlePacketStore()
        engine.softwareSubtitlePacketStore = store
        engine.subtitleDrainDecoderFactoryForTesting = { index in
            index == 0 ? EmbeddedSubtitleDecoder(stream: stream, sourceVideoWidth: 1920,
                                                 sourceVideoHeight: 1080) : nil
        }
        func drain() async {
            engine.requestSubtitleDrainTick()
            while let pending = engine.subtitleDrainTickInFlight { await pending.value }
        }
        func harvest(_ pts: [Double]) {
            for time in pts {
                store.append(streamIndex: 0, ptsSeconds: time, durationSeconds: 1.5,
                             payload: Data("line at \(time)".utf8))
            }
        }

        // Selected during the load: the host has anchored the pump, its clock still reads 0.
        store.noteHarvestAnchor(.pump, at: 700.4)
        engine.clock.sourceTime = 0
        engine.selectSubtitleTrack(index: 0)
        await drain()
        harvest([684.684, 690, 702, 710, 716.508])
        engine.clock.sourceTime = 700.42
        await drain()
        engine.clock.sourceTime = 715.59
        await drain()

        // The seek back. Nothing between the landing and 684.684 has been read yet.
        store.noteHarvestAnchor(.pump, at: 657.22)
        engine.clock.sourceTime = 657.22
        await drain()
        let cursor = try #require(engine.subtitleDrainCursors[.primary])
        #expect(cursor.lastDecodedPts < 657.22, "the cursor waits in front of the stored lines")

        let missing: [Double] = [658.867, 662.496, 663.997, 667.376, 672.422, 677.636, 680.263]
        harvest(missing)
        for playhead in stride(from: 658.0, through: 682, by: 1) {
            engine.clock.sourceTime = playhead
            await drain()
        }
        let shown = Set(engine.subtitleCues.map { ($0.startTime * 1000).rounded() / 1000 })
        #expect(shown.isSuperset(of: missing))
    }
}
