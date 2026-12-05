import Foundation

/// A read-only walk over a finished `ftyp`+`moov` init segment, for the rewrites the muxer applies
/// after movenc (`APACSampleEntry`, `AACPrimingEditList`). It reads 32-bit box sizes and size 0 ("to
/// the end"); a 64-bit size stops the walk, which movenc never writes into an init.
struct InitSegmentBoxes {
    struct Box {
        let start: Int
        let type: String
        let payload: Int
        let end: Int
    }

    let bytes: [UInt8]

    init(_ data: Data) { bytes = [UInt8](data) }

    func u32(_ o: Int) -> UInt32? {
        guard o >= 0, o + 4 <= bytes.count else { return nil }
        return (UInt32(bytes[o]) << 24) | (UInt32(bytes[o + 1]) << 16) | (UInt32(bytes[o + 2]) << 8) | UInt32(bytes[o + 3])
    }

    func fourcc(_ o: Int) -> String? {
        guard o >= 0, o + 4 <= bytes.count else { return nil }
        return String(bytes: bytes[o..<o + 4], encoding: .ascii)
    }

    func boxes(_ start: Int, _ end: Int) -> [Box] {
        var out: [Box] = []
        var o = start
        while o + 8 <= end {
            guard let size = u32(o), size != 1, let t = fourcc(o + 4) else { break }
            let boxSize = size == 0 ? (end - o) : Int(size)
            guard boxSize >= 8, o + boxSize <= end else { break }
            out.append(Box(start: o, type: t, payload: o + 8, end: o + boxSize))
            o += boxSize
        }
        return out
    }

    func child(_ parent: Box, _ type: String) -> Box? {
        boxes(parent.payload, parent.end).first { $0.type == type }
    }

    var moov: Box? { boxes(0, bytes.count).first { $0.type == "moov" } }

    /// Every track whose handler is `soun`, in file order, with its `mdia`.
    func soundTracks(in moov: Box) -> [(trak: Box, mdia: Box)] {
        boxes(moov.payload, moov.end).compactMap { trak in
            guard trak.type == "trak",
                  let mdia = child(trak, "mdia"),
                  let hdlr = child(mdia, "hdlr"),
                  fourcc(hdlr.payload + 8) == "soun"   // hdlr: version/flags(4) + pre_defined(4) + handler_type
            else { return nil }
            return (trak, mdia)
        }
    }

    /// The init with `range` replaced by `insert`, and the size of each of `ancestors` moved by the
    /// difference. Every ancestor's header has to precede `range`, so its offset is the same after the
    /// splice. A size of 0 ("to the end of the file") stays true and is left alone.
    func splice(_ range: Range<Int>, with insert: [UInt8], ancestors: [Box]) -> Data {
        var out = Array(bytes[0..<range.lowerBound])
        out.append(contentsOf: insert)
        out.append(contentsOf: bytes[range.upperBound..<bytes.count])
        let delta = insert.count - range.count
        for ancestor in ancestors {
            guard let old = u32(ancestor.start), old != 0 else { continue }
            out.replaceSubrange(ancestor.start..<ancestor.start + 4,
                                with: Self.bigEndian(UInt32(Int(old) + delta)))
        }
        return Data(out)
    }

    static func bigEndian(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }
}
