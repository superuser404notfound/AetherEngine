import Foundation

/// Sodalite#267: an explicit "trim nothing" edit list for the AAC track of the fragmented init.
///
/// The producer already places every AAC packet at its true presentation time. The source's priming
/// (its edit list or skip-samples side data) is folded into the packet timestamps, so the priming packets
/// land before 0. movenc writes no `edts` here (`use_editlist=0`), and CoreMedia reads an AAC track
/// without one as carrying the iTunes default priming of 2112 samples, then plays the whole track that
/// much early. It counts those samples at the decoder's core rate, so HE-AAC (24 kHz core under a 48 kHz
/// output) loses 88 ms instead of 44.
///
/// Measured on macOS 27, AVPlayer over the loopback HLS relay, click against flash, with the source MP4
/// played directly as the reference: AAC-LC 48 kHz came out 45 to 58 ms early, HE-AAC v1 96 to 111 ms.
/// The same segments with this edit list in the init came out within the run-to-run noise (about 10 ms),
/// and so does ffmpeg's own HLS fMP4, which writes the same entry.
///
/// The entry carries no position (one entry, the whole track, media time 0, rate 1), so it is the same
/// for every allocation and restart and keeps the moov restart-invariant, which is why `use_editlist=0`
/// is set in the first place.
enum AACPrimingEditList {

    /// `edts` holding a version 0 `elst` with one entry: segment_duration 0 (the whole track, the
    /// fragmented-file form ffmpeg writes too), media_time 0, media_rate 1.0.
    static let editBox: [UInt8] = {
        let elst: [UInt8] = bigEndian(28) + Array("elst".utf8)
            + [0, 0, 0, 0]          // version 0, flags 0
            + bigEndian(1)          // entry_count
            + bigEndian(0)          // segment_duration
            + bigEndian(0)          // media_time
            + [0, 1, 0, 0]          // media_rate_integer 1, media_rate_fraction 0
        return bigEndian(UInt32(8 + elst.count)) + Array("edts".utf8) + elst
    }()

    /// `initBytes` with `editBox` placed right after the sound track's `tkhd`. Nil when the init has no
    /// parseable sound track, or that track already carries an `edts` (then it says something of its own
    /// and is left alone).
    static func installing(in initBytes: Data) -> Data? {
        let b = [UInt8](initBytes)
        let n = b.count

        func u32(_ o: Int) -> UInt32? {
            guard o >= 0, o + 4 <= n else { return nil }
            return (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
        }
        func fourcc(_ o: Int) -> String? {
            guard o >= 0, o + 4 <= n else { return nil }
            return String(bytes: b[o..<o + 4], encoding: .ascii)
        }
        struct Box { let start: Int; let type: String; let payload: Int; let end: Int }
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

        guard let moov = boxes(0, n).first(where: { $0.type == "moov" }) else { return nil }
        for trak in boxes(moov.payload, moov.end) where trak.type == "trak" {
            guard let mdia = child(trak, "mdia"),
                  let hdlr = child(mdia, "hdlr"),
                  fourcc(hdlr.payload + 8) == "soun"   // hdlr: version/flags(4) + pre_defined(4) + handler_type
            else { continue }
            guard child(trak, "edts") == nil, let tkhd = child(trak, "tkhd") else { return nil }

            var out = Array(b[0..<tkhd.end])
            out.append(contentsOf: editBox)
            out.append(contentsOf: b[tkhd.end..<n])
            // Both headers precede the splice, so their offsets are the same in `out`.
            for ancestor in [trak, moov] {
                let old = Int(u32(ancestor.start)!)
                // Size 0 means "to the end of the file", which stays true after the splice.
                if old == 0 { continue }
                out.replaceSubrange(ancestor.start..<ancestor.start + 4,
                                    with: bigEndian(UInt32(old + editBox.count)))
            }
            return Data(out)
        }
        return nil
    }

    private static func bigEndian(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }
}
