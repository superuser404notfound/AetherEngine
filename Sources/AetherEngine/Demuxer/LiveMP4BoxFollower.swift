import Foundation

/// Follows the top-level boxes of a live MP4 body as it is read, so that no read returns bytes of two
/// boxes and the end of each `mdat` is known. That is what `FragmentedLiveIndexTrim` needs from a source.
/// A box header is read by itself (8 bytes, 16 with a 64-bit size); its size then bounds the reads of the rest.
struct LiveMP4BoxFollower {
    private var header: [UInt8] = []
    private var remaining: Int64 = 0
    private var boxIsMediaData = false
    /// Set when a size cannot be followed (a box that runs to the end of the stream, or no box at all).
    private var isLost = false
    private(set) var endedOnMediaData = false
    private var sawMovie = false
    /// An `mdat` ahead of the `moov`: a finite file with its index at the end, which the demuxer would
    /// read to that end before it could say so.
    private(set) var mediaDataCameFirst = false

    private var headerLength: Int {
        header.count >= 8 && header[0..<4].elementsEqual([0, 0, 0, 1]) ? 16 : 8
    }

    func readLimit(_ size: Int32) -> Int32 {
        guard !isLost else { return size }
        let wanted = remaining > 0 ? remaining : Int64(headerLength - header.count)
        return Int32(min(Int64(size), wanted))
    }

    /// `bytes` are the ones one read returned, within `readLimit`.
    mutating func consumed(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard !isLost, !bytes.isEmpty else { return }
        endedOnMediaData = false
        if remaining > 0 {
            remaining -= Int64(bytes.count)
        } else {
            header.append(contentsOf: bytes)
            guard header.count == headerLength else { return }
            let size = header.count == 16
                ? header[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                : header[0..<4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard size >= UInt64(header.count), size <= UInt64(Int64.max) else { isLost = true; return }
            boxIsMediaData = header[4..<8].elementsEqual("mdat".utf8)
            if header[4..<8].elementsEqual("moov".utf8) { sawMovie = true }
            if boxIsMediaData, !sawMovie { mediaDataCameFirst = true }
            remaining = Int64(size) - Int64(header.count)
            header.removeAll(keepingCapacity: true)
        }
        endedOnMediaData = remaining == 0 && boxIsMediaData
    }
}
