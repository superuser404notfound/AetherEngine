import Foundation

/// Bounded blocking byte queue between the HLS fetch loop (writer) and demux thread (reader). NSCondition-based; `finish()` signals EOF, `cancel()` signals error. Capacity is a soft bound: write blocks while at/above capacity then appends the whole chunk (overshoot = at most one chunk).
///
/// Storage is a queue of whole written chunks plus a head offset into the front one, the same shape
/// `HLSVODIngestReader` uses: a consumed chunk is dropped with `Array.removeFirst` (an Array op, not
/// `Data.removeFirst`'s slice-leak, AetherEngine 70430de). Earlier this was one `Data` re-based with
/// `subdata` on every read, which re-copies whatever is still queued: draining a full 16 MB FIFO in
/// 256 KB reads did about 64 reads averaging an 8 MB copy each, roughly 512 MB of memcpy for 16 MB
/// delivered (audit NET-8).
final class ByteFIFO: @unchecked Sendable {
    private let capacity: Int
    private let condition = NSCondition()
    private var queue: [Data] = []
    /// Parallel to `queue`: the chunk is the last of a segment, and a read stops at its end.
    private var chunkEndsSegment: [Bool] = []
    /// The last read stopped at the end of a chunk written with `endsSegment`.
    private var lastReadEndedOnSegment = false
    private var headOffset = 0
    private var pendingCount = 0
    private var finished = false
    private var cancelled = false
    /// Callers parked in `read` or `write`, guarded by the condition above. A reader from another
    /// thread only gets the lock while a caller sits in `wait()`, so a non-zero read proves the
    /// park: that is what a test needs before it feeds or cancels the queue, and a sleep long
    /// enough to "probably" have parked the caller is a margin against scheduling instead.
    private var parked = 0
    var parkedWaiterCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return parked
    }

    var queuedByteCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return pendingCount
    }

    /// AE#684: nothing queued and a caller waiting for more. A writer only parks at capacity, so with
    /// the queue empty the parked caller is the reader, and everything written so far is consumed.
    var isEmptyWithReaderParked: Bool {
        condition.lock()
        defer { condition.unlock() }
        return queue.isEmpty && parked > 0 && !finished && !cancelled
    }

    init(capacity: Int) {
        self.capacity = capacity
    }

    /// True when the bytes read so far end exactly where a segment written with `endsSegment` ends,
    /// so the next read starts a new segment. A fragmented MP4 demuxer can drop its index there.
    var lastReadEndedOnSegmentBoundary: Bool {
        condition.lock()
        defer { condition.unlock() }
        return lastReadEndedOnSegment
    }

    /// Append, blocking while at capacity. Returns false when finished or cancelled. With `endsSegment`
    /// no read returns bytes past the end of this chunk together with bytes before it.
    func write(_ data: Data, endsSegment: Bool = false) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        // Empty writes neither occupy capacity nor make a reader's EOF condition true.
        if data.isEmpty { return !finished && !cancelled }
        parked += 1
        while pendingCount >= capacity && !finished && !cancelled {
            condition.wait()
        }
        parked -= 1
        if finished || cancelled { return false }
        queue.append(data)
        chunkEndsSegment.append(endsSegment)
        pendingCount += data.count
        condition.broadcast()
        return true
    }

    /// Blocking read. Returns: >0 bytes copied; 0 = EOF (finished + drained); -1 = cancelled or invalid length.
    func read(into buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        guard maxLength > 0 else { return -1 }
        condition.lock()
        defer { condition.unlock() }
        parked += 1
        while queue.isEmpty && !finished && !cancelled {
            condition.wait()
        }
        parked -= 1
        if cancelled { return -1 }
        guard !queue.isEmpty else { return 0 } // finished + drained

        var copied = 0
        lastReadEndedOnSegment = false
        while copied < maxLength, !queue.isEmpty {
            let available = queue[0].count - headOffset
            let n = min(maxLength - copied, available)
            queue[0].withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                buffer.advanced(by: copied).update(
                    from: base.assumingMemoryBound(to: UInt8.self).advanced(by: headOffset), count: n)
            }
            headOffset += n
            copied += n
            pendingCount -= n
            if headOffset == queue[0].count {
                queue.removeFirst()
                let endsSegment = chunkEndsSegment.removeFirst()
                headOffset = 0
                if endsSegment {
                    lastReadEndedOnSegment = true
                    break
                }
            }
        }
        condition.broadcast()
        return copied
    }

    func finish() {
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        cancelled = true
        queue.removeAll()
        chunkEndsSegment.removeAll()
        headOffset = 0
        pendingCount = 0
        condition.broadcast()
        condition.unlock()
    }
}
