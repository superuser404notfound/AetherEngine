import Foundation
import AetherLibavutil

/// The last few seconds of SOURCE packets, kept so a recording can start behind the live edge
/// (AE#1257).
///
/// The recording tap hands every packet it sees to `append` as well. That call only copies the bytes
/// into memory; a serial queue of the ring's own writes them into chunk files, so the pump thread
/// never waits on the disk. When the disk falls behind by more than `stagingCeilingBytes`, the ring
/// throws its history away rather than grow memory. The reach shrinks, playback never waits.
///
/// The ring holds one continuous timestamp axis. A timestamp that goes back, or jumps ahead by more
/// than `seamSeconds`, clears it first. A shorter jump stays in it; on the software route `LiveFoldAxis` maps both sides.
///
/// A recording takes a `RecordingLookbackCursor`, a snapshot of the packets from the start point at
/// or before its `from` up to the newest one appended. The snapshot holds its chunk files and staged
/// bytes itself, so eviction and clears go on underneath it and a replay never loses a packet.
final class RecordingLookbackRing: @unchecked Sendable {

    static let persistQueueLabel = "de.superuser404.aether.recording.lookback"

    /// A jump bigger than this between two packets of the seam stream is a new axis, not a gap.
    static let seamSeconds = 10.0

    /// One chunk file. Deleted when the last holder (the ring or a cursor) lets go.
    final class ChunkFile: @unchecked Sendable {
        let url: URL
        let fd: Int32
        /// The sequence number of the first packet written into it.
        let firstSeq: UInt64
        fileprivate(set) var bytes = 0

        init(url: URL, firstSeq: UInt64) throws {
            self.url = url
            self.firstSeq = firstSeq
            fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        }

        #if DEBUG
        /// Test-only: told each deleted file and the label of the queue it is deleted on. Process-wide, so a
        /// test filters by its own ring's directory: other rings release their chunks at the same time.
        nonisolated(unsafe) static var deleteObserverForTesting: ((URL, String) -> Void)?
        #endif

        deinit {
            #if DEBUG
            if let observe = Self.deleteObserverForTesting {
                observe(url, String(cString: __dispatch_queue_get_label(nil)))
            }
            #endif
            Darwin.close(fd)
            unlink(url.path)
        }
    }

    enum Location {
        case staged(Data)
        case disk(ChunkFile, offset: Int, length: Int)
    }

    struct Entry {
        let seq: UInt64
        let streamIndex: Int32
        let pts: Int64
        let dts: Int64
        let duration: Int64
        let isKeyframe: Bool
        let seconds: Double
        let isStart: Bool
        /// `seconds` plus the packet's own duration, so where the media it carries ends.
        let endSeconds: Double
        let length: Int
        var location: Location
    }

    private let directory: URL
    private let lookbackSeconds: Double
    private let videoStreamIndex: Int32?
    private let timeBases: [Int32: AVRational]
    private let ceilingBytes: Int
    private let stagingCeilingBytes: Int
    private let chunkBytes: Int

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var head = 0
    private var nextSeq: UInt64 = 0
    private var storedBytes = 0
    private var _stagedBytes = 0
    /// Sequence numbers waiting for the disk, read from `pendingHead` on. An index rather than
    /// `removeFirst`, which shifted the whole backlog per packet under the lock the read loop takes.
    private var pendingPersist: [UInt64] = []
    private var pendingHead = 0
    private var persistScheduled = false
    private var chunks: [ChunkFile] = []
    private var lastSeamSeconds: [Int32: Double] = [:]
    private var _clearCount = 0
    private var _pinnedCount = 0
    private var closed = false
    /// Chunk files the ring let go of. Dropped on the persist queue, so an unlink never runs on the
    /// read loop that appended (review finding 3).
    private var releasing: [ChunkFile] = []
    private let persistQueue = DispatchQueue(label: RecordingLookbackRing.persistQueueLabel, qos: .utility)

    #if DEBUG
    /// Test-only: runs at the start of every persist pass, so a test can stall the disk.
    nonisolated(unsafe) var persistHoldForTesting: (() -> Void)?
    /// Test-only: runs right after a release is handed to the persist queue, before the caller returns.
    nonisolated(unsafe) var releaseScheduledForTesting: (() -> Void)?
    #endif

    init(directory: URL, lookbackSeconds: Double, videoStreamIndex: Int32?,
         timeBases: [Int32: AVRational], ceilingBytes: Int = 512 << 20,
         stagingCeilingBytes: Int = 32 << 20, chunkBytes: Int = 8 << 20, firstSeq: UInt64 = 0) throws {
        self.directory = directory
        self.nextSeq = firstSeq
        self.lookbackSeconds = lookbackSeconds
        self.videoStreamIndex = videoStreamIndex
        self.timeBases = timeBases
        self.ceilingBytes = ceilingBytes
        self.stagingCeilingBytes = stagingCeilingBytes
        self.chunkBytes = chunkBytes
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { close() }

    var clearCount: Int { lock.withLock { _clearCount } }
    /// The number the next appended packet gets.
    var nextSequence: UInt64 { lock.withLock { nextSeq } }
    var stagedBytes: Int { lock.withLock { _stagedBytes } }
    var pinnedCount: Int { lock.withLock { _pinnedCount } }

    /// Where the earliest replay could start. That is a video keyframe, or any packet without video.
    var earliestStartSourceSeconds: Double? {
        lock.withLock { entries[head...].first(where: \.isStart)?.seconds }
    }

    /// The newest packet of the stream the ring measures time by.
    var newestSourceSeconds: Double? {
        lock.withLock { entries[head...].last(where: measures)?.seconds }
    }

    // MARK: - Tap side (pump / demux thread, never blocks)

    @discardableResult
    func append(packetBytes: UnsafeRawBufferPointer, sourceStreamIndex: Int32,
                pts: Int64, dts: Int64, duration: Int64, isKeyframe: Bool) -> UInt64? {
        guard packetBytes.count > 0, let tb = timeBases[sourceStreamIndex], tb.den != 0 else { return nil }
        let ts = pts != Int64.min ? pts : dts
        guard ts != Int64.min else { return nil }
        let seconds = Double(ts) * Double(tb.num) / Double(tb.den)
        let order = dts != Int64.min ? dts : pts
        let orderSeconds = Double(order) * Double(tb.num) / Double(tb.den)
        let isVideo = sourceStreamIndex == videoStreamIndex
        let isStart = videoStreamIndex == nil || (isVideo && isKeyframe)
        let endSeconds = seconds + Double(max(0, duration)) * Double(tb.num) / Double(tb.den)
        let bytes = Data(packetBytes)

        lock.lock()
        guard !closed else { lock.unlock(); return nil }
        if videoStreamIndex == nil || isVideo {
            if let last = lastSeamSeconds[sourceStreamIndex],
               orderSeconds < last || orderSeconds - last > Self.seamSeconds {
                clearLocked(reason: String(format: "timestamp seam %.3f -> %.3f s", last, orderSeconds))
            }
            lastSeamSeconds[sourceStreamIndex] = orderSeconds
        }
        if _stagedBytes + bytes.count > stagingCeilingBytes {
            clearLocked(reason: "staging overflow, the disk is behind")
            // The refused packet still uses up a number, so a replay sees the gap it leaves.
            nextSeq += 1
            let released = takeReleasesLocked()
            lock.unlock()
            dropOffThread(released)
            return nil
        }
        let seq = nextSeq
        nextSeq += 1
        entries.append(Entry(seq: seq, streamIndex: sourceStreamIndex, pts: pts, dts: dts,
                             duration: duration, isKeyframe: isKeyframe, seconds: seconds,
                             isStart: isStart, endSeconds: endSeconds, length: bytes.count,
                             location: .staged(bytes)))
        storedBytes += bytes.count
        _stagedBytes += bytes.count
        pendingPersist.append(seq)
        evictLocked()
        let schedule = !persistScheduled
        persistScheduled = true
        let released = takeReleasesLocked()
        lock.unlock()
        dropOffThread(released)
        if schedule { persistQueue.async { [weak self] in self?.persist() } }
        return seq
    }

    // MARK: - Recording side

    /// Snapshots the packets from the start point at or before `from` up to the newest one appended.
    /// nil when the ring holds no start point at or before `from`.
    /// Every packet appended after `seq`, for a replay that catches up with the ring (review
    /// finding 1). nil when nothing newer is there.
    func pin(afterSeq seq: UInt64) -> RecordingLookbackCursor? {
        lock.lock()
        defer { lock.unlock() }
        guard let start = entries[head...].firstIndex(where: { $0.seq > seq }) else { return nil }
        _pinnedCount += 1
        return RecordingLookbackCursor(entries: Array(entries[start...]), ring: self)
    }

    func pin(fromSourceSeconds from: Double) -> RecordingLookbackCursor? {
        lock.lock()
        defer { lock.unlock() }
        // The whole window, not up to the first later pts. Packets arrive in decode order across
        // streams, and audio sent ahead of the picture would end the scan before a keyframe that
        // is still at or before `from`.
        var startIndex: Int?
        for index in head..<entries.count where entries[index].isStart && entries[index].seconds <= from + 1e-6 {
            startIndex = index
        }
        guard let startIndex else { return nil }
        _pinnedCount += 1
        return RecordingLookbackCursor(entries: Array(entries[startIndex...]), ring: self)
    }

    fileprivate func cursorReleased() {
        lock.withLock { _pinnedCount -= 1 }
    }

    /// Throws the history away, for example at a seam the caller knows about.
    func clear(reason: String) {
        let released = lock.withLock { () -> Releases? in
            clearLocked(reason: reason)
            return takeReleasesLocked()
        }
        dropOffThread(released)
    }

    /// Stops taking packets and deletes the directory. Files a cursor still reads stay until it
    /// lets go of them.
    func close() {
        lock.lock()
        let wasClosed = closed
        closed = true
        releasing.append(contentsOf: chunks)
        entries.removeAll()
        head = 0
        chunks.removeAll()
        pendingPersist.removeAll()
        pendingHead = 0
        storedBytes = 0
        _stagedBytes = 0
        let released = takeReleasesLocked()
        lock.unlock()
        dropOffThread(released)
        guard !wasClosed else { return }
        persistQueue.async { [directory] in try? FileManager.default.removeItem(at: directory) }
    }

    /// Returns once everything appended so far has been written or dropped.
    func waitPersisted() {
        persistQueue.sync {}
    }

    // MARK: - Private

    private func measures(_ entry: Entry) -> Bool {
        videoStreamIndex == nil || entry.streamIndex == videoStreamIndex
    }

    /// Chunk files on their way to the persist queue. The queue empties the box, so the last release
    /// happens there even when the caller still holds the box after the queue ran (CI, 2026-12-13: a
    /// plain array in the caller's local outlived the block, and the unlink ran on the read loop).
    private final class Releases: @unchecked Sendable {
        var files: [ChunkFile]
        init(_ files: [ChunkFile]) { self.files = files }
    }

    /// nil when nothing is released, so an append allocates no box (it runs per packet, under the lock).
    private func takeReleasesLocked() -> Releases? {
        guard !releasing.isEmpty else { return nil }
        let taken = Releases(releasing)
        releasing = []
        return taken
    }

    private func dropOffThread(_ released: Releases?) {
        guard let released else { return }
        persistQueue.async { released.files = [] }
        #if DEBUG
        releaseScheduledForTesting?()
        #endif
    }

    private func clearLocked(reason: String) {
        releasing.append(contentsOf: chunks)
        entries.removeAll()
        head = 0
        chunks.removeAll()
        pendingPersist.removeAll()
        pendingHead = 0
        storedBytes = 0
        _stagedBytes = 0
        lastSeamSeconds = [:]
        _clearCount += 1
        EngineLog.emit("[Recording] lookback cleared: \(reason)", category: .session)
    }

    /// Cuts at a start point, so the ring always opens on one.
    private func evictLocked() {
        guard let newest = entries[head...].last(where: measures)?.seconds else { return }
        let threshold = newest - lookbackSeconds
        var cut: Int?
        var index = head
        while index < entries.count, entries[index].seconds <= threshold {
            if entries[index].isStart, index > head { cut = index }
            index += 1
        }
        if storedBytes > ceilingBytes {
            let from = (cut ?? head) + 1
            if let next = entries[from...].firstIndex(where: \.isStart) { cut = next }
        }
        guard let cut else { return }
        // An evicted entry lets go of its bytes and its chunk at once, not at compaction (review
        // finding 2); the chunk itself is dropped off the read loop (finding 3).
        for index in head..<cut {
            let dropped = entries[index]
            storedBytes -= dropped.length
            switch dropped.location {
            case .staged: _stagedBytes -= dropped.length
            case .disk: break   // the chunk still sits in `chunks` and leaves through it below
            }
            entries[index].location = .staged(Data())
        }
        head = cut
        // Chunks are in sequence order, so one whose successor starts at or before the head is spent.
        let firstSeq = entries[head].seq
        while chunks.count > 1, chunks[1].firstSeq <= firstSeq { releasing.append(chunks.removeFirst()) }
        if head > 4096, head * 2 > entries.count {
            entries.removeFirst(head)
            head = 0
        }
    }

    private func entryIndex(seq: UInt64) -> Int? {
        guard head < entries.count, seq >= entries[head].seq else { return nil }
        let index = head + Int(seq - entries[head].seq)
        return index < entries.count && entries[index].seq == seq ? index : nil
    }

    private func persist() {
        #if DEBUG
        persistHoldForTesting?()
        #endif
        while true {
            lock.lock()
            guard pendingHead < pendingPersist.count else {
                pendingPersist.removeAll(keepingCapacity: true)
                pendingHead = 0
                persistScheduled = false
                lock.unlock()
                return
            }
            let seq = pendingPersist[pendingHead]
            pendingHead += 1
            guard let index = entryIndex(seq: seq), case .staged(let bytes) = entries[index].location else {
                lock.unlock()
                continue
            }
            var chunk = chunks.last
            if chunk == nil || chunk!.bytes >= chunkBytes {
                let url = directory.appendingPathComponent("chunk-\(seq).bin")
                chunk = try? ChunkFile(url: url, firstSeq: seq)
                if let chunk { chunks.append(chunk) }
            }
            lock.unlock()
            guard let chunk else {
                clear(reason: "could not create a chunk file")
                continue
            }
            let offset = chunk.bytes
            let written = bytes.withUnsafeBytes { pwrite(chunk.fd, $0.baseAddress, $0.count, off_t(offset)) }
            lock.lock()
            if written == bytes.count {
                chunk.bytes += bytes.count
                if let index = entryIndex(seq: seq), case .staged = entries[index].location {
                    entries[index].location = .disk(chunk, offset: offset, length: bytes.count)
                    _stagedBytes -= bytes.count
                }
                lock.unlock()
            } else {
                lock.unlock()
                clear(reason: "chunk write failed (errno \(errno))")
            }
        }
    }
}

/// The packets one recording replays, held independently of the ring (AE#1257).
final class RecordingLookbackCursor: @unchecked Sendable {
    private var entries: [RecordingLookbackRing.Entry]
    private var position = 0
    /// How much media the snapshot covers, from its first packet to the end of its last.
    let spanSeconds: Double

    /// The sequence number of the first packet in the snapshot.
    let firstSeq: UInt64?
    /// The sequence number of the last packet `next()` handed out.
    private(set) var lastSeq: UInt64?
    private weak var ring: RecordingLookbackRing?
    private let lock = NSLock()
    private var released = false

    fileprivate init(entries: [RecordingLookbackRing.Entry], ring: RecordingLookbackRing) {
        self.entries = entries
        self.firstSeq = entries.first?.seq
        self.spanSeconds = (entries.map(\.endSeconds).max() ?? 0) - (entries.first?.seconds ?? 0)
        self.ring = ring
    }

    deinit { release() }

    /// The next packet, read from memory or from its chunk file. Blocks its caller on a read.
    func next() -> LiveRecordingQueue.QueuedPacket? {
        lock.lock()
        defer { lock.unlock() }
        guard !released else { return nil }
        while position < entries.count {
            let entry = entries[position]
            position += 1
            lastSeq = entry.seq
            let bytes: Data
            switch entry.location {
            case .staged(let data):
                bytes = data
            case .disk(let chunk, let offset, let length):
                var data = Data(count: length)
                let read = data.withUnsafeMutableBytes { pread(chunk.fd, $0.baseAddress, length, off_t(offset)) }
                guard read == length else {
                    EngineLog.emit("[Recording] lookback packet \(entry.seq) could not be read back, skipped",
                                   category: .session)
                    continue
                }
                bytes = data
            }
            return LiveRecordingQueue.QueuedPacket(bytes: bytes, sourceStreamIndex: entry.streamIndex,
                                                   pts: entry.pts, dts: entry.dts,
                                                   duration: entry.duration, isKeyframe: entry.isKeyframe)
        }
        return nil
    }

    /// Lets go of the chunk files and staged bytes. Idempotent.
    func release() {
        lock.lock()
        guard !released else { lock.unlock(); return }
        released = true
        entries = []
        lock.unlock()
        ring?.cursorReleased()
    }
}
