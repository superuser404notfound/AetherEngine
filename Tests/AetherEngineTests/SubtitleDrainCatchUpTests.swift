import Foundation
import Testing
import AetherLibavformat
import AetherLibavutil
import AetherLibavcodec
@testable import AetherEngine

/// A drain tick the per-tick cap cut short runs again at once while its cursor is short of the
/// playhead plus a horizon. Without it the cap was a ceiling of about 512 packets a second, below
/// what a dense typeset ASS passage needs (AE#1174).
@MainActor
struct SubtitleDrainCatchUpTests {

    private static let horizon = AetherEngine.subtitleDrainCatchUpHorizonSeconds

    @Test("AE#1174 a capped batch behind the horizon catches up", .timeLimit(.minutes(3)))
    func cappedBehindHorizonCatchesUp() {
        #expect(SubtitleOverlayDrainer.needsCatchUp(capped: true, lastDecodedPts: 4, playhead: 2,
                                                    horizon: Self.horizon))
    }

    @Test("AE#1174 a capped batch past the horizon waits for the next beat", .timeLimit(.minutes(3)))
    func cappedPastHorizonWaits() {
        #expect(!SubtitleOverlayDrainer.needsCatchUp(capped: true, lastDecodedPts: 12.5, playhead: 2,
                                                     horizon: Self.horizon))
    }

    @Test("AE#1174 a batch the cap did not end never chains", .timeLimit(.minutes(3)))
    func uncappedDoesNotChain() {
        #expect(!SubtitleOverlayDrainer.needsCatchUp(capped: false, lastDecodedPts: 1, playhead: 2,
                                                     horizon: Self.horizon))
    }

    @Test("AE#1174 one request drains a dense passage to the horizon and leaves the rest to the beats",
          .timeLimit(.minutes(3)))
    func densePassageThroughTheDrain() async throws {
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
        let frames = 15 * 24
        for frame in 0..<frames {
            let pts = Double(frame) / 24
            for event in 0..<60 {
                store.append(streamIndex: 0, ptsSeconds: pts, durationSeconds: 0.1,
                             payload: Data("f\(frame) e\(event)".utf8))
            }
        }
        // The reader has read the whole passage, so no stretch of it reads as a harvest hole.
        store.noteHarvestAnchor(.prefetch, at: 0)
        store.noteHarvestProgress(.prefetch, through: 15)
        engine.clock.sourceTime = 0
        engine.selectSubtitleTrack(index: 0)
        // Only the chain may move the cursor here, not the loop's 0.5 s beats.
        engine.subtitleDrainerTask?.cancel()
        try await waitFor { engine.subtitleDrainTickInFlight == nil && !engine.subtitleDrainTickRequested }

        let cursor = try #require(engine.subtitleDrainCursors[.primary]?.lastDecodedPts)
        #expect(cursor >= Self.horizon, "the passage is decoded at least to the horizon")
        #expect(cursor < 15 - 1, "the rest of the window is left to the loop's beats")
        let due = engine.subtitleCues.filter { $0.startTime < Self.horizon }.count
        #expect(due == Int(Self.horizon * 24) * 60, "every line up to the horizon is published")
    }
}
