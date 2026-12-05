import Foundation
import Testing
import AetherLibavformat
import AetherLibavutil
import AetherLibavcodec
@testable import AetherEngine

/// AE#1174 (samimt55): a host drawing ASS itself (`preserveASSMarkup`) got the lines of a dense
/// typeset passage after their display time. The drainer decodes at most 256 packets per 0.5 s
/// tick, about 512 a second, and 60 events a frame is about 1,440. A tick the cap cut short now
/// runs again at once while its cursor is short of the playhead plus a horizon.
@MainActor
struct Issue1174DrainCatchUpTests {

    private static let horizon = AetherEngine.subtitleDrainCatchUpHorizonSeconds

    @Test("a capped batch behind the horizon catches up")
    func cappedBehindHorizonCatchesUp() {
        #expect(SubtitleOverlayDrainer.needsCatchUp(
            decodeEnd: 256, batchEnd: 256, count: 3000, gapHeld: false,
            lastDecodedPts: 4, playhead: 2, horizon: Self.horizon))
    }

    @Test("a capped batch past the horizon waits for the next beat")
    func cappedPastHorizonWaits() {
        #expect(!SubtitleOverlayDrainer.needsCatchUp(
            decodeEnd: 256, batchEnd: 256, count: 3000, gapHeld: false,
            lastDecodedPts: 12.5, playhead: 2, horizon: Self.horizon))
    }

    @Test("a window decoded whole does not chain")
    func wholeWindowDoesNotChain() {
        #expect(!SubtitleOverlayDrainer.needsCatchUp(
            decodeEnd: 40, batchEnd: 40, count: 40, gapHeld: false,
            lastDecodedPts: 1, playhead: 2, horizon: Self.horizon))
    }

    @Test("a harvest hole stops the chain: the store has nothing to give until it fills")
    func gapHoldDoesNotChain() {
        #expect(!SubtitleOverlayDrainer.needsCatchUp(
            decodeEnd: 100, batchEnd: 256, count: 3000, gapHeld: true,
            lastDecodedPts: 1, playhead: 2, horizon: Self.horizon))
        #expect(!SubtitleOverlayDrainer.needsCatchUp(
            decodeEnd: 0, batchEnd: 256, count: 3000, gapHeld: false,
            lastDecodedPts: 1, playhead: 2, horizon: Self.horizon))
    }

    /// The report's shape through the real tick: 60 events a frame at 24 fps for 15 s. Before, one
    /// request decoded 256 packets and the rest waited for the 0.5 s loop, which never caught up.
    @Test("one request drains a dense passage to the horizon and leaves the rest to the beats",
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
        while let pending = engine.subtitleDrainTickInFlight { await pending.value }

        let cursor = try #require(engine.subtitleDrainCursors[.primary]?.lastDecodedPts)
        #expect(cursor >= Self.horizon, "the passage is decoded at least to the horizon")
        #expect(cursor < 15 - 1, "the rest of the window is left to the loop's beats")
        let due = engine.subtitleCues.filter { $0.startTime < Self.horizon }.count
        #expect(due == Int(Self.horizon * 24) * 60, "every line up to the horizon is published")
    }
}
