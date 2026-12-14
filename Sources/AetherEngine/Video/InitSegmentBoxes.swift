import Foundation

/// Shared ISOBMFF / MP4 box walking, scanning, big-endian integer, and box writing helpers.
///
/// The instance methods provide a read-only walk over a finished `ftyp`+`moov` init segment for
/// post-mux rewrites (`APACSampleEntry`, `AACPrimingEditList`, `StereoVideoSignal`,
/// `HLSVideoEngine`). It reads 32-bit box sizes and size 0 ("to the end"); a 64-bit size stops
/// the walk, which movenc never writes into an init. Static helpers also support 64-bit box
/// headers and raw buffer scanning for demuxer, DASH, and still builders.
struct InitSegmentBoxes {
    struct Box {
        let start: Int
        let type: String
        let payload: Int
        let end: Int
    }

    struct Header: Equatable {
        let type: String
        /// 0 means "to the end of the enclosing space".
        let size: Int64
        let headerSize: Int
    }

    let bytes: [UInt8]

    init(_ data: Data) { bytes = [UInt8](data) }
    init(_ bytes: [UInt8]) { self.bytes = bytes }

    func u32(_ o: Int) -> UInt32? {
        guard o >= 0, o + 4 <= bytes.count else { return nil }
        return Self.readUInt32BE(bytes, at: o)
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

    /// Every track whose `hdlr` handler matches `handler` (e.g. `"soun"`, `"vide"`), in file order,
    /// paired with its `mdia`.
    func tracks(in moov: Box, handler: String) -> [(trak: Box, mdia: Box)] {
        boxes(moov.payload, moov.end).compactMap { trak in
            guard trak.type == "trak",
                  let mdia = child(trak, "mdia"),
                  let hdlr = child(mdia, "hdlr"),
                  fourcc(hdlr.payload + 8) == handler   // hdlr: version/flags(4) + pre_defined(4) + handler_type
            else { return nil }
            return (trak, mdia)
        }
    }

    /// Every track whose handler is `soun`, in file order, with its `mdia`.
    func soundTracks(in moov: Box) -> [(trak: Box, mdia: Box)] {
        tracks(in: moov, handler: "soun")
    }

    /// Every track whose handler is `vide`, in file order, with its `mdia`.
    func videoTracks(in moov: Box) -> [(trak: Box, mdia: Box)] {
        tracks(in: moov, handler: "vide")
    }

    /// The init bytes with `range` replaced by `insert`, and the size of each of `ancestors` moved
    /// by the difference. Every ancestor's header has to precede `range`, so its offset is the same
    /// after the splice. A size of 0 ("to the end of the file") stays true and is left alone.
    func spliceBytes(_ range: Range<Int>, with insert: [UInt8], ancestors: [Box]) -> [UInt8] {
        var out = Array(bytes[0..<range.lowerBound])
        out.append(contentsOf: insert)
        out.append(contentsOf: bytes[range.upperBound..<bytes.count])
        let delta = insert.count - range.count
        for ancestor in ancestors {
            guard let old = u32(ancestor.start), old != 0 else { continue }
            out.replaceSubrange(ancestor.start..<ancestor.start + 4,
                                with: Self.bigEndian(UInt32(Int(old) + delta)))
        }
        return out
    }

    func splice(_ range: Range<Int>, with insert: [UInt8], ancestors: [Box]) -> Data {
        Data(spliceBytes(range, with: insert, ancestors: ancestors))
    }

    // MARK: - Big-endian integers & FourCC

    static func readUInt16BE<C: RandomAccessCollection>(
        _ bytes: C, at o: Int
    ) -> UInt16 where C.Element == UInt8, C.Index == Int {
        let i = bytes.startIndex + o
        return (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1])
    }

    static func readUInt32BE<C: RandomAccessCollection>(
        _ bytes: C, at o: Int
    ) -> UInt32 where C.Element == UInt8, C.Index == Int {
        let i = bytes.startIndex + o
        return (UInt32(bytes[i]) << 24) | (UInt32(bytes[i + 1]) << 16)
            | (UInt32(bytes[i + 2]) << 8) | UInt32(bytes[i + 3])
    }

    static func readUInt64BE<C: RandomAccessCollection>(
        _ bytes: C, at o: Int
    ) -> UInt64 where C.Element == UInt8, C.Index == Int {
        (UInt64(readUInt32BE(bytes, at: o)) << 32) | UInt64(readUInt32BE(bytes, at: o + 4))
    }

    static func readFourCC<C: RandomAccessCollection>(
        _ bytes: C, at o: Int
    ) -> String where C.Element == UInt8, C.Index == Int {
        let i = bytes.startIndex + o
        return String(decoding: bytes[i..<(i + 4)], as: UTF8.self)
    }

    static func readPrintableFourCC(_ data: Data, at o: Int) -> String {
        guard o >= 0, o + 4 <= data.count else { return "" }
        let i = data.startIndex + o
        let slice = data[i..<(i + 4)]
        guard slice.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return "" }
        return String(decoding: slice, as: UTF8.self)
    }

    static func bigEndian16(_ v: UInt16) -> [UInt8] {
        [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }

    static func bigEndian(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }

    static func bigEndian64(_ v: UInt64) -> [UInt8] {
        bigEndian(UInt32(v >> 32 & 0xFFFF_FFFF)) + bigEndian(UInt32(v & 0xFFFF_FFFF))
    }

    // MARK: - Box writers

    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        bigEndian(UInt32(8 + payload.count)) + Array(type.utf8) + payload
    }

    static func fullBox(_ type: String, version: UInt8, flags: UInt32, _ payload: [UInt8]) -> [UInt8] {
        box(type, [version] + Array(bigEndian(flags).dropFirst()) + payload)
    }

    static func box(_ type: String, _ body: Data) -> Data {
        var out = Data(capacity: 8 + body.count)
        out.append(contentsOf: bigEndian(UInt32(8 + body.count)))
        out.append(contentsOf: type.utf8)
        out.append(body)
        return out
    }

    static func fullBox(_ type: String, version: UInt8, flags: UInt32, _ body: Data) -> Data {
        var payload = Data(capacity: 4 + body.count)
        payload.append(version)
        payload.append(contentsOf: bigEndian(flags & 0x00FF_FFFF).dropFirst())
        payload.append(body)
        return box(type, payload)
    }

    // MARK: - 64-bit-aware header parsing and raw buffer scanning

    static func boxHeader<C: RandomAccessCollection>(
        _ bytes: C, at offset: Int
    ) -> Header? where C.Element == UInt8, C.Index == Int {
        guard offset >= 0, offset + 8 <= bytes.count else { return nil }
        let size32 = readUInt32BE(bytes, at: offset)
        let type = readFourCC(bytes, at: offset + 4)
        if size32 == 1 {
            guard offset + 16 <= bytes.count else { return nil }
            let size = Int64(bitPattern: readUInt64BE(bytes, at: offset + 8))
            return size >= 16 ? Header(type: type, size: size, headerSize: 16) : nil
        }
        if size32 == 0 { return Header(type: type, size: 0, headerSize: 8) }
        return size32 >= 8 ? Header(type: type, size: Int64(size32), headerSize: 8) : nil
    }

    static func children<C: RandomAccessCollection>(
        _ bytes: C, from start: Int, to end: Int, maxCount: Int = 4096
    ) -> [(type: String, payload: Range<Int>)] where C.Element == UInt8, C.Index == Int {
        var out: [(String, Range<Int>)] = []
        var p = start
        while p + 8 <= end, out.count < maxCount {
            guard let box = boxHeader(bytes, at: p) else { break }
            let size = box.size == 0 ? Int64(end - p) : box.size
            // A largesize near Int64.max overflowed `p + size` and trapped on network input.
            guard size >= Int64(box.headerSize), size <= Int64(end - p) else { break }
            out.append((box.type, (p + box.headerSize)..<(p + Int(size))))
            p += Int(size)
        }
        return out
    }

    /// The payload range of the first top-level box of `type` (supports 32-bit, 64-bit, and size 0).
    static func topLevelPayload(_ type: String, in bytes: UnsafeBufferPointer<UInt8>) -> Range<Int>? {
        children(bytes, from: 0, to: bytes.count).first { $0.type == type }?.payload
    }

    /// Linearly scans `range` for the first 32-bit box matching `fourCC` whose declared size fits
    /// within `range`. A single-record probe stops at a malformed match. Other scans skip it.
    static func scanBox(
        _ fourCC: [UInt8],
        in bytes: UnsafeBufferPointer<UInt8>,
        range: Range<Int>,
        minSize: Int = 8,
        stopOnMalformedMatch: Bool = false
    ) -> Range<Int>? {
        guard fourCC.count == 4, range.count >= minSize else { return nil }
        var i = range.lowerBound + 4
        while i + 4 <= range.upperBound {
            if bytes[i] == fourCC[0], bytes[i + 1] == fourCC[1],
               bytes[i + 2] == fourCC[2], bytes[i + 3] == fourCC[3] {
                let start = i - 4
                let size = Int(readUInt32BE(bytes, at: start))
                if size >= minSize, start >= range.lowerBound, start + size <= range.upperBound {
                    return start..<(start + size)
                }
                if stopOnMalformedMatch { return nil }
            }
            i += 1
        }
        return nil
    }
}
