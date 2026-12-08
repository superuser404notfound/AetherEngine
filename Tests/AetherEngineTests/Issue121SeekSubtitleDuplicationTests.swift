import Foundation
import CoreGraphics
import Testing
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// #121: rapid forward-then-backward seeking duplicated embedded SRT cues in the retained store.
///
/// On a seek the overlay drainer rebuilds the `EmbeddedSubtitleDecoder` (`.resetAndDecode`), which
/// restarts the decoder-local dedupe set (`seenKeys`) and cue-id counter (`nextCueID`) at zero. The
/// backscan then re-decodes cues that are still retained in `subtitleCues`, and the old insert always
/// appended text cues, so identical lines accumulated (4 -> 7 -> 11 in the report) and the fresh
/// decoder's reset ids collided with retained ids (`ForEach(id:)` "occurs multiple times").
///
/// The session-wide invariants belong at the retained-store insert funnel, not the ephemeral decoder:
/// `insertCueSorted(_:into:nextID:)` de-dupes a text cue already present with the same window+content
/// and stamps every materialized cue with a session-monotonic id.
struct Issue121SeekSubtitleDuplicationTests {

    private func textCue(id: Int, start: Double, end: Double, _ s: String,
                         placement: SubtitleTextPlacement? = nil) -> SubtitleCue {
        SubtitleCue(id: id, startTime: start, endTime: end, body: .text(s), placement: placement)
    }
    private func img() -> SubtitleCue.Body {
        let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return .image(SubtitleImage(cgImage: ctx.makeImage()!, position: .zero))
    }

    /// The exact report trace: 4 cues, seek re-decodes 3 of them with reset ids, then a backward seek
    /// re-decodes all 4. The retained count must stay at 4 rather than growing to 7 then 11.
    @Test("re-decoded retained text cues after a seek reset are not duplicated")
    func repdroCountStaysStable() {
        var cues: [SubtitleCue] = []
        var nextID = 0
        // First forward decode near the playhead (fresh decoder ids 0...3).
        for c in [textCue(id: 0, start: 4637.174, end: 4638.926, "Ils n'arretent pas le combat ?"),
                  textCue(id: 1, start: 4639.093, end: 4640.302, "Les plans dans les plans."),
                  textCue(id: 2, start: 4645.891, end: 4647.268, "Montre-moi qui tu es."),
                  textCue(id: 3, start: 4664.451, end: 4665.870, "Le voila !")] {
            AetherEngine.insertCueSorted(c, into: &cues, nextID: &nextID)
        }
        #expect(cues.count == 4)

        // Forward seek -> decoder rebuilt -> backscan re-emits the same lines with RESET ids 0,1,2.
        for c in [textCue(id: 0, start: 4639.093, end: 4640.302, "Les plans dans les plans."),
                  textCue(id: 1, start: 4645.891, end: 4647.268, "Montre-moi qui tu es."),
                  textCue(id: 2, start: 4664.451, end: 4665.870, "Le voila !")] {
            AetherEngine.insertCueSorted(c, into: &cues, nextID: &nextID)
        }
        #expect(cues.count == 4)

        // Backward seek -> another rebuild -> the whole retained window re-decodes with reset ids 0...3.
        for c in [textCue(id: 0, start: 4637.174, end: 4638.926, "Ils n'arretent pas le combat ?"),
                  textCue(id: 1, start: 4639.093, end: 4640.302, "Les plans dans les plans."),
                  textCue(id: 2, start: 4645.891, end: 4647.268, "Montre-moi qui tu es."),
                  textCue(id: 3, start: 4664.451, end: 4665.870, "Le voila !")] {
            AetherEngine.insertCueSorted(c, into: &cues, nextID: &nextID)
        }
        #expect(cues.count == 4)
    }

    /// Even when a seek lands in genuinely fresh territory (no content overlap to de-dupe), the
    /// reset decoder ids must not collide with retained cues: every id in the store stays unique.
    @Test("session ids stay unique across a decoder reset into fresh cues")
    func sessionIDsUniqueAcrossReset() {
        var cues: [SubtitleCue] = []
        var nextID = 0
        for c in [textCue(id: 0, start: 100, end: 101, "a"),
                  textCue(id: 1, start: 102, end: 103, "b"),
                  textCue(id: 2, start: 104, end: 105, "c"),
                  textCue(id: 3, start: 106, end: 107, "d")] {
            AetherEngine.insertCueSorted(c, into: &cues, nextID: &nextID)
        }
        // Fresh region: different content, but decoder ids reset to 0,1,2.
        for c in [textCue(id: 0, start: 200, end: 201, "e"),
                  textCue(id: 1, start: 202, end: 203, "f"),
                  textCue(id: 2, start: 204, end: 205, "g")] {
            AetherEngine.insertCueSorted(c, into: &cues, nextID: &nextID)
        }
        let ids = cues.map(\.id)
        #expect(cues.count == 7)
        #expect(Set(ids).count == ids.count)
    }

    /// Two simultaneous speaker lines share a start/end but differ in text; both must survive.
    @Test("distinct simultaneous speaker lines at the same window are both kept")
    func distinctSimultaneousTextKept() {
        var cues: [SubtitleCue] = []
        var nextID = 0
        AetherEngine.insertCueSorted(textCue(id: 0, start: 100, end: 110, "left"), into: &cues, nextID: &nextID)
        AetherEngine.insertCueSorted(textCue(id: 1, start: 100, end: 110, "right"), into: &cues, nextID: &nextID)
        #expect(cues.count == 2)
    }

    /// Stereo 3D ASS draws every line twice, once per eye: same window, same text, two `\pos`
    /// anchors. Only the placement tells the copies apart, so the store must keep both.
    @Test("the same line at two anchors in the same window is kept twice", .timeLimit(.minutes(3)))
    func sameTextTwoAnchorsKept() {
        var cues: [SubtitleCue] = []
        var nextID = 0
        let left = SubtitleTextPlacement(alignment: 2, position: CGPoint(x: 0.25, y: 0.96))
        let right = SubtitleTextPlacement(alignment: 2, position: CGPoint(x: 0.75, y: 0.96))
        AetherEngine.insertCueSorted(textCue(id: 0, start: 100, end: 110, "line", placement: left),
                                     into: &cues, nextID: &nextID)
        AetherEngine.insertCueSorted(textCue(id: 1, start: 100, end: 110, "line", placement: right),
                                     into: &cues, nextID: &nextID)
        #expect(cues.count == 2)
        #expect(Set(cues.compactMap { $0.placement?.position?.x }) == [0.25, 0.75])
    }

    /// A re-decode carries the placement it had the first time, so an anchored line still dedupes.
    @Test("a re-decoded anchored line is still a duplicate", .timeLimit(.minutes(3)))
    func anchoredReDecodeDeduped() {
        var cues: [SubtitleCue] = []
        var nextID = 0
        let left = SubtitleTextPlacement(alignment: 2, position: CGPoint(x: 0.25, y: 0.96))
        AetherEngine.insertCueSorted(textCue(id: 0, start: 100, end: 110, "line", placement: left),
                                     into: &cues, nextID: &nextID)
        AetherEngine.insertCueSorted(textCue(id: 0, start: 100, end: 110, "line", placement: left),
                                     into: &cues, nextID: &nextID)
        #expect(cues.count == 1)
    }

    /// The decoder's own dedupe (`seenKeys`) sits in front of the store and had the same blind spot:
    /// the second eye of a stereo 3D ASS line never reached the store at all.
    @Test("the decoder emits both eyes of a stereo 3D ASS line and still drops a re-emit",
          .timeLimit(.minutes(3)))
    func decoderKeepsBothAnchors() throws {
        var parOpt = avcodec_parameters_alloc()
        defer { avcodec_parameters_free(&parOpt) }
        let par = try #require(parOpt)
        par.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
        par.pointee.codec_id = AV_CODEC_ID_ASS
        let header = Array("[Script Info]\nScriptType: v4.00+\nPlayResX: 1920\nPlayResY: 1080\n".utf8)
        let extradata = try #require(av_mallocz(header.count + Int(AV_INPUT_BUFFER_PADDING_SIZE)))
        header.withUnsafeBytes { _ = memcpy(extradata, $0.baseAddress!, header.count) }
        par.pointee.extradata = extradata.assumingMemoryBound(to: UInt8.self)
        par.pointee.extradata_size = Int32(header.count)
        let decoder = try #require(EmbeddedSubtitleDecoder(codecpar: par, sourceVideoWidth: 1920,
                                                           sourceVideoHeight: 1080))

        // Matroska ASS payload: ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text.
        func decode(_ event: String) throws -> EmbeddedSubtitleDecoder.SubtitleEvent? {
            let bytes = Array(event.utf8)
            var pktOpt = av_packet_alloc()
            defer { av_packet_free(&pktOpt) }
            let pkt = try #require(pktOpt)
            #expect(av_new_packet(pkt, Int32(bytes.count)) == 0)
            bytes.withUnsafeBytes { _ = memcpy(pkt.pointee.data, $0.baseAddress, bytes.count) }
            pkt.pointee.pts = 1_000
            pkt.pointee.duration = 3_000
            return decoder.decode(packet: pkt, streamTimeBase: AVRational(num: 1, den: 1_000))
        }

        let left = try decode("0,0,Default,,0,0,0,,{\\an2\\pos(480,1040)}line")
        let right = try decode("1,0,Default,,0,0,0,,{\\an2\\pos(1440,1040)}line")
        let again = try decode("0,0,Default,,0,0,0,,{\\an2\\pos(480,1040)}line")

        #expect(left?.cues.first?.placement?.position?.x == 0.25)
        #expect(right?.cues.first?.placement?.position?.x == 0.75)
        #expect(again == nil)
    }

    /// A cue re-appearing at a NEW time (not a re-decode of the retained window) is a real new line
    /// and must be inserted, not swallowed by content matching.
    @Test("the same text at a different window is a new cue, not a duplicate")
    func sameTextNewWindowInserted() {
        var cues: [SubtitleCue] = []
        var nextID = 0
        AetherEngine.insertCueSorted(textCue(id: 0, start: 100, end: 101, "..."), into: &cues, nextID: &nextID)
        AetherEngine.insertCueSorted(textCue(id: 1, start: 200, end: 201, "..."), into: &cues, nextID: &nextID)
        #expect(cues.count == 2)
    }

    /// The image same-start replace (issue #112) still holds through the nextID overload.
    @Test("a same-start image cue still replaces rather than duplicating")
    func sameStartImageStillReplaces() {
        var cues: [SubtitleCue] = [SubtitleCue(id: 1, startTime: 100, endTime: 4_296_178, body: img())]
        var nextID = 5
        AetherEngine.insertCueSorted(SubtitleCue(id: 2, startTime: 100, endTime: 118, body: img()),
                                     into: &cues, nextID: &nextID)
        #expect(cues.count == 1)
        #expect(cues[0].endTime == 118)
    }
}
