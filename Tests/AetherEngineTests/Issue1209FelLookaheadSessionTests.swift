#if DolbyVisionFelCurves
import Testing
import Foundation
import AetherLibavcodec
@testable import AetherEngine

/// AE#1209: the fold's two VideoToolbox sessions are open only while a fit decodes, so a film does not
/// carry a 4K and a 1080p session next to the player's own decoder from start to end.
@Suite("AE#1209 FEL lookahead sessions")
struct Issue1209FelLookaheadSessionTests {

    @Test("no decoder session stays open between fits, and the fits still land",
          .timeLimit(.minutes(3)),
          .enabled(if: HeavyDualLayerSuites.DoviFelRealFileTests.available("fel-clip-a.mkv"),
                   HeavyDualLayerSuites.DoviFelRealFileTests.needsClips))
    func sessionsCloseBetweenFits() throws {
        let demuxer = Demuxer()
        try demuxer.open(url: HeavyDualLayerSuites.DoviFelRealFileTests.url("fel-clip-a.mkv"))
        defer { demuxer.close() }
        let index = Int32(demuxer.videoStreamIndex)
        let stream = try #require(demuxer.stream(at: index))
        let lookahead = FelCurveLookahead(videoStreamIndex: index, stream: stream, framing: .lengthPrefixed(size: 4))
        var videoRead = 0
        var heldAfterAFit = false
        // Counted in video packets: a remux with several audio tracks hands out mostly audio.
        while videoRead < 600, let packet = try lookahead.next(read: {
            let p = try demuxer.readPacket()
            if let p, p.pointee.stream_index == index { videoRead += 1 }
            return p
        }) {
            if lookahead.scenesFitted > 0, lookahead.holdsDecoders { heldAfterAFit = true }
            var p: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&p)
        }
        lookahead.reset()
        #expect(lookahead.scenesFitted >= 2, "fits after the first one need the reopened sessions")
        #expect(lookahead.scenesFailed == 0)
        #expect(lookahead.state == .active)
        #expect(!heldAfterAFit)
    }
}
#endif
