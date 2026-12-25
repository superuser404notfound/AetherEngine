import Foundation

/// First-segment format classified from leading bytes. Main variant: `.mpegts` only. Companion audio also accepts Apple packed audio.
enum LiveSegmentFormat: Equatable {
    case mpegts          // sync byte 0x47
    case adtsAAC         // 0xFF, second byte & 0xF6 == 0xF0 (raw ADTS, no ID3 prefix)
    case id3PackedAudio  // "ID3" magic; `PackedAudioCodec` names the frames behind the tag

    /// nil for fMP4 `ftyp`, WebVTT, or garbage.
    static func classify(_ bytes: Data) -> LiveSegmentFormat? {
        let head = [UInt8](bytes.prefix(3))
        guard !head.isEmpty else { return nil }
        if head[0] == 0x47 { return .mpegts }
        if head.count >= 2, head[0] == 0xFF, head[1] & 0xF6 == 0xF0 { return .adtsAAC }
        if head.count >= 3, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 { return .id3PackedAudio }
        return nil
    }

    /// Box types an fMP4 init section or media segment starts with (ISO/IEC 14496-12, ISO/IEC
    /// 23000-19 CMAF, DASH `emsg`). The check is for an HLS `EXT-X-MAP` playlist, which declares the
    /// carriage, so it only has to tell those bytes from an MPEG-TS, HTML or error body.
    static let fragmentedMP4LeadingBoxTypes: Set<String> = [
        "ftyp", "styp", "moov", "moof", "sidx", "prft", "emsg", "free", "skip",
    ]

    /// Whether `bytes` open with an ISO BMFF box of a type an fMP4 init section or segment starts with.
    static func isFragmentedMP4(_ bytes: Data) -> Bool {
        let head = [UInt8](bytes.prefix(8))
        guard head.count == 8 else { return false }
        let size = UInt32(head[0]) << 24 | UInt32(head[1]) << 16 | UInt32(head[2]) << 8 | UInt32(head[3])
        // 0 runs to the end of the resource and 1 has a 64-bit size after the type; otherwise a box
        // is at least its own 8-byte header.
        guard size == 0 || size == 1 || size >= 8 else { return false }
        let type = String(decoding: head[4..<8], as: UTF8.self)
        return fragmentedMP4LeadingBoxTypes.contains(type)
    }
}

/// What a packed-audio segment carries behind its ID3 tag (AE#1344). The raw value is the FFmpeg demuxer name.
enum PackedAudioCodec: String {
    case aac
    case ac3
    case eac3

    /// Anything without an AC-3 syncword stays with the ADTS demuxer, which searches for its own sync.
    static func detect(in segment: Data) -> PackedAudioCodec {
        let head = [UInt8](PackedAudioID3.strippingLeadingTags(from: segment).prefix(6))
        guard head.count == 6, head[0] == 0x0B, head[1] == 0x77 else { return .aac }
        // bsid sits in the same place in both syntaxes: up to 10 is AC-3, 11 to 16 is E-AC-3.
        return head[5] >> 3 <= 10 ? .ac3 : .eac3
    }

    /// FFmpeg's ADTS demuxer steps over an ID3 tag between frames. The raw AC-3 demuxers do not: the
    /// tag comes out as a 73-byte packet lasting a whole frame, so the sound slips 32 ms per segment.
    var needsTagsStripped: Bool { self != .aac }

    /// Samples per frame, for a packet that states no duration.
    var samplesPerFrame: Int64 { self == .aac ? 1024 : 1536 }
}

/// ID3v2 tag parser for Apple HLS packed-audio segments. Extracts the PRIV frame "com.apple.streaming.transportStreamTimestamp" (8-byte big-endian 90 kHz PTS masked to 33 bits). FFmpeg's raw audio demuxers ignore that timestamp; the ingest parses it here to anchor `HLSSegmentProducer.PackedAudioSynthClock`.
enum PackedAudioID3 {

    /// `segment` without the ID3v2 tags it opens with. A tag that claims more bytes than there are is left alone.
    static func strippingLeadingTags(from segment: Data) -> Data {
        var rest = segment
        while true {
            let b = [UInt8](rest.prefix(10))
            guard b.count == 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33,
                  let size = syncsafe32(b, at: 6) else { return rest }
            let footer = b[5] & 0x10 != 0 ? 10 : 0
            let total = 10 + size + footer
            guard total <= rest.count else { return rest }
            rest = rest.dropFirst(total)
        }
    }

    static let appleTimestampOwner = "com.apple.streaming.transportStreamTimestamp"

    /// Returns 90 kHz program-clock timestamp (33-bit) from the first segment. Handles ID3v2.3 and v2.4. Returns nil if the tag is absent, malformed, unsynchronised, or has no matching PRIV frame.
    static func transportStreamTimestamp90k(in segment: Data) -> Int64? {
        // Apple writes ~73 bytes; 4 KB is a generous cap that avoids copying the whole segment.
        let b = [UInt8](segment.prefix(4096))
        guard b.count >= 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 else { return nil }
        let major = b[3]
        guard major == 3 || major == 4 else { return nil } // v2.2 uses 3-byte IDs/sizes and never appears in HLS packed audio
        let flags = b[5]
        guard flags & 0x80 == 0 else { return nil } // unsynchronisation requires 0xFF 0x00 de-escaping; no packed-audio producer sets it
        guard let tagSize = syncsafe32(b, at: 6) else { return nil }
        var pos = 10
        let end = min(b.count, 10 + tagSize)

        // Skip extended header: v2.4 size is syncsafe and includes itself; v2.3 is plain big-endian and excludes its own 4 bytes.
        if flags & 0x40 != 0 {
            if major == 4 {
                guard let extSize = syncsafe32(b, at: pos) else { return nil }
                pos += max(extSize, 6)
            } else {
                guard pos + 4 <= end else { return nil }
                pos += 4 + plain32(b, at: pos)
            }
        }

        while pos + 10 <= end {
            if b[pos] == 0 { break } // padding reached
            let isPriv = b[pos] == 0x50 && b[pos + 1] == 0x52
                && b[pos + 2] == 0x49 && b[pos + 3] == 0x56 // "PRIV"
            let frameSize: Int
            if major == 4 {
                guard let s = syncsafe32(b, at: pos + 4) else { return nil }
                frameSize = s
            } else {
                frameSize = plain32(b, at: pos + 4)
            }
            let bodyStart = pos + 10
            guard frameSize > 0, bodyStart + frameSize <= end else { return nil }
            if isPriv,
               let ts = appleTimestamp(privBody: b[bodyStart..<(bodyStart + frameSize)]) {
                return ts
            }
            pos = bodyStart + frameSize
        }
        return nil
    }

    /// PRIV body: owner string + NUL + 8-byte big-endian timestamp.
    private static func appleTimestamp(privBody: ArraySlice<UInt8>) -> Int64? {
        guard let nul = privBody.firstIndex(of: 0) else { return nil }
        let owner = String(decoding: privBody[privBody.startIndex..<nul], as: UTF8.self)
        guard owner == appleTimestampOwner else { return nil }
        let payload = privBody[(nul + 1)...]
        guard payload.count >= 8 else { return nil }
        var value: UInt64 = 0
        for byte in payload.prefix(8) {
            value = (value << 8) | UInt64(byte)
        }
        // Effective clock is 90 kHz over 33 bits, like a TS PTS.
        return Int64(value & 0x1_FFFF_FFFF)
    }

    /// 4-byte syncsafe integer (ID3v2.4): 7 bits per byte, high bit must be 0.
    private static func syncsafe32(_ b: [UInt8], at index: Int) -> Int? {
        guard index + 4 <= b.count else { return nil }
        let bytes = b[index..<(index + 4)]
        guard bytes.allSatisfy({ $0 & 0x80 == 0 }) else { return nil }
        return bytes.reduce(0) { ($0 << 7) | Int($1) }
    }

    /// 4-byte plain big-endian integer (ID3v2.3).
    private static func plain32(_ b: [UInt8], at index: Int) -> Int {
        guard index + 4 <= b.count else { return 0 }
        return (Int(b[index]) << 24) | (Int(b[index + 1]) << 16)
            | (Int(b[index + 2]) << 8) | Int(b[index + 3])
    }
}
