import Foundation

/// AE#859: serves a `DASHVirtualLayout` as one seekable byte stream. The header is in memory; every
/// other byte comes from the representation file that holds it, through one seekable reader per
/// representation and a small block cache in front of each.
///
/// The cache is what keeps the request count at what a DASH player would spend. libavformat reads
/// an interleaved file sample by sample in decode order, which in this layout alternates between a
/// video fragment and the audio fragments next to it, and every switch is an AVIO seek and a fresh
/// buffer fill. A ranged reader with one window answers each return to the video fragment with a new
/// request a few kilobytes behind the last one (measured: 1042 requests for 45 s of one video file).
/// With the last few subsegments of each file kept, those returns are memory reads, and each file is
/// fetched forward once, one subsegment per request, the next one already on its way (AE#1212).
///
/// The moofs are rewritten on the way out (`DASHFragmentPatcher`). Their positions are only known
/// once read, so each piece is scanned box by box up to the end of whatever range is being read,
/// through the same cache and just ahead of the bytes the read is about to return anyway.
final class DASHVirtualMP4Reader: IOReader, SourceTransferCounting, @unchecked Sendable {

    private let layout: DASHVirtualLayout
    private let sources: [IOReader]
    private let caches: [SubsegmentCache]
    private let lock = NSLock()
    private var position: Int64 = 0

    /// Per piece: the offset (relative to the piece) of the first box not scanned yet, and the
    /// patches found in front of it. Only touched under `lock`.
    private var scans: [Int: (next: Int64, patches: [DASHFragmentPatcher.Patch])] = [:]

    /// A moof larger than this is not one, the scan stops trusting the piece.
    private static let moofCeiling: Int64 = 32 * 1024 * 1024

    /// `fetchesAhead` is off for a reader that seeks at random (scrub stills), where a fetch ahead is
    /// a whole subsegment nobody reads. `budgetParents` are origins whose request ceiling also binds
    /// the representation files: the manifest's, where the host's `maxConcurrentSourceRequests` is
    /// registered while a `BaseURL` may point the media at a CDN.
    init(layout: DASHVirtualLayout, sources: [IOReader], fetchesAhead: Bool = true, budgetParents: [URL] = []) {
        precondition(sources.count == layout.trackIDMaps.count)
        self.layout = layout
        self.sources = sources
        caches = sources.indices.map { s in
            SubsegmentCache(reader: sources[s],
                            spans: layout.pieces.filter { $0.source == s }.map { ($0.sourceOffset, $0.sourceOffset + $0.size) },
                            label: "source \(s)", fetchesAhead: fetchesAhead, budgetParents: budgetParents)
        }
    }

    var totalSize: Int64 { layout.totalSize }

    /// AE#1212: requests the first subsegment of every file at once. The open reads each of them
    /// before it returns (the first moof of each track), and asking for them one after another as the
    /// demuxer reaches them cost one first byte and transfer per file in series.
    func prefetchOpeningSubsegments() {
        for s in caches.indices {
            if let first = layout.pieces.first(where: { $0.source == s }) {
                caches[s].prefetch(at: first.sourceOffset)
            }
        }
    }

    /// AE#1075: see `DASHVirtualLayout.randomAccessStartsSeconds`.
    var randomAccessStartsSeconds: [Double] { layout.randomAccessStartsSeconds }
    var interleaveLeadSeconds: Double { layout.interleaveLeadSeconds }
    var videoSubsegmentSeconds: Double { layout.videoSubsegmentSeconds }

    var discImageProbeEnabled: Bool { false }

    var sourceBytesFetched: Int64 {
        sources.reduce(0) { $0 + (($1 as? SourceTransferCounting)?.sourceBytesFetched ?? 0) }
    }

    /// Never reads across a piece boundary, so a buffer fill that starts in one track's fragment
    /// does not pull the next track's reader ahead of where its own samples are read. A short read
    /// is part of the AVIO contract.
    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        lock.lock()
        defer { lock.unlock() }
        guard position < layout.totalSize else { return 0 }
        let want = Int64(size)
        let headerCount = Int64(layout.header.count)
        if position < headerCount {
            let n = min(want, headerCount - position)
            layout.header.withUnsafeBufferPointer { src in
                buffer.update(from: src.baseAddress! + Int(position), count: Int(n))
            }
            position += n
            return Int32(n)
        }
        guard let index = layout.pieceIndex(containing: position) else { return 0 }
        let piece = layout.pieces[index]
        let within = position - piece.virtualOffset
        let n = min(want, piece.size - within)
        let patches = scan(index, through: within + n)
        let got = caches[piece.source].copy(at: piece.sourceOffset + within, into: buffer, count: n)
        guard got > 0 else { return -1 }
        for patch in patches {
            let lo = max(patch.offset, within)
            let hi = min(patch.offset + Int64(patch.bytes.count), within + got)
            guard lo < hi else { continue }
            for k in lo..<hi {
                buffer[Int(k - within)] = patch.bytes[Int(k - patch.offset)]
            }
        }
        position += got
        return Int32(got)
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let target: Int64
        switch whence {
        case 65536: return layout.totalSize  // AVSEEK_SIZE
        case SEEK_SET: target = offset
        case SEEK_CUR: target = position + offset
        case SEEK_END: target = layout.totalSize + offset
        default: return -1
        }
        guard target >= 0 else { return -1 }
        position = target
        return target
    }

    /// AE#1212: a fetch running ahead holds its file's reader, so it is stopped and waited for before
    /// the readers close (a request started on a closed reader's session is an exception, not an error).
    func close() {
        let running = caches.flatMap { $0.shutDown() }
        if !running.isEmpty {
            // `cancel()` cancels the tasks a session has at that moment, so a fetch that was between
            // two attempts would start its next one untouched and close would wait out a whole block.
            // Cancelling again until each has ended closes that gap.
            sources.forEach { $0.cancel() }
            for pending in running {
                while !pending.wait(timeout: 0.05) { sources.forEach { $0.cancel() } }
            }
        }
        sources.forEach { $0.close() }
    }

    func cancel() {
        sources.forEach { $0.cancel() }
    }

    func makeIndependentReader() -> IOReader? {
        var forks: [IOReader] = []
        for source in sources {
            guard let fork = source.makeIndependentReader() else {
                forks.forEach { $0.close() }
                return nil
            }
            forks.append(fork)
        }
        return DASHVirtualMP4Reader(layout: layout, sources: forks)
    }

    // MARK: - Private

    private func readBytes(_ source: Int, at offset: Int64, count: Int64) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: Int(count))
        let got = bytes.withUnsafeMutableBufferPointer {
            caches[source].copy(at: offset, into: $0.baseAddress!, count: count)
        }
        return got == count ? bytes : nil
    }

    /// The patches of piece `index` that start before `end`, scanning further into the piece first
    /// if it has not been scanned that far.
    private func scan(_ index: Int, through end: Int64) -> [DASHFragmentPatcher.Patch] {
        let piece = layout.pieces[index]
        var state = scans[index] ?? (0, [])
        while state.next < end, state.next + 8 <= piece.size {
            let at = piece.sourceOffset + state.next
            guard let head = readBytes(piece.source, at: at, count: min(16, piece.size - state.next)) else { break }
            var size = Int64(MP4Box.u32(head, 0))
            if size == 1, head.count >= 16 { size = Int64(bitPattern: MP4Box.u64(head, 8)) }
            if size == 0 { size = piece.size - state.next }
            guard size >= 8, size <= piece.size - state.next else {
                EngineLog.emit("[DASH] piece \(index): a box at +\(state.next) runs past its subsegment; "
                               + "the rest of it is served unpatched", category: .demux)
                state.next = piece.size
                break
            }
            let type = MP4Box.fourCC(head, 4)
            if type == "moof" {
                guard size <= Self.moofCeiling, let moof = readBytes(piece.source, at: at, count: size) else { break }
                let delta = piece.virtualOffset - piece.sourceOffset
                state.patches += DASHFragmentPatcher.moofPatches(
                    moof, idMap: layout.trackIDMaps[piece.source], sourceToVirtualDelta: delta
                ).map { .init(offset: $0.offset + state.next, bytes: $0.bytes) }
            } else if DASHFragmentPatcher.retypedTopLevelBoxes.contains(type) {
                state.patches.append(.init(offset: state.next + 4, bytes: Array("free".utf8)))
            }
            state.next += size
        }
        scans[index] = state
        return state.patches
    }

    /// The subsegments of one representation file, fetched whole (AE#1212).
    ///
    /// The sidx already says where every subsegment of the file starts and ends, so a block is a
    /// subsegment (or a `maxBlock` slice of a larger one) and costs exactly one ranged request. The
    /// earlier cache cut the file into 1 MiB blocks counted from byte 0 and filled each through the
    /// ranged reader's adaptive window, so the first video and audio reads each re-fetched the file's
    /// head and ramped 256 KiB, 512 KiB, 1 MiB in serial requests: 3.5 MB in six requests before the
    /// first frame of a 480p Bilibili title that needs about 400 KB (fixture at 150 ms first byte and
    /// 8 Mb/s: 4.8 s to open; device logs: 10 to 23 s on a slower link).
    ///
    /// A source that can fetch a range on its own (`ByteRangeFetching`, the HTTP reader) also gets
    /// the next block requested whenever a block is read, from the cache or not, so playback keeps one
    /// request in flight per file instead of paying each first byte in series. Other sources are read
    /// in place.
    ///
    /// Only a whole block is kept. A short answer is a failed fetch, never a block: kept, it served the
    /// end of the short body as the end of the subsegment, and the demuxer read `partial file` there.
    ///
    /// Memory per file: at most `byteBudget` kept plus one `maxBlock` in flight, 12 MiB, reached only
    /// where a subsegment is 4 MiB or more (4K); a 480p one is about 330 KB. The 1 MiB block cache before
    /// held 8 MiB per file.
    final class SubsegmentCache: @unchecked Sendable {
        static let maxBlock: Int64 = 4 * 1024 * 1024
        /// Kept bytes per file, beyond which the least recently used block goes: the block being read
        /// and the next one, at the largest. Two blocks at the least.
        static let byteBudget: Int64 = 2 * maxBlock
        /// Fetches logged one by one per reader: the open and the first segments (AE#1212 tracing).
        static let tracedFetches = 12

        private let reader: IOReader
        private let fetcher: ByteRangeFetching?
        private let fetchesAhead: Bool
        private let budgetParents: [URL]
        private let label: String
        /// Start and end (exclusive) of every subsegment of this file, in file order.
        private let spans: [(start: Int64, end: Int64)]
        private let fileSize: Int64

        private let lock = NSLock()
        private var blocks: [Int64: [UInt8]] = [:]
        private var recency: [Int64] = []
        private var inFlight: [Int64: Pending] = [:]
        private var fetchCount = 0
        private var shutDownCalled = false

        final class Pending: @unchecked Sendable {
            let done = DispatchSemaphore(value: 0)
            /// Stops the fetch once the read has jumped away from it (AE#1219).
            let stop = RangeFetchStop()
            var bytes: [UInt8]?
            /// Returns once the fetch has ended, for any number of callers.
            func wait() {
                done.wait()
                done.signal()
            }
            /// True once the fetch has ended, false when `timeout` ran out first.
            func wait(timeout: TimeInterval) -> Bool {
                guard done.wait(timeout: .now() + timeout) == .success else { return false }
                done.signal()
                return true
            }
        }

        /// Starts no more fetches ahead and returns the ones still running.
        func shutDown() -> [Pending] {
            lock.withLock {
                shutDownCalled = true
                return Array(inFlight.values)
            }
        }

        init(reader: IOReader, spans: [(start: Int64, end: Int64)], label: String,
             fetchesAhead: Bool = true, budgetParents: [URL] = []) {
            self.reader = reader
            fetcher = reader as? ByteRangeFetching
            self.fetchesAhead = fetchesAhead
            self.budgetParents = budgetParents
            self.spans = spans.sorted { $0.start < $1.start }
            self.label = label
            fileSize = reader.seek(offset: 0, whence: 65536)
        }

        /// Copies up to `count` bytes from `offset`; returns how many, or -1 when the first byte
        /// cannot be read.
        func copy(at offset: Int64, into out: UnsafeMutablePointer<UInt8>, count: Int64) -> Int64 {
            var done: Int64 = 0
            while done < count {
                let at = offset + done
                guard let (start, block) = block(containing: at), at - start < Int64(block.count) else { break }
                let n = min(count - done, Int64(block.count) - (at - start))
                block.withUnsafeBufferPointer { src in
                    (out + Int(done)).update(from: src.baseAddress! + Int(at - start), count: Int(n))
                }
                done += n
            }
            return done > 0 ? done : -1
        }

        /// The block holding `offset`: inside a subsegment, a `maxBlock` slice of it counted from its
        /// start; outside every subsegment (never served by the layout), a `maxBlock` slice of the file.
        func range(containing offset: Int64) -> (start: Int64, end: Int64)? {
            guard offset >= 0, fileSize <= 0 || offset < fileSize else { return nil }
            let hit = span(containing: offset)
            let fileEnd = fileSize > 0 ? fileSize : Int64.max
            // A sidx that claims more than the file holds would otherwise ask past its end and fail
            // the whole block; the bytes that exist are served, as the 1 MiB cache did.
            let (base, limit) = hit.map { ($0.start, min($0.end, fileEnd)) } ?? (0, fileEnd)
            let start = base + (offset - base) / Self.maxBlock * Self.maxBlock
            return (start, min(limit, start + Self.maxBlock))
        }

        private func span(containing offset: Int64) -> (start: Int64, end: Int64)? {
            var lo = 0, hi = spans.count - 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                if spans[mid].end <= offset { lo = mid + 1 } else if spans[mid].start > offset { hi = mid - 1 } else { return spans[mid] }
            }
            return nil
        }

        private func block(containing offset: Int64) -> (Int64, [UInt8])? {
            guard let range = range(containing: offset) else { return nil }
            lock.lock()
            if let hit = blocks[range.start] {
                touch(range.start)
                lock.unlock()
                prefetch(after: range)
                return (range.start, hit)
            }
            let pending = inFlight[range.start]
            lock.unlock()
            if pending == nil { stopFetchesAhead(besides: range) }
            var bytes: [UInt8]?
            if let pending {
                pending.wait()
                bytes = pending.bytes
            }
            // A fetch ahead that failed is asked again here, where the read needs it.
            if bytes == nil { bytes = fetch(range, prefetch: false) }
            guard let bytes else { return nil }
            lock.lock()
            store(range.start, bytes)
            lock.unlock()
            prefetch(after: range)
            return (range.start, bytes)
        }

        /// AE#1219: a read that misses the cache with nothing in flight for its block has jumped (a seek,
        /// a start position, a run of scrubs), so the fetches ahead of where it was are bytes nobody will
        /// read next. Running on, each kept a connection and a slot of the origin's budget beside the
        /// request the jump waits for, and a 4 MiB block landing late could push one the read still uses
        /// out of `byteBudget`. Every one is stopped except a fetch of the block right after `range`,
        /// which the read is about to want. A return into a cached block is a hit and stops nothing, since
        /// libavformat moves back and forth between a moof and its mdat all the time.
        private func stopFetchesAhead(besides range: (start: Int64, end: Int64)) {
            let next = fileSize <= 0 || range.end < fileSize ? self.range(containing: range.end)?.start : nil
            let stale = lock.withLock { inFlight.filter { $0.key != next }.map(\.value) }
            stale.forEach { $0.stop.stop() }
        }

        /// Requests the block after `range` in the background, once, when the source can fetch a
        /// range without its read cursor.
        private func prefetch(after range: (start: Int64, end: Int64)) {
            guard fileSize <= 0 || range.end < fileSize else { return }
            prefetch(at: range.end)
        }

        /// Requests the block holding `offset` in the background, once, when the source can fetch a
        /// range without its read cursor.
        ///
        /// Only inside a subsegment: past the last one, or in a gap between two, there is nothing the
        /// layout will serve, and a fetch there would be up to `maxBlock` of bytes nobody reads.
        ///
        /// A fetch ahead is speculative, so it never pushes an origin past its ceiling. Where one is
        /// set (`LoadOptions.maxConcurrentSourceRequests`, or one learned from 429/503 refusals) the
        /// reads stay serial, one request at a time as before; otherwise each fetch ahead takes a free
        /// slot without waiting (`tryAcquire`), so a pacer's quiet period holds them back too.
        func prefetch(at offset: Int64) {
            guard fetchesAhead, let fetcher, span(containing: offset) != nil,
                  let next = self.range(containing: offset) else { return }
            // Every read passes here, cache hits included, so the cheap local answer comes first and
            // the shared budget is asked only for a fetch that would really start.
            let needed = lock.withLock { !shutDownCalled && blocks[next.start] == nil && inFlight[next.start] == nil }
            guard needed else { return }
            var ticket: OriginRequestBudget.Ticket?
            if let url = fetcher.budgetURL {
                let budget = OriginRequestBudget.shared
                guard budget.limit(for: url) == nil, budgetParents.allSatisfy({ budget.limit(for: $0) == nil }),
                      let granted = budget.tryAcquire(for: url, label: "dash-ahead") else { return }
                ticket = granted
            }
            lock.lock()
            guard !shutDownCalled, blocks[next.start] == nil, inFlight[next.start] == nil else {
                lock.unlock()
                OriginRequestBudget.shared.release(ticket)
                return
            }
            let pending = Pending()
            inFlight[next.start] = pending
            lock.unlock()
            DispatchQueue.global(qos: .userInitiated).async { [self, ticket] in
                let bytes = fetch(next, prefetch: true, stop: pending.stop)
                OriginRequestBudget.shared.release(ticket)
                lock.lock()
                inFlight[next.start] = nil
                // A stopped fetch that finished anyway is not stored, or a late block could still push
                // out one the read uses. A read waiting on it takes the bytes from `pending`.
                if let bytes, !pending.stop.isStopped { store(next.start, bytes) }
                lock.unlock()
                pending.bytes = bytes
                pending.done.signal()
            }
        }

        private func fetch(_ range: (start: Int64, end: Int64), prefetch: Bool, stop: RangeFetchStop? = nil) -> [UInt8]? {
            let length = Int(range.end - range.start)
            let began = DispatchTime.now().uptimeNanoseconds
            var bytes: [UInt8]?
            if let fetcher {
                bytes = fetcher.fetchRange(offset: range.start, length: length, stop: stop)
            } else if reader.seek(offset: range.start, whence: SEEK_SET) == range.start {
                var buffer = [UInt8](repeating: 0, count: length)
                var got = 0
                while got < length {
                    let r = buffer.withUnsafeMutableBufferPointer { buf in
                        autoreleasepool { reader.read(buf.baseAddress! + got, size: Int32(length - got)) }
                    }
                    if r <= 0 { break }
                    got += Int(r)
                }
                bytes = got == length ? buffer : nil
            }
            // A body cut short is a failure; the caller asks again rather than keep the short one.
            if let got = bytes, got.count != length { bytes = nil }
            lock.lock()
            fetchCount += 1
            let ordinal = fetchCount
            lock.unlock()
            if ordinal <= Self.tracedFetches {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
                EngineLog.emit("[DASH] fetch #\(ordinal) \(label) bytes \(range.start)-\(range.end - 1) "
                               + "(\(length / 1024) KiB\(prefetch ? ", ahead" : "")): "
                               + (bytes.map { "\($0.count) B" } ?? (stop?.isStopped == true ? "stopped" : "failed"))
                               + " in \(String(format: "%.0f", ms)) ms", category: .demux)
            }
            return bytes
        }

        /// Under `lock`.
        private func store(_ start: Int64, _ bytes: [UInt8]) {
            if blocks[start] == nil { recency.append(start) } else { touch(start) }
            blocks[start] = bytes
            var held = blocks.values.reduce(Int64(0)) { $0 + Int64($1.count) }
            while held > Self.byteBudget, recency.count > 2 {
                let old = recency.removeFirst()
                held -= Int64(blocks.removeValue(forKey: old)?.count ?? 0)
            }
        }

        /// Under `lock`.
        private func touch(_ start: Int64) {
            guard recency.last != start else { return }
            recency.removeAll { $0 == start }
            recency.append(start)
        }
    }
}

/// A source that can fetch a byte range on its own, without moving its read cursor, and may be asked
/// to from another thread while it is being read (AE#1212). The DASH cache uses it to request each
/// subsegment exactly, in one request, and the next one ahead of the read.
protocol ByteRangeFetching: AnyObject {
    /// The bytes `offset..<offset + length`, or nil when they could not be fetched or `stop` was
    /// stopped first. A stop ends the request in flight (AE#1219).
    func fetchRange(offset: Int64, length: Int, stop: RangeFetchStop?) -> [UInt8]?
    /// The origin whose request budget a fetch ahead is charged to; nil for a source with none.
    var budgetURL: URL? { get }
}

extension ByteRangeFetching {
    var budgetURL: URL? { nil }
}

/// Stops one range fetch from another thread (AE#1219). The fetch attaches what ends its request in
/// flight; stopping runs it, and a fetch that finds the stop already set sends nothing more.
final class RangeFetchStop: @unchecked Sendable {
    private let lock = NSCondition()
    private var stopped = false
    private var cancelInFlight: (@Sendable () -> Void)?

    var isStopped: Bool { lock.withLock { stopped } }

    func stop() {
        let cancel = lock.withLock {
            stopped = true
            lock.broadcast()
            defer { cancelInFlight = nil }
            return cancelInFlight
        }
        cancel?()
    }

    /// Waits `seconds`, or less when the stop comes first, so a retry's backoff does not hold the
    /// origin's budget slot after the read has jumped away.
    func sleep(for seconds: TimeInterval) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        lock.withLock {
            while !stopped, lock.wait(until: deadline) {}
        }
    }

    /// Holds `cancel` until `detach`. False when already stopped: the caller sends nothing.
    func attach(_ cancel: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            guard !stopped else { return false }
            cancelInFlight = cancel
            return true
        }
    }

    func detach() {
        lock.withLock { cancelInFlight = nil }
    }
}
