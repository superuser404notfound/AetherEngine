import Foundation
import AetherLibavcodec
import AetherLibavformat

/// SubRip text that is not UTF-8, re-encoded before libavcodec sees it. libavcodec drops every event of a
/// text subtitle whose decoded text is not valid UTF-8 ("Invalid UTF-8 in decoded subtitles text") unless
/// the context names a `sub_charenc`, which needs iconv in the FFmpeg build and fixes one code page for
/// the whole track. Old SubRip muxed into Matroska is routinely Windows-1252 or Windows-1254, so such a
/// track delivered packets and no cue (`outcome=undecodable`).
///
/// Valid UTF-8 is left alone. Anything else is read as a single-byte Windows page: 1254 when the track is
/// Turkish, or when a byte only Turkish text uses in 1254 appears (Ğ İ Ş ğ ı ş, which are Ð Ý Þ ð ý þ in
/// 1252) and the track is not Icelandic or Faroese, where those letters are native; 1252 otherwise.
enum SubtitleTextCharset {

    enum Page: Equatable {
        case western1252
        case turkish1254
    }

    private static let windowsC1: [Unicode.Scalar] = [
        "\u{20AC}", "\u{0081}", "\u{201A}", "\u{0192}", "\u{201E}", "\u{2026}", "\u{2020}", "\u{2021}",
        "\u{02C6}", "\u{2030}", "\u{0160}", "\u{2039}", "\u{0152}", "\u{008D}", "\u{017D}", "\u{008F}",
        "\u{0090}", "\u{2018}", "\u{2019}", "\u{201C}", "\u{201D}", "\u{2022}", "\u{2013}", "\u{2014}",
        "\u{02DC}", "\u{2122}", "\u{0161}", "\u{203A}", "\u{0153}", "\u{009D}", "\u{017E}", "\u{0178}",
    ]

    private static let turkishLetters: [UInt8: Unicode.Scalar] = [
        0x8E: "\u{008E}", 0x9E: "\u{009E}",
        0xD0: "\u{011E}", 0xDD: "\u{0130}", 0xDE: "\u{015E}",
        0xF0: "\u{011F}", 0xFD: "\u{0131}", 0xFE: "\u{015F}",
    ]

    private static let turkishOnlyBytes: Set<UInt8> = [0xD0, 0xDD, 0xDE, 0xF0, 0xFD, 0xFE]
    private static let turkishLanguages: Set<String> = ["tur", "tr"]
    private static let icelandicLanguages: Set<String> = ["isl", "ice", "is", "fao", "fo"]

    static func isUTF8<Bytes: Collection>(_ bytes: Bytes) -> Bool where Bytes.Element == UInt8 {
        var iterator = bytes.makeIterator()
        var decoder = UTF8()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue: continue
            case .emptyInput: return true
            case .error: return false
            }
        }
    }

    static func page<Bytes: Collection>(for bytes: Bytes, language: String?) -> Page where Bytes.Element == UInt8 {
        let tag = (language ?? "").split(whereSeparator: { $0 == "-" || $0 == "_" }).first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if turkishLanguages.contains(tag) { return .turkish1254 }
        if icelandicLanguages.contains(tag) { return .western1252 }
        return bytes.contains(where: turkishOnlyBytes.contains) ? .turkish1254 : .western1252
    }

    static func decode<Bytes: Collection>(_ bytes: Bytes, page: Page) -> String where Bytes.Element == UInt8 {
        var scalars = String.UnicodeScalarView()
        for byte in bytes {
            if page == .turkish1254, let letter = turkishLetters[byte] {
                scalars.append(letter)
            } else if (0x80...0x9F).contains(byte) {
                scalars.append(windowsC1[Int(byte) - 0x80])
            } else {
                scalars.append(Unicode.Scalar(byte))
            }
        }
        return String(scalars)
    }

    /// The UTF-8 bytes to decode in place of `bytes`, or nil when `bytes` already is UTF-8.
    static func utf8Payload<Bytes: Collection>(_ bytes: Bytes, language: String?) -> [UInt8]? where Bytes.Element == UInt8 {
        guard !isUTF8(bytes) else { return nil }
        return Array(decode(bytes, page: page(for: bytes, language: language)).utf8)
    }

    /// Whether `codecID` is SubRip, the one text codec whose payload is the cue text as it was written.
    static func isSubRip(_ codecID: AVCodecID) -> Bool {
        codecID == AV_CODEC_ID_SUBRIP || codecID == AV_CODEC_ID_SRT
    }

    /// The payload a SubRip packet decodes from: its UTF-8 re-encoding when it is not UTF-8, else nil.
    static func reencodedPayload(of pkt: UnsafePointer<AVPacket>, codecID: AVCodecID, language: String?) -> [UInt8]? {
        guard isSubRip(codecID), let data = pkt.pointee.data, pkt.pointee.size > 0 else { return nil }
        return utf8Payload(UnsafeBufferPointer(start: data, count: Int(pkt.pointee.size)), language: language)
    }

    /// Decodes `payload` in place of `pkt`'s own bytes, with `pkt`'s timing. Shared by the embedded and the
    /// sidecar text decoders.
    static func decode(
        _ payload: [UInt8], as pkt: UnsafePointer<AVPacket>, ctx: UnsafeMutablePointer<AVCodecContext>,
        sub: UnsafeMutablePointer<AVSubtitle>, gotSub: UnsafeMutablePointer<Int32>
    ) -> Int32 {
        var buffer = payload
        buffer.append(contentsOf: repeatElement(0, count: Int(AV_INPUT_BUFFER_PADDING_SIZE)))
        return buffer.withUnsafeMutableBufferPointer { bytes -> Int32 in
            var temp = AVPacket()
            temp.data = bytes.baseAddress
            temp.size = Int32(payload.count)
            temp.pts = pkt.pointee.pts
            temp.dts = pkt.pointee.dts
            temp.duration = pkt.pointee.duration
            temp.stream_index = pkt.pointee.stream_index
            temp.flags = pkt.pointee.flags
            return avcodec_decode_subtitle2(ctx, sub, gotSub, &temp)
        }
    }

    /// The language a stream declares, which picks the code page for its SubRip text.
    static func declaredLanguage(of stream: UnsafePointer<AVStream>) -> String? {
        av_dict_get(stream.pointee.metadata, "language", nil, 0).map { String(cString: $0.pointee.value) }
    }
}
