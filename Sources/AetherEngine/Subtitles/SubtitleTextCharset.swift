import Foundation
import AetherLibavcodec
import AetherLibavformat

/// Subtitle text that is not UTF-8, re-encoded before libavcodec sees it. libavcodec drops every event of a
/// text subtitle whose decoded text is not valid UTF-8 ("Invalid UTF-8 in decoded subtitles text") unless
/// the context names a `sub_charenc`, which needs iconv in the FFmpeg build and fixes one code page for
/// the whole track. Old SubRip muxed into Matroska or downloaded as `.srt` is routinely in a Windows code
/// page, so such a track delivered packets and no cue (`outcome=undecodable`).
///
/// Valid UTF-8 is left alone. A track whose language names a code page is read in it (Turkish 1254,
/// Russian 1251, Czech 1250, Greek 1253 and so on). Anything else is read as Windows-1254 when a byte only
/// Turkish text uses in that page appears (Ğ İ Ş ğ ı ş, which are Ð Ý Þ ð ý þ in 1252) and the track is not
/// Icelandic or Faroese, where those letters are native; as Windows-1252 otherwise. Text that is mostly
/// bytes above 0x7F is not in a Latin script, so a Latin page would only turn it into other letters: such a
/// track without a known page is left to libavcodec as before.
enum SubtitleTextCharset {

    enum Page: Equatable {
        case western1252
        case turkish1254
        case centralEuropean1250
        case cyrillic1251
        case greek1253
        case hebrew1255
        case arabic1256
        case baltic1257
        case vietnamese1258
        case thai874

        /// Latin pages hold mostly ASCII letters, so text that is mostly high bytes is not one of them.
        var isLatin: Bool {
            switch self {
            case .western1252, .turkish1254, .centralEuropean1250, .baltic1257: return true
            default: return false
            }
        }
    }

    /// One track's text: its declared language plus what its earlier packets showed. A single cue says
    /// little, so once a long enough packet reads as a non-Latin script the track stays that way.
    struct Reader {
        let language: String?
        private(set) var nonLatin = false

        init(language: String?) { self.language = language }

        /// The UTF-8 bytes to decode in place of `bytes`, or nil to hand `bytes` to libavcodec unchanged.
        mutating func utf8Payload<Bytes: Collection>(_ bytes: Bytes) -> [UInt8]? where Bytes.Element == UInt8 {
            guard !isUTF8(bytes) else { return nil }
            if !nonLatin, SubtitleTextCharset.looksNonLatin(bytes) == true { nonLatin = true }
            guard let page = SubtitleTextCharset.page(for: bytes, language: language, nonLatin: nonLatin) else {
                return nil
            }
            return SubtitleTextCharset.decode(bytes, page: page).map { Array($0.utf8) }
        }

        /// A text packet's re-encoded payload when it is not UTF-8, else nil.
        mutating func reencodedPayload(of pkt: UnsafePointer<AVPacket>, codecID: AVCodecID) -> [UInt8]? {
            guard isPlainText(codecID), let data = pkt.pointee.data, pkt.pointee.size > 0 else { return nil }
            return utf8Payload(UnsafeBufferPointer(start: data, count: Int(pkt.pointee.size)))
        }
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
    private static let icelandicLanguages: Set<String> = ["isl", "ice", "is", "fao", "fo"]

    /// ISO 639-1 and 639-2 (B and T forms) to the Windows page subtitles in that language were written in.
    private static let languagePages: [String: Page] = {
        var pages: [String: Page] = [:]
        func add(_ page: Page, _ tags: [String]) { tags.forEach { pages[$0] = page } }
        add(.turkish1254, ["tur", "tr", "aze", "az"])
        add(.centralEuropean1250, ["cze", "ces", "cs", "slo", "slk", "sk", "pol", "pl", "hun", "hu", "hrv", "hr",
                                   "slv", "sl", "rum", "ron", "ro", "bos", "bs", "srp", "sr", "alb", "sqi", "sq"])
        add(.cyrillic1251, ["rus", "ru", "ukr", "uk", "bel", "be", "bul", "bg", "mac", "mkd", "mk"])
        add(.greek1253, ["gre", "ell", "el"])
        add(.hebrew1255, ["heb", "he", "iw"])
        add(.arabic1256, ["ara", "ar", "per", "fas", "fa", "urd", "ur"])
        add(.baltic1257, ["est", "et", "lav", "lv", "lit", "lt"])
        add(.vietnamese1258, ["vie", "vi"])
        add(.thai874, ["tha", "th"])
        return pages
    }()

    /// Languages written in multi-byte encodings (Shift-JIS, GBK, Big5, EUC-KR), which no single-byte page reads.
    private static let multiByteLanguages: Set<String> = ["jpn", "ja", "chi", "zho", "zh", "kor", "ko"]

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

    /// True when more than two thirds of the letters are bytes above 0x7F (Cyrillic, Greek, Hebrew, Arabic,
    /// CJK), nil when a packet holds too few letters to tell. Dense Czech or Turkish stays well below that.
    static func looksNonLatin<Bytes: Collection>(_ bytes: Bytes) -> Bool? where Bytes.Element == UInt8 {
        var high = 0
        var ascii = 0
        for byte in bytes {
            if byte >= 0x80 {
                high += 1
            } else if (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) {
                ascii += 1
            }
        }
        guard high + ascii >= 8 else { return nil }
        return high * 3 > (high + ascii) * 2
    }

    /// The page to read `bytes` in, or nil to leave them alone. `nonLatin` is what earlier packets of the
    /// track showed; a packet that shows it itself counts too.
    static func page<Bytes: Collection>(for bytes: Bytes, language: String?, nonLatin: Bool = false) -> Page?
    where Bytes.Element == UInt8 {
        let tag = (language ?? "").split(whereSeparator: { $0 == "-" || $0 == "_" }).first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if multiByteLanguages.contains(tag) { return nil }
        let isNonLatin = nonLatin || looksNonLatin(bytes) == true
        if let page = languagePages[tag] {
            // A Latin-page language written in another script (Serbian in Cyrillic) is left alone.
            return page.isLatin && isNonLatin ? nil : page
        }
        if isNonLatin { return nil }
        if icelandicLanguages.contains(tag) { return .western1252 }
        return bytes.contains(where: turkishOnlyBytes.contains) ? .turkish1254 : .western1252
    }

    /// `bytes` read in `page`. Nil only when Foundation's table for a page has no character for a byte.
    static func decode<Bytes: Collection>(_ bytes: Bytes, page: Page) -> String? where Bytes.Element == UInt8 {
        switch page {
        case .western1252, .turkish1254:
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
        default:
            return String(bytes: Array(bytes), encoding: foundationEncoding(page))
        }
    }

    private static func foundationEncoding(_ page: Page) -> String.Encoding {
        func cf(_ encoding: CFStringEncodings) -> String.Encoding {
            String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue)))
        }
        switch page {
        case .centralEuropean1250: return .windowsCP1250
        case .cyrillic1251: return .windowsCP1251
        case .greek1253: return .windowsCP1253
        case .hebrew1255: return cf(.windowsHebrew)
        case .arabic1256: return cf(.windowsArabic)
        case .baltic1257: return cf(.windowsBalticRim)
        case .vietnamese1258: return cf(.windowsVietnamese)
        case .thai874: return cf(.dosThai)
        case .western1252: return .windowsCP1252
        case .turkish1254: return .windowsCP1254
        }
    }

    /// The UTF-8 bytes to decode in place of `bytes`, judged on their own, or nil when they already are
    /// UTF-8 or no page fits.
    static func utf8Payload<Bytes: Collection>(_ bytes: Bytes, language: String?) -> [UInt8]? where Bytes.Element == UInt8 {
        var reader = Reader(language: language)
        return reader.utf8Payload(bytes)
    }

    /// Whether `codecID` is a text codec whose packet is the cue text as it was written, so re-encoding the
    /// whole payload is safe. mov_text carries a binary length and style boxes, and WebVTT must be UTF-8,
    /// so neither is here.
    static func isPlainText(_ codecID: AVCodecID) -> Bool {
        plainTextCodecs.contains(codecID)
    }

    private static let plainTextCodecs: Set<AVCodecID> = [
        AV_CODEC_ID_SUBRIP, AV_CODEC_ID_SRT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA, AV_CODEC_ID_MICRODVD,
        AV_CODEC_ID_SUBVIEWER, AV_CODEC_ID_SUBVIEWER1, AV_CODEC_ID_MPL2, AV_CODEC_ID_VPLAYER, AV_CODEC_ID_PJS,
        AV_CODEC_ID_TEXT, AV_CODEC_ID_REALTEXT, AV_CODEC_ID_SAMI, AV_CODEC_ID_JACOSUB, AV_CODEC_ID_STL,
    ]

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

    /// The language a stream declares, which picks the code page for its text.
    static func declaredLanguage(of stream: UnsafePointer<AVStream>) -> String? {
        av_dict_get(stream.pointee.metadata, "language", nil, 0).map { String(cString: $0.pointee.value) }
    }
}
