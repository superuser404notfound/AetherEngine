#if DolbyVisionFelCurves
import Testing
import Foundation
import AetherLibavcodec
@testable import AetherEngine

/// AE#1158: the fold reports what it does, once per change, for `AetherEngine.dolbyVisionFoldState`.
@Suite("AE#1158 FEL fold state")
struct Issue1158FelFoldStateTests {

    @Test("a FEL reports active, paused on a display without Dolby Vision, and active again",
          .timeLimit(.minutes(3)),
          .enabled(if: HeavyDualLayerSuites.DoviFelRealFileTests.available("fel-clip-a.mkv"),
                   HeavyDualLayerSuites.DoviFelRealFileTests.needsClips))
    func reportsPauseAndResume() throws {
        let demuxer = Demuxer()
        try demuxer.open(url: HeavyDualLayerSuites.DoviFelRealFileTests.url("fel-clip-a.mkv"))
        defer { demuxer.close() }
        let index = Int32(demuxer.videoStreamIndex)
        let stream = try #require(demuxer.stream(at: index))
        var videoRead = 0
        var reported: [DolbyVisionFoldState] = []
        let lookahead = FelCurveLookahead(videoStreamIndex: index, stream: stream, framing: .lengthPrefixed(size: 4),
                                          foldIsUnseen: { videoRead >= 150 && videoRead < 450 },
                                          onState: { reported.append($0) })
        #expect(lookahead.state == nil)
        // Counted in video packets: a remux with several audio tracks hands out mostly audio.
        while videoRead < 600, let packet = try lookahead.next(read: {
            let p = try demuxer.readPacket()
            if let p, p.pointee.stream_index == index { videoRead += 1 }
            return p
        }) {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&p)
        }
        lookahead.reset()
        #expect(reported == [.active, .paused(.displayWithoutDolbyVision), .active])
        #expect(lookahead.state == .active)
    }

    @Test("a fold that starts unseen reports paused, never active first",
          .timeLimit(.minutes(3)),
          .enabled(if: HeavyDualLayerSuites.DoviFelRealFileTests.available("fel-clip-a.mkv"),
                   HeavyDualLayerSuites.DoviFelRealFileTests.needsClips))
    func startsPaused() throws {
        let demuxer = Demuxer()
        try demuxer.open(url: HeavyDualLayerSuites.DoviFelRealFileTests.url("fel-clip-a.mkv"))
        defer { demuxer.close() }
        let index = Int32(demuxer.videoStreamIndex)
        let stream = try #require(demuxer.stream(at: index))
        var reported: [DolbyVisionFoldState] = []
        let lookahead = FelCurveLookahead(videoStreamIndex: index, stream: stream, framing: .lengthPrefixed(size: 4),
                                          foldIsUnseen: { true }, onState: { reported.append($0) })
        while let packet = try lookahead.next(read: { try demuxer.readPacket() }) {
            let isVideo = packet.pointee.stream_index == index
            var p: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&p)
            if isVideo { break }
        }
        lookahead.reset()
        #expect(reported == [.paused(.displayWithoutDolbyVision)])
    }

    /// `mel-clip.mkv` next to the FEL clips: a Profile 7 MEL, not checked in either.
    @Test("a MEL reports not applicable and passes through",
          .timeLimit(.minutes(3)),
          .enabled(if: HeavyDualLayerSuites.DoviFelRealFileTests.available("mel-clip.mkv"),
                   "needs a Profile 7 MEL clip (not checked in): mel-clip.mkv in DV_FEL_TESTS_DIR"))
    func melIsNotApplicable() throws {
        let demuxer = Demuxer()
        try demuxer.open(url: HeavyDualLayerSuites.DoviFelRealFileTests.url("mel-clip.mkv"))
        defer { demuxer.close() }
        let index = Int32(demuxer.videoStreamIndex)
        let stream = try #require(demuxer.stream(at: index))
        var reported: [DolbyVisionFoldState] = []
        let lookahead = FelCurveLookahead(videoStreamIndex: index, stream: stream, framing: .lengthPrefixed(size: 4),
                                          onState: { reported.append($0) })
        for _ in 0..<200 {
            guard let packet = try lookahead.next(read: { try demuxer.readPacket() }) else { break }
            var p: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&p)
        }
        lookahead.reset()
        #expect(reported == [.notApplicable])
    }
}
#endif
