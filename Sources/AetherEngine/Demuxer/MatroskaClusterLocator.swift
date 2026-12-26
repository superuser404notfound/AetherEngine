import Foundation

/// AE#1320: finds the Matroska Cluster just before a time in a file whose Cues are missing.
///
/// Without an index entry past the target, `matroska_read_seek` parses every cluster from the last entry it
/// has up to the target, so a resume at 30 minutes read 6 GB first. Every Cluster carries its own timestamp,
/// so a few reads at guessed offsets find the right one.
enum MatroskaClusterLocator {
    struct Cluster: Equatable {
        /// Byte offset of the Cluster ID.
        let position: Int64
        /// The Cluster's Timestamp, in segment ticks.
        let ticks: Int64
    }

    struct Result: Equatable {
        /// The latest cluster found at or before the target, `start` when no probe found a later one.
        let cluster: Cluster
        let probes: Int
        let bytesRead: Int64
    }

    static let chunkBytes = 256 << 10
    static let maxProbes = 16
    /// AE#1441: probes of one whole seek where the host asked for few requests (a held connection, one request
    /// at a time). Each probe is a request there, and so is the read from the landing. Most searches end after 4 or 5.
    /// Cut off at 3, one lands up to 700 s early on an uneven bit rate, and reading on from there took over 30 s.
    static let maxProbesOnSparingOrigin = 8
    /// A Cluster header (ID, 8-byte size, CRC-32, Timestamp, next element ID) fits in this.
    static let headerBytes = 48

    /// Narrows `[start, size)` to a cluster at most `window` ticks before `target`. Guesses are interpolated on
    /// the bytes between the two nearest known clusters; every third one halves the range instead, since
    /// interpolation closes in from one side only on a file with an uneven bit rate. `read` answers the bytes
    /// at an offset, fewer at the end of the file, or nil to stop.
    static func locate(
        target: Int64, window: Int64, start: Cluster, size: Int64, endTicks: Int64, maxProbes: Int = maxProbes,
        read: (_ offset: Int64, _ count: Int) -> [UInt8]?
    ) -> Result {
        var low = start
        var highPosition = size
        var highTicks = max(endTicks, target &+ 1)
        var probes = 0
        var bytesRead: Int64 = 0
        while probes < maxProbes, target - low.ticks > window, highPosition - low.position > Int64(headerBytes) {
            probes += 1
            let span = highPosition - low.position
            let fraction = probes % 3 == 0 || highTicks <= low.ticks
                ? 0.5
                : Double(target - window / 2 - low.ticks) / Double(highTicks - low.ticks)
            let guess = min(highPosition - 1, low.position + max(1, Int64(Double(span) * min(max(fraction, 0), 1))))
            let found = firstCluster(from: guess, to: highPosition, notBefore: low.ticks, bytesRead: &bytesRead, read: read)
            switch found {
            case .cluster(let cluster) where cluster.ticks <= target:
                low = cluster
            case .cluster(let cluster):
                highPosition = guess
                highTicks = cluster.ticks
            case .none:
                highPosition = guess
            case .readFailed:
                return Result(cluster: low, probes: probes, bytesRead: bytesRead)
            }
        }
        return Result(cluster: low, probes: probes, bytesRead: bytesRead)
    }

    private enum Found {
        case cluster(Cluster)
        case none
        case readFailed
    }

    /// The first Cluster whose ID starts in `[offset, limit)`.
    private static func firstCluster(
        from offset: Int64, to limit: Int64, notBefore floor: Int64, bytesRead: inout Int64,
        read: (_ offset: Int64, _ count: Int) -> [UInt8]?
    ) -> Found {
        var base = offset
        var carry: [UInt8] = []
        while base < limit {
            guard let chunk = read(base + Int64(carry.count), chunkBytes) else { return .readFailed }
            bytesRead += Int64(chunk.count)
            let atEnd = chunk.count < chunkBytes
            let bytes = carry + chunk
            // A header cut off by the end of the buffer is read again with the next chunk.
            let scanEnd = atEnd ? bytes.count : bytes.count - headerBytes
            var i = 0
            while i < scanEnd, base + Int64(i) < limit {
                if bytes[i] == 0x1F, let ticks = clusterTicks(bytes, at: i), ticks >= floor {
                    return .cluster(Cluster(position: base + Int64(i), ticks: ticks))
                }
                i += 1
            }
            if atEnd { return .none }
            carry = Array(bytes[scanEnd...])
            base += Int64(scanEnd)
        }
        return .none
    }

    /// The Timestamp of the Cluster whose ID is at `p`, nil when the bytes there are no Cluster header. The ID's
    /// four bytes also turn up in video payload, so what follows has to read as a Cluster as well.
    static func clusterTicks(_ bytes: [UInt8], at p: Int) -> Int64? {
        guard p + 4 < bytes.count, bytes[p] == 0x1F, bytes[p + 1] == 0x43, bytes[p + 2] == 0xB6, bytes[p + 3] == 0x75,
              let size = Demuxer.ebmlVarint(bytes, at: p + 4) else { return nil }
        var q = p + 4 + size.length
        // ffmpeg writes a CRC-32 element first; the Timestamp follows.
        if q + 6 <= bytes.count, bytes[q] == 0xBF, bytes[q + 1] == 0x84 { q += 6 }
        guard q < bytes.count, bytes[q] == 0xE7, let length = Demuxer.ebmlVarint(bytes, at: q + 1),
              !length.isUnknown, (1...8).contains(length.value) else { return nil }
        let first = q + 1 + length.length
        let next = first + Int(length.value)
        guard next < bytes.count else { return nil }
        let ticks = bytes[first..<next].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        // SimpleBlock, BlockGroup, PrevSize, Position, SilentTracks, Void, CRC-32.
        guard ticks < 1 << 53, [0xA3, 0xA0, 0xAB, 0xA7, 0x58, 0xEC, 0xBF].contains(bytes[next]) else { return nil }
        return Int64(ticks)
    }
}
