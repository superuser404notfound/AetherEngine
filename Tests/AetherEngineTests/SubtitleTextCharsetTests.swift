import Foundation
import Testing
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// SubRip in Matroska whose text is Windows-1254 delivered packets and no cue: libavcodec refuses text
/// that is not UTF-8, so the drain reported `packets=5 events=0 outcome=undecodable`.
struct SubtitleTextCharsetTests {

    private static let turkish1254: [UInt8] = [
        0xDE, 0x69, 0x6D, 0x64, 0x69, 0x20, 0xE7, 0x61, 0x79, 0x20, 0x69, 0xE7, 0x65, 0x6C, 0x69, 0x6D,
        0x2C, 0x20, 0xF0, 0xFD, 0x20, 0xDD, 0x73, 0x74, 0x61, 0x6E, 0x62, 0x75, 0x6C, 0x20, 0xFE,
    ]

    @Test("valid UTF-8 is left alone")
    func utf8Untouched() {
        #expect(SubtitleTextCharset.utf8Payload(Array("Şimdi çay içelim".utf8), language: nil) == nil)
        #expect(SubtitleTextCharset.utf8Payload(Array("plain ascii".utf8), language: "tur") == nil)
    }

    @Test("bytes only Turkish uses read as Windows-1254")
    func turkishBytesPickTurkishPage() throws {
        let utf8 = try #require(SubtitleTextCharset.utf8Payload(Self.turkish1254, language: nil))
        #expect(String(decoding: utf8, as: UTF8.self) == "Şimdi çay içelim, ğı İstanbul ş")
    }

    @Test("a Turkish track is 1254 and an Icelandic one 1252, whatever the bytes")
    func languageDecidesFirst() {
        #expect(SubtitleTextCharset.page(for: [0xE7], language: "tur") == .turkish1254)
        #expect(SubtitleTextCharset.page(for: [0xE7], language: "tr-TR") == .turkish1254)
        #expect(SubtitleTextCharset.page(for: [0xF0, 0xFE], language: "isl") == .western1252)
        #expect(SubtitleTextCharset.page(for: [0xF0, 0xFE], language: "fo") == .western1252)
        #expect(SubtitleTextCharset.page(for: [0xF0, 0xFE], language: nil) == .turkish1254)
    }

    @Test("other single-byte text reads as Windows-1252, its C1 range included")
    func westernPage() throws {
        let bytes: [UInt8] = [0x93, 0x43, 0x61, 0x66, 0xE9, 0x94, 0x20, 0x80, 0x35, 0x20, 0x97, 0x20, 0x9F]
        let utf8 = try #require(SubtitleTextCharset.utf8Payload(bytes, language: "fre"))
        #expect(String(decoding: utf8, as: UTF8.self) == "\u{201C}Café\u{201D} €5 \u{2014} Ÿ")
    }

    @Test("a cp1254 SubRip packet decodes to a cue instead of nothing")
    func subRipPacketDecodes() throws {
        var parOpt = avcodec_parameters_alloc()
        defer { avcodec_parameters_free(&parOpt) }
        let par = try #require(parOpt)
        par.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
        par.pointee.codec_id = AV_CODEC_ID_SUBRIP
        let decoder = try #require(EmbeddedSubtitleDecoder(codecpar: par, sourceVideoWidth: 1920,
                                                           sourceVideoHeight: 1080))

        let bytes = Self.turkish1254
        var pktOpt = av_packet_alloc()
        defer { av_packet_free(&pktOpt) }
        let pkt = try #require(pktOpt)
        #expect(av_new_packet(pkt, Int32(bytes.count)) == 0)
        bytes.withUnsafeBytes { _ = memcpy(pkt.pointee.data, $0.baseAddress, bytes.count) }
        pkt.pointee.pts = 1_000
        pkt.pointee.duration = 2_000

        let event = try #require(decoder.decode(packet: pkt, streamTimeBase: AVRational(num: 1, den: 1_000)))
        let cue = try #require(event.cues.first)
        let text: String
        switch cue.body {
        case .text(let plain): text = plain
        case .richText(let runs): text = runs.map(\.text).joined()
        case .image: text = ""
        }
        #expect(text.contains("Şimdi çay içelim"))
        #expect(text.contains("İstanbul"))
    }

    /// A downloaded `.srt` in Windows-1252 is the commonest case of all, and the sidecar decoder sent its
    /// bytes to libavcodec unchanged: no cue, and under a preparation policy the first packet ended the decode.
    @Test("a Windows-1252 SubRip sidecar decodes to cues")
    func sidecarSubRipInWindows1252() async throws {
        var file = Array("1\r\n00:00:01,000 --> 00:00:02,500\r\nCaf".utf8)
        file += [0xE9, 0x20]
        file += Array("d".utf8) + [0xE9] + Array("j".utf8) + [0xE0]
        file += Array(" vu\r\n\r\n".utf8)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("windows-1252-\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(file).write(to: url)

        let cues = try await SubtitleDecoder.decodeFile(url: url).cues

        #expect(cues.count == 1)
        #expect(cues.first?.text == "Caf\u{00E9} d\u{00E9}j\u{00E0} vu")
        #expect(cues.first?.startTime == 1)
    }
}
