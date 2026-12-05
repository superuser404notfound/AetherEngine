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

    @Test("valid UTF-8 is left alone", .timeLimit(.minutes(3)))
    func utf8Untouched() {
        #expect(SubtitleTextCharset.utf8Payload(Array("Şimdi çay içelim".utf8), language: nil) == nil)
        #expect(SubtitleTextCharset.utf8Payload(Array("plain ascii".utf8), language: "tur") == nil)
    }

    @Test("bytes only Turkish uses read as Windows-1254", .timeLimit(.minutes(3)))
    func turkishBytesPickTurkishPage() throws {
        let utf8 = try #require(SubtitleTextCharset.utf8Payload(Self.turkish1254, language: nil))
        #expect(String(decoding: utf8, as: UTF8.self) == "Şimdi çay içelim, ğı İstanbul ş")
    }

    @Test("a Turkish track is 1254 and an Icelandic one 1252, whatever the bytes", .timeLimit(.minutes(3)))
    func languageDecidesFirst() {
        #expect(SubtitleTextCharset.page(for: [0xE7], language: "tur") == .turkish1254)
        #expect(SubtitleTextCharset.page(for: [0xE7], language: "tr-TR") == .turkish1254)
        #expect(SubtitleTextCharset.page(for: [0xF0, 0xFE], language: "isl") == .western1252)
        #expect(SubtitleTextCharset.page(for: [0xF0, 0xFE], language: "fo") == .western1252)
        #expect(SubtitleTextCharset.page(for: [0xF0, 0xFE], language: nil) == .turkish1254)
        #expect(SubtitleTextCharset.page(for: [0xE8], language: "cze") == .centralEuropean1250)
        #expect(SubtitleTextCharset.page(for: [0xE8], language: "ru") == .cyrillic1251)
        #expect(SubtitleTextCharset.page(for: [0xE8], language: "jpn") == nil)
    }

    @Test("other single-byte text reads as Windows-1252, its C1 range included", .timeLimit(.minutes(3)))
    func westernPage() throws {
        let bytes: [UInt8] = [0x93, 0x43, 0x61, 0x66, 0xE9, 0x94, 0x20, 0x80, 0x35, 0x20, 0x97, 0x20, 0x9F]
        let utf8 = try #require(SubtitleTextCharset.utf8Payload(bytes, language: "fre"))
        #expect(String(decoding: utf8, as: UTF8.self) == "\u{201C}Café\u{201D} €5 \u{2014} Ÿ")
    }

    @Test("a cp1254 SubRip packet decodes to a cue instead of nothing", .timeLimit(.minutes(3)))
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
    @Test("a Windows-1252 SubRip sidecar decodes to cues", .timeLimit(.minutes(3)))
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

    private static let russian1251: [UInt8] = [
        0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2, 0x2C, 0x20, 0xEA, 0xE0, 0xEA, 0x20, 0xE4, 0xE5, 0xEB, 0xE0, 0x3F,
    ]

    /// Review of PR #1164: Cyrillic, Greek and the rest read as 1252 or 1254 turned an empty track into
    /// one full of wrong letters. A tagged track reads its own page, an untagged one is left alone.
    @Test("a Russian track reads Windows-1251, and untagged Cyrillic is left alone", .timeLimit(.minutes(3)))
    func cyrillic() throws {
        let utf8 = try #require(SubtitleTextCharset.utf8Payload(Self.russian1251, language: "rus"))
        #expect(String(decoding: utf8, as: UTF8.self) == "Привет, как дела?")
        #expect(SubtitleTextCharset.utf8Payload(Self.russian1251, language: nil) == nil)
        #expect(SubtitleTextCharset.utf8Payload(Self.russian1251, language: "eng") == nil)
        // Serbian is written in both scripts; its Latin page must not take the Cyrillic text.
        #expect(SubtitleTextCharset.utf8Payload(Self.russian1251, language: "srp") == nil)
    }

    @Test("a Czech track reads Windows-1250", .timeLimit(.minutes(3)))
    func centralEuropean() throws {
        // "Příliš žluťoučký kůň" in 1250.
        let bytes: [UInt8] = [0x50, 0xF8, 0xED, 0x6C, 0x69, 0x9A, 0x20, 0x9E, 0x6C, 0x75, 0x9D, 0x6F, 0x75,
                              0xE8, 0x6B, 0xFD, 0x20, 0x6B, 0xF9, 0xF2]
        let utf8 = try #require(SubtitleTextCharset.utf8Payload(bytes, language: "cs"))
        #expect(String(decoding: utf8, as: UTF8.self) == "Příliš žluťoučký kůň")
    }

    @Test("a track that showed a non-Latin script once stays left alone", .timeLimit(.minutes(3)))
    func readerLatchesNonLatin() {
        var reader = SubtitleTextCharset.Reader(language: nil)
        #expect(reader.utf8Payload(Self.russian1251) == nil)
        // "Да": too short to judge on its own, so without the latch it would read as 1252.
        #expect(reader.utf8Payload([0xC4, 0xE0]) == nil)
        #expect(SubtitleTextCharset.utf8Payload([0xC4, 0xE0], language: nil) != nil)
    }

    @Test("plain-text codecs are re-encoded, mov_text and WebVTT are not", .timeLimit(.minutes(3)))
    func plainTextCodecs() {
        #expect(SubtitleTextCharset.isPlainText(AV_CODEC_ID_SUBRIP))
        #expect(SubtitleTextCharset.isPlainText(AV_CODEC_ID_ASS))
        #expect(SubtitleTextCharset.isPlainText(AV_CODEC_ID_MICRODVD))
        #expect(!SubtitleTextCharset.isPlainText(AV_CODEC_ID_MOV_TEXT))
        #expect(!SubtitleTextCharset.isPlainText(AV_CODEC_ID_WEBVTT))
    }

    /// Review of PR #1164: packets of two bytes or fewer returned before the re-encode.
    @Test("a two-byte cp1252 SubRip packet decodes", .timeLimit(.minutes(3)))
    func shortPacketDecodes() throws {
        var parOpt = avcodec_parameters_alloc()
        defer { avcodec_parameters_free(&parOpt) }
        let par = try #require(parOpt)
        par.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
        par.pointee.codec_id = AV_CODEC_ID_SUBRIP
        let decoder = try #require(EmbeddedSubtitleDecoder(codecpar: par, sourceVideoWidth: 1920,
                                                           sourceVideoHeight: 1080))
        let bytes: [UInt8] = [0x4F, 0xE9]
        var pktOpt = av_packet_alloc()
        defer { av_packet_free(&pktOpt) }
        let pkt = try #require(pktOpt)
        #expect(av_new_packet(pkt, Int32(bytes.count)) == 0)
        bytes.withUnsafeBytes { _ = memcpy(pkt.pointee.data, $0.baseAddress, bytes.count) }
        pkt.pointee.pts = 1_000
        pkt.pointee.duration = 2_000

        let event = try #require(decoder.decode(packet: pkt, streamTimeBase: AVRational(num: 1, den: 1_000)))
        #expect(event.cues.first?.text == "O\u{00E9}")
    }

    /// Review of PR #1164: a plain `.srt` declares no language, so the host's is the only one there is.
    /// Without it an Icelandic sidecar with ð and þ read as Turkish.
    @Test("a sidecar takes the host's language", .timeLimit(.minutes(3)))
    func sidecarLanguageHint() async throws {
        var file = Array("1\r\n00:00:01,000 --> 00:00:02,500\r\nVi".utf8)
        file += [0xF0]
        file += Array(" sj".utf8) + [0xE1] + Array("um ".utf8) + [0xFE] + Array("a".utf8)
        file += Array("\r\n\r\n".utf8)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("icelandic-1252-\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(file).write(to: url)

        let hinted = try await SubtitleDecoder.decodeFile(url: url, language: "is").cues
        #expect(hinted.first?.text == "Vi\u{00F0} sj\u{00E1}um \u{00FE}a")
        let unhinted = try await SubtitleDecoder.decodeFile(url: url).cues
        #expect(unhinted.first?.text == "Vi\u{011F} sj\u{00E1}um \u{015F}a")
    }
}
