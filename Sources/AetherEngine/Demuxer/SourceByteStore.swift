import Foundation

/// Shared source bytes: one store per playing source per session, shared by every reader the
/// session opens on that source (the pump, its restarts and reopens, the subtitle forward prefetcher
/// and landing reader). Every byte a reader receives from the origin is written here; a reader that
/// needs bytes reads them from here first, follows a connection that is already bringing them, and
/// only then asks the origin. See docs/notes/shared-source-bytes-spec.md.
///
/// Three parts, all under one leaf lock that is never held across the network, disk I/O, or a callback:
///
/// - **Bytes.** 4 MiB blocks aligned to byte 0 in memory, with a `ResidentRanges` of what is held, so a
///   partial block serves the bytes it has. Writes are idempotent (the first copy wins). Complete blocks
///   evicted from memory spill to the disk tier on a store-owned serial queue, and disk reads run
///   outside the store lock.
/// - **Claims.** A connection reserves the range it is about to fetch BEFORE it goes on the link
///   (`plan(...)` looks and reserves in one step), so a second reader that needs the same bytes follows
///   it instead of opening a request of its own. The playback pump outranks every side reader: it never
///   waits on one, it takes the range over (the side reader's connection is ended and follows the pump).
/// - **Feeds.** A reader that follows (or reads resident bytes) subscribes at its frontier and is handed
///   initial resident bytes synchronously on its own thread, then later bytes in order on a store-owned
///   serial feed queue so slow side readers never stall the playback writer.
///
/// Retention is a preference, the memory budget a hard limit: blocks every reader has passed go first
/// (least recently used), then the blocks furthest ahead of the nearest reader, and the head, the tail
/// and the pump's neighbourhood last. Every live backing allocation (resident memory blocks plus queued,
/// active and cancelled spills) stays accounted in `allocatedBytes` until physically freed.
///
/// Identity fails closed: the first response seeds the validators (length, strong ETag, Last-Modified)
/// and a response that disagrees atomically purges the store and disables it for the rest of the
/// session. Late writes from before a purge carry an old epoch and are dropped.
final class SourceByteStore: @unchecked Sendable {
    // MARK: - Constants

    /// The detour cache's block size, so a detour block is exactly one store block.
    static let blockSize: Int64 = 4 * 1024 * 1024
    /// Default memory budget on iOS, tvOS and visionOS (16 blocks).
    static let mobileMemoryBudgetBytes = 64 * 1024 * 1024
    /// Default memory budget on macOS.
    static let macOSMemoryBudgetBytes = 256 * 1024 * 1024
    static var platformMemoryBudgetBytes: Int {
        #if os(macOS)
        return macOSMemoryBudgetBytes
        #else
        return mobileMemoryBudgetBytes
        #endif
    }
    /// The smallest resident run a connection stops for and reconnects after. Shorter runs are read
    /// through the connection: a reconnect costs a round trip and a request slot (at 30 Mbit/s a
    /// 200 ms round trip is worth about 0.75 MB).
    static let skipRunBytes: Int64 = 8 * 1024 * 1024
    /// Kept around the pump's read position at the highest retention: a restart re-anchors at the
    /// keyframe its current segment starts at, up to one GOP back (10 s at 12 Mbit/s is 15 MB).
    static let pumpAnchorBytes: Int64 = 24 * 1024 * 1024
    /// Ahead of the pump's read position at the highest retention: its next window.
    static let pumpAheadBytes: Int64 = 32 * 1024 * 1024
    /// A side reader follows a connection that is bringing its bytes when they are expected within
    /// this many seconds at the connection's measured rate (or when the rate is not known yet).
    static let sideFollowSeconds: Double = 10
    /// The longest piece a feed copies per delivery step.
    static let feedChunkBytes = 1024 * 1024
    /// How far ahead of the playback reader a side reader still opening its demuxer waits on a
    /// one-request origin. The open seeks to trailing elements (Matroska's Tags and Cues sit near the
    /// end), and a sequential playback reader gets there only after the whole file. Such a read misses
    /// at once, as on a truncated file, which the parse tolerates.
    static let openWaitAheadBytes: Int64 = 32 * 1024 * 1024
    /// How long a side reader waiting on the playback reader keeps waiting while no playback reader
    /// is at or before its position. A restart unregisters the old pump before the new one registers,
    /// and the pump's own open reads the tail, so for a moment the playback reader looks gone or past.
    static let defaultPlaybackAbsenceGraceSeconds: Double = 2

    // MARK: - Types

    enum Priority: Int, Comparable, Sendable {
        case side = 1
        case playback = 2
        static func < (a: Priority, b: Priority) -> Bool { a.rawValue < b.rawValue }
    }

    struct Validators: Sendable, Equatable {
        var totalLength: Int64
        var etag: String?
        var lastModified: String?
    }

    /// A connection's reservation of the bytes it is about to deliver.
    final class Claim: @unchecked Sendable {
        let id: UInt64
        let label: String
        let priority: Priority
        let epoch: UInt64
        let start: Int64
        let end: Int64
        fileprivate(set) var cursor: Int64
        fileprivate(set) var bytesPerSecond: Double = 0
        fileprivate var lastWriteAt: UInt64 = 0
        fileprivate var active = true
        fileprivate let preempt: @Sendable () -> Void
        fileprivate init(id: UInt64, label: String, priority: Priority, epoch: UInt64, start: Int64, end: Int64,
                         preempt: @escaping @Sendable () -> Void) {
            self.id = id; self.label = label; self.priority = priority; self.epoch = epoch
            self.start = start; self.end = end; self.cursor = start; self.preempt = preempt
        }
    }

    enum Plan {
        /// The bytes at the offset are resident, or another connection is bringing them: read them
        /// through a feed (`subscribe`).
        case feed
        /// Fetch from the origin. The claim is registered; pass it to `write` and `release` it when the
        /// connection ends.
        case fetch(Claim)
    }

    enum WriteOutcome: Equatable {
        case proceed
        /// The bytes after this write are resident (at least `skipRunBytes`) or another connection
        /// that outranks this one is bringing them: end this connection and plan again at its frontier.
        case stop
    }

    /// A reader reading the store at a moving cursor.
    final class Feed: @unchecked Sendable {
        fileprivate let id: UInt64
        fileprivate let label: String
        fileprivate let followsClaims: Bool
        fileprivate let waitsForPlayback: Bool
        /// With `waitsForPlayback`: wait only this far ahead of the playback reader (`openWaitAheadBytes`).
        fileprivate let maxAheadOfPlayback: Int64?
        /// When the playback reader stopped coming for the cursor. Touched only by the feed's one
        /// drainer (`draining`), so it needs no lock.
        fileprivate var playbackAbsentSince: DispatchTime?
        fileprivate let deliver: @Sendable (Data, Int64) -> Bool
        fileprivate let ended: @Sendable () -> Void
        fileprivate let lock = NSLock()
        fileprivate var cursor: Int64
        fileprivate var draining: Bool
        fileprivate var scheduled = false
        fileprivate var again = false
        fileprivate var cancelled = false
        fileprivate var finished = false
        fileprivate weak var store: SourceByteStore?
        fileprivate init(id: UInt64, label: String, cursor: Int64, followsClaims: Bool, waitsForPlayback: Bool,
                         maxAheadOfPlayback: Int64?, draining: Bool,
                         deliver: @escaping @Sendable (Data, Int64) -> Bool,
                         ended: @escaping @Sendable () -> Void) {
            self.id = id; self.label = label; self.cursor = cursor; self.followsClaims = followsClaims
            self.waitsForPlayback = waitsForPlayback; self.maxAheadOfPlayback = maxAheadOfPlayback
            self.draining = draining
            self.deliver = deliver; self.ended = ended
        }

        /// Runs `ended` once, whoever gets here first.
        fileprivate func finish() {
            let first: Bool = lock.withLock {
                defer { finished = true; cancelled = true }
                return !finished
            }
            if first { ended() }
        }

        /// Stops deliveries. Idempotent; a delivery already handed out may still complete.
        func cancel() {
            lock.withLock { cancelled = true }
            store?.dropFeed(id)
        }
    }

    private struct Block {
        let start: Int64
        let length: Int
        let storage: UnsafeMutableRawPointer
        var lastUse: UInt64
    }

    /// A complete block moved out of memory into `diskFolder` (the disk tier). Its bytes stay
    /// in `resident`. `id`, `dev` and `ino` pin the committed file generation for off-lock reads.
    private struct DiskBlock {
        let id: UInt64
        let start: Int64
        let length: Int
        var lastUse: UInt64
        let url: URL
        let dev: dev_t
        let ino: ino_t
    }

    /// A block on its way to disk. It stays readable from memory until its file is written on
    /// `spillQueue`. Written to a unique temporary path (`tmpURL`) and renamed to `url` under the
    /// lock on commit, so a cancelled spill can never overwrite or delete a newer spill of the same
    /// block index. Every `Spill` stays accounted in `spillingBytes` until its single transition to
    /// `.completed` frees `block.storage`.
    private final class Spill: @unchecked Sendable {
        enum State {
            /// In `spilling` and `pendingSpills`; not yet popped by `spillQueue`.
            case queued
            /// Popped by `spillQueue`, actively writing to `tmpURL`; still in `spilling`.
            case writing
            /// Cancelled while `.writing`; removed from `spilling`/`diskBytes`/`resident`, but
            /// `block.storage` remains live and accounted until `spillQueue` finishes and frees it.
            case cancelled
            /// Finalized or freed; `block.storage` is deallocated and unaccounted.
            case completed
        }

        let id: UInt64
        let index: Int64
        let block: Block
        let tmpURL: URL
        let url: URL
        var state: State = .queued
        init(id: UInt64, index: Int64, block: Block, tmpURL: URL, url: URL) {
            self.id = id; self.index = index; self.block = block; self.tmpURL = tmpURL; self.url = url
        }
    }

    private struct ReaderPosition {
        var offset: Int64
        var priority: Priority
    }

    private struct PurgeCleanup {
        var feeds: [Feed] = []
        var files: [URL] = []
        /// Freed after the purge unlocks. Only a terminal purge (end, disable) defers frees: the
        /// store admits no write after it, so no allocation can reuse their budget meanwhile.
        var blocks: [Block] = []
    }

    private enum DiskReadResult {
        case ok
        case unreadable
    }

    // MARK: - State

    let hostDescription: String
    let memoryBudgetBytes: Int
    private let lock = NSLock()
    /// Serial worker for disk spills so playback writes never block on filesystem I/O.
    private let spillQueue = DispatchQueue(label: "com.aetherengine.source-byte-store.spill", qos: .utility)
    /// Serial worker for writer-triggered feed deliveries so slow side readers never stall playback.
    /// `defaultPlaybackAbsenceGraceSeconds`; tests shorten it before any reader uses the store.
    var playbackAbsenceGraceSeconds = SourceByteStore.defaultPlaybackAbsenceGraceSeconds
    private let feedQueue = DispatchQueue(label: "com.aetherengine.source-byte-store.feed", qos: .userInitiated)
    private var blocks: [Int64: Block] = [:]
    private var resident = ResidentRanges()
    private var claims: [UInt64: Claim] = [:]
    private var feeds: [UInt64: Feed] = [:]
    private var readers: [UInt64: ReaderPosition] = [:]
    private var nextID: UInt64 = 1
    private var useClock: UInt64 = 0
    private var epoch: UInt64 = 1
    private(set) var validators: Validators?
    private var disabledReason: String?
    private var ended = false
    private var sideFetchesForbidden = false
    private var sideFetchBanOutlivesEnd = false
    /// Exact live backing bytes in `blocks`.
    private var residentMemoryBytes = 0
    /// Exact live backing bytes across all queued, active, and cancelled-but-not-yet-freed spills.
    private var spillingBytes = 0
    /// Total live backing bytes held by this store right now. A buffer leaves this count in the
    /// same critical section that frees it, so a new block can never be allocated against the
    /// credit of a buffer that is still live. Only a terminal purge frees after unlocking.
    private var allocatedBytesLocked: Int { residentMemoryBytes + spillingBytes }
    private var peakAllocatedBytes = 0
    private var hitBytes: Int64 = 0
    private var diskHitBytes: Int64 = 0
    private var networkBytes: Int64 = 0
    private var evictedBlocks = 0
    /// The disk tier: where complete blocks go when memory evicts them, and how many bytes they may
    /// take there. No folder or an allowance under one block turns it off: an evicted block is dropped.
    /// A session attaches it with the segment cache (`attachDisk`), whose budget it shares.
    private var _diskFolder: URL?
    private var diskAllowanceBytes = 0
    private var diskBlocks: [Int64: DiskBlock] = [:]
    private var spilling: [Int64: Spill] = [:]
    private var pendingSpills: [Spill] = []
    private var spillWorkerScheduled = false
    /// Tests: runs before each spill's file write, outside the store lock.
    var spillWillWriteForTesting: (@Sendable () -> Void)?
    /// Tests: runs after each spill's commit or discard, outside the store lock.
    var spillDidFinishForTesting: (@Sendable () -> Void)?
    /// Tests: runs with `+length` right after each backing buffer is allocated and `-length` right
    /// before each is freed, at the allocation sites themselves (independent of the counters).
    var backingDidChangeForTesting: (@Sendable (Int) -> Void)?
    /// Tests: runs before each disk block read, outside the store lock.
    var diskWillReadForTesting: (@Sendable () -> Void)?
    /// Tests: whether some thread holds the store lock right now.
    var isLockedForTesting: Bool {
        if lock.try() { lock.unlock(); return false }
        return true
    }
    /// Tests: waits for all queued and in-flight disk spills to finish.
    func waitForSpillsForTesting() {
        spillQueue.sync {}
    }
    /// Tests: waits for all scheduled asynchronous feed drains to finish.
    func waitForFeedsForTesting() {
        feedQueue.sync {}
    }
    private var diskBytes = 0
    private var peakDiskBytes = 0

    init(hostDescription: String, memoryBudgetBytes: Int? = nil, diskFolder: URL? = nil, diskBudgetBytes: Int = 0) {
        self.hostDescription = hostDescription
        self.memoryBudgetBytes = max(Int(Self.blockSize), memoryBudgetBytes ?? Self.platformMemoryBudgetBytes)
        if let diskFolder { attachDisk(folder: diskFolder, allowanceBytes: diskBudgetBytes) }
    }

    deinit {
        for block in blocks.values { freeBacking(block) }
        for block in diskBlocks.values { Self.removeDiskFile(block.url) }
        for spill in pendingSpills { freeBacking(spill.block) }
    }

    // MARK: - Backing buffers

    private func allocateBacking(_ length: Int) -> UnsafeMutableRawPointer {
        let storage = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 16)
        backingDidChangeForTesting?(length)
        return storage
    }

    /// Frees a block's buffer. Callers free under the store lock, in the same critical section that
    /// takes its bytes out of `residentMemoryBytes` or `spillingBytes`: freeing a touched 4 MiB
    /// buffer took under 1 us at p50 and 3 us at worst (300 runs, Apple silicon Mac, 16 December 2026).
    private func freeBacking(_ block: Block) {
        backingDidChangeForTesting?(-block.length)
        block.storage.deallocate()
    }

    /// A store for an HTTP(S) URL, logged by host and port only (never the path or query).
    static func forSession(url: URL, memoryBudgetBytes: Int?) -> SourceByteStore {
        let host = (url.host ?? "?") + (url.port.map { ":\($0)" } ?? "")
        let store = SourceByteStore(hostDescription: host, memoryBudgetBytes: memoryBudgetBytes)
        EngineLog.emit("[SourceByteStore] created key=\(host) budget=\(store.memoryBudgetBytes / 1_048_576)MB",
                       category: .session)
        return store
    }

    // MARK: - Status

    struct Status: Sendable, Equatable {
        /// Bytes held in either tier.
        var residentBytes: Int64
        /// Total live backing bytes allocated in memory right now (resident blocks + in-flight spills).
        var allocatedBytes: Int
        /// Portion of `allocatedBytes` currently owned by queued, active, or cancelled-in-flight spills.
        var spillingBytes: Int = 0
        /// Bytes of complete blocks the disk tier holds.
        var diskBytes: Int = 0
        var peakDiskBytes: Int = 0
        var peakAllocatedBytes: Int
        var hitBytes: Int64
        /// Portion of `hitBytes` served from the disk tier rather than memory.
        var diskHitBytes: Int64 = 0
        var networkBytes: Int64
        var evictedBlocks: Int
        var claims: Int
        var feeds: Int
        var isEnabled: Bool
    }

    var status: Status {
        lock.withLock {
            Status(residentBytes: resident.byteCount, allocatedBytes: allocatedBytesLocked,
                   spillingBytes: spillingBytes, diskBytes: diskBytes, peakDiskBytes: peakDiskBytes,
                   peakAllocatedBytes: peakAllocatedBytes, hitBytes: hitBytes, diskHitBytes: diskHitBytes,
                   networkBytes: networkBytes,
                   evictedBlocks: evictedBlocks, claims: claims.values.filter(\.active).count,
                   feeds: feeds.count, isEnabled: disabledReason == nil && !ended)
        }
    }

    var isEnabled: Bool { lock.withLock { disabledReason == nil && !ended } }

    /// The source length the first response established, when the store is usable.
    var knownLength: Int64? { lock.withLock { disabledReason == nil && !ended ? validators?.totalLength : nil } }

    var currentEpoch: UInt64 { lock.withLock { epoch } }

    // MARK: - Memory tier bounds

    private var diskEnabledLocked: Bool {
        _diskFolder != nil && diskAllowanceBytes >= Int(Self.blockSize)
    }

    /// Bounded staging allowance for in-flight disk spills. For budgets of at least two blocks,
    /// staging is carved out of `memoryBudgetBytes` so total live backing memory (resident blocks +
    /// queued/active/cancelled spills) never exceeds `memoryBudgetBytes`. At the 1-block minimum
    /// floor with disk enabled, one staging block is allowed transiently so eviction can spill off-lock.
    private var spillStagingBudgetLocked: Int {
        guard diskEnabledLocked else { return 0 }
        let b = Int(Self.blockSize)
        return memoryBudgetBytes >= 16 * b ? 2 * b : b
    }

    private var memoryTierCapLocked: Int {
        let b = Int(Self.blockSize)
        let staging = spillStagingBudgetLocked
        return memoryBudgetBytes >= 2 * b ? memoryBudgetBytes - staging : memoryBudgetBytes
    }

    private var totalMemoryCapLocked: Int {
        let b = Int(Self.blockSize)
        if diskEnabledLocked && memoryBudgetBytes < 2 * b {
            return memoryBudgetBytes + spillStagingBudgetLocked
        }
        return memoryBudgetBytes
    }

    // MARK: - One request by contract

    /// Whether a side reader may ask the origin for bytes. False for a session whose origin takes one
    /// request by contract (`heldSourceConnection`, `sequentialOrigin`): there the playback reader's
    /// connection writes into the store, and a side reader reads only what the store holds or what
    /// the playback reader will bring (`playbackWillReach`), and otherwise gives up. Stays false once
    /// set while the session lives, also after validators disabled the store, so a side reader never
    /// falls back to a request beside the playback reader's. True again once the store has ended: the
    /// session's one request is gone, and a reader that outlives it (an extractor a host kept) reads the
    /// origin as it would without a store.
    /// An end after a failure (`end(keepsSideFetchBan: true)`) keeps the ban: the readers of the failed
    /// session are still mounted, and lifting it would send each of them to the origin at once.
    var sideFetchesAllowed: Bool {
        lock.withLock { !sideFetchesForbidden || (ended && !sideFetchBanOutlivesEnd) }
    }

    /// Forbids side fetches for the rest of the session (`sideFetchesAllowed`). Called at load for a
    /// declared held or sequential origin, and by the playback reader when it finds the origin
    /// sequential and switches to its one GET.
    func forbidSideFetches() {
        let first: Bool = lock.withLock {
            defer { sideFetchesForbidden = true }
            return !sideFetchesForbidden
        }
        if first {
            EngineLog.emit("[SourceByteStore] one request by contract: side readers read the store only",
                           category: .session)
        }
    }

    /// Whether the playback reader is still on its way to `offset`: a playback reader is registered,
    /// reads at or before it, and the offset is inside the source. A side reader that may not fetch
    /// waits for such an offset (the playback reader's writes wake its feed) and gives up on any other.
    func playbackWillReach(_ offset: Int64) -> Bool {
        lock.withLock { playbackWillReachLocked(offset) }
    }

    private func playbackWillReachLocked(_ offset: Int64) -> Bool {
        playbackReachLocked(offset, maxAhead: nil) == .coming
    }

    /// Whether a side reader that may not fetch should wait for the playback reader at `offset`.
    enum PlaybackReach: Equatable {
        /// A playback reader is at or before it (and within `maxAhead` of it).
        case coming
        /// No playback reader is at or before it right now: gone between restarts, or past it.
        /// Worth a short wait (`playbackAbsenceGraceSeconds`) before giving up.
        case absent
        /// Past the source's end, or further ahead than `maxAhead`: give up now.
        case never
    }

    /// A claim reaches ahead by its measured rate (`reachLocked`); a fast pump on a LAN covers hundreds
    /// of MB. The open bound counts from the claim's cursor as well, or the bound would not hold there.
    private static func within(_ maxAhead: Int64?, _ offset: Int64, of claim: Claim) -> Bool {
        guard let maxAhead else { return true }
        return offset - claim.cursor <= maxAhead
    }

    func playbackReach(_ offset: Int64, maxAhead: Int64?) -> PlaybackReach {
        lock.withLock { playbackReachLocked(offset, maxAhead: maxAhead) }
    }

    private func playbackReachLocked(_ offset: Int64, maxAhead: Int64?) -> PlaybackReach {
        guard usableLocked else { return .never }
        if let length = validators?.totalLength, offset >= length { return .never }
        var nearest: Int64?
        for reader in readers.values where reader.priority == .playback && reader.offset <= offset {
            nearest = max(nearest ?? reader.offset, reader.offset)
        }
        guard let nearest else { return .absent }
        if let maxAhead, offset - nearest > maxAhead { return .never }
        return .coming
    }

    func residentRun(from offset: Int64, limit: Int64 = .max) -> Int64 {
        lock.withLock { usableLocked ? resident.run(from: offset, limit: limit) : 0 }
    }

    func firstHole(from offset: Int64, limit: Int64) -> Int64? {
        lock.withLock { usableLocked ? resident.firstHole(from: offset, limit: limit) : offset }
    }

    /// The first resident byte after `offset`, nil when nothing past it is held. A ranged fetch
    /// starting in a hole ends there instead of downloading bytes the store has.
    func nextResidentStart(after offset: Int64) -> Int64? {
        lock.withLock { usableLocked ? resident.nextStart(after: offset) : nil }
    }

    private var usableLocked: Bool { disabledReason == nil && !ended }

    // MARK: - Identity

    /// Checks a response's validators against the session's. The first response seeds them. A
    /// mismatch atomically purges the store, bumps the epoch, and disables it for the rest of the
    /// session (fail closed) in the same critical section; the reader that saw it keeps its own
    /// network bytes. Returns whether this response's bytes may be written.
    @discardableResult
    func admitResponse(totalLength: Int64, etag: String?, lastModified: String?) -> Bool {
        let strongETag = etag.map { $0.trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.isEmpty || $0.hasPrefix("W/") ? nil : $0 }
        let cleanLastModified = lastModified.map { $0.trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.isEmpty ? nil : $0 }
        var mismatchReason: String?
        var cleanup = PurgeCleanup()
        let admitted: Bool = lock.withLock {
            guard usableLocked else { return false }
            guard totalLength > 0 else { return false }
            guard let known = validators else {
                validators = Validators(totalLength: totalLength, etag: strongETag, lastModified: cleanLastModified)
                return true
            }
            let mismatch: String?
            if known.totalLength != totalLength {
                mismatch = "length"
            } else if let a = known.etag, let b = strongETag, a != b {
                mismatch = "etag"
            } else if let a = known.lastModified, let b = cleanLastModified, a != b {
                mismatch = "last-modified"
            } else {
                // A strong ETag or Last-Modified that only a later response carried joins the set.
                if validators?.etag == nil { validators?.etag = strongETag }
                if validators?.lastModified == nil { validators?.lastModified = cleanLastModified }
                return true
            }
            if let mismatch {
                let reason = "validators changed (\(mismatch))"
                mismatchReason = reason
                cleanup = disableLocked(reason: reason)
            }
            return false
        }
        runPurgeCleanup(cleanup)
        if let mismatchReason {
            EngineLog.emit("[SourceByteStore] \(mismatchReason); store disabled for this session", category: .session)
            for feed in cleanup.feeds { feed.finish() }
        }
        return admitted
    }

    /// Purges every byte and turns the store off for the rest of the session. Waiting feeds end.
    func disable(reason: String) {
        disableDeferringCallbacks(reason: reason)()
    }

    /// `disable`, with file cleanup, logging and feed end callbacks deferred to the returned
    /// closure so a caller holding its own lock can publish the disabled state before unlocking.
    func disableDeferringCallbacks(reason: String) -> () -> Void {
        var didDisable = false
        let cleanup: PurgeCleanup = lock.withLock {
            guard disabledReason == nil, !ended else { return PurgeCleanup() }
            didDisable = true
            return disableLocked(reason: reason)
        }
        return {
            self.runPurgeCleanup(cleanup)
            guard didDisable else { return }
            if !cleanup.feeds.isEmpty || reason.hasPrefix("validators") {
                EngineLog.emit("[SourceByteStore] \(reason); store disabled for this session", category: .session)
            }
            for feed in cleanup.feeds { feed.finish() }
        }
    }

    private func disableLocked(reason: String) -> PurgeCleanup {
        disabledReason = reason
        return purgeLocked()
    }

    /// The session ended: frees every byte, drops claims and ends every feed.
    /// Lifts a ban an `end(keepsSideFetchBan: true)` kept, once the failed session's readers are gone.
    func liftSideFetchBan() {
        lock.withLock { sideFetchBanOutlivesEnd = false }
    }

    func end(keepsSideFetchBan: Bool = false) {
        let (cleanup, summary): (PurgeCleanup, String) = lock.withLock {
            guard !ended else { return (PurgeCleanup(), "") }
            ended = true
            sideFetchBanOutlivesEnd = keepsSideFetchBan
            let diskNote = peakDiskBytes > 0
                ? ", diskHit \(diskHitBytes / 1_048_576)MB, peakDisk \(peakDiskBytes / 1_048_576)MB"
                : ""
            let line = "served \(hitBytes / 1_048_576)MB from store, fetched \(networkBytes / 1_048_576)MB, "
                + "peak \(peakAllocatedBytes / 1_048_576)MB, evicted \(evictedBlocks) blocks\(diskNote)"
            return (purgeLocked(), line)
        }
        runPurgeCleanup(cleanup)
        if !summary.isEmpty { EngineLog.emit("[SourceByteStore] ended: \(summary)", category: .session) }
        for feed in cleanup.feeds { feed.finish() }
    }

    private func purgeLocked() -> PurgeCleanup {
        epoch &+= 1
        var cleanup = PurgeCleanup()
        for block in blocks.values { cleanup.blocks.append(block) }
        blocks.removeAll()
        residentMemoryBytes = 0
        for block in diskBlocks.values { cleanup.files.append(block.url) }
        diskBlocks.removeAll()
        // Queued spills that have not started writing are freed immediately; active spills stay
        // accounted in `spillingBytes` until `spillQueue` finishes and frees them.
        for spill in pendingSpills {
            if spill.state == .queued {
                spill.state = .completed
                spillingBytes -= spill.block.length
                cleanup.blocks.append(spill.block)
            }
        }
        pendingSpills.removeAll()
        for spill in spilling.values where spill.state == .writing {
            spill.state = .cancelled
        }
        spilling.removeAll()
        diskBytes = 0
        resident = ResidentRanges()
        for claim in claims.values { claim.active = false }
        claims.removeAll()
        cleanup.feeds = Array(feeds.values)
        feeds.removeAll()
        return cleanup
    }

    private func runPurgeCleanup(_ cleanup: PurgeCleanup) {
        for block in cleanup.blocks { freeBacking(block) }
        for url in cleanup.files { Self.removeDiskFile(url) }
    }

    // MARK: - Readers

    /// A reader's id for its position and claims.
    func registerReader(priority: Priority) -> UInt64 {
        lock.withLock {
            let id = nextID; nextID &+= 1
            readers[id] = ReaderPosition(offset: 0, priority: priority)
            return id
        }
    }

    func unregisterReader(_ id: UInt64) {
        // A feed waiting for the playback reader (`waitsForPlayback`) checks again when it leaves.
        let wake: [Feed] = lock.withLock {
            guard let gone = readers.removeValue(forKey: id), gone.priority == .playback else { return [] }
            return feeds.values.filter(\.waitsForPlayback)
        }
        for feed in wake { scheduleDrain(feed) }
    }

    /// Where a reader is reading now. Retention keeps what readers are about to read.
    /// On a one-request origin, a playback jump forward or reaching EOF wakes `waitsForPlayback`
    /// feeds asynchronously so a waiting side reader does not stall when the pump reads resident
    /// bytes without issuing new writes, while never blocking the playback demux thread.
    func noteReadPosition(_ id: UInt64, offset: Int64) {
        let wake: [Feed] = lock.withLock {
            guard let previous = readers[id] else { return [] }
            readers[id]?.offset = offset
            guard sideFetchesForbidden, !feeds.isEmpty, previous.priority == .playback else { return [] }
            // Even one byte can cross a hole. A store-only feed has no stall timer.
            guard offset > previous.offset else { return [] }
            return feeds.values.filter(\.waitsForPlayback)
        }
        for feed in wake { scheduleDrain(feed) }
    }

    // MARK: - Reads

    /// Copies up to `maxLength` resident bytes at `offset` into `buffer`; 0 when `offset` is not
    /// resident. Never waits on the network and never holds the store lock across disk reads.
    func read(at offset: Int64, into buffer: UnsafeMutableRawPointer, maxLength: Int, label: String) -> Int {
        guard maxLength > 0, offset >= 0 else { return 0 }
        let copied = copyRange(from: offset, maxCount: maxLength, into: buffer, expectedEpoch: nil)
        if copied > 0 { SourceReaderByteLedger.shared.addStore(copied, label: label) }
        return copied
    }

    /// Copies up to `maxCount` contiguous resident bytes starting at `offset` into `buffer`. Memory
    /// and in-flight spill hits copy under the store lock; disk hits snapshot their pinned file
    /// identity, read via `pread` outside the store lock, and validate the store epoch before
    /// committing. Returns 0 if the store was invalidated mid-read.
    private func copyRange(from offset: Int64, maxCount: Int, into buffer: UnsafeMutableRawPointer,
                           expectedEpoch: UInt64?) -> Int {
        guard maxCount > 0, offset >= 0 else { return 0 }
        var done = 0
        var diskDone = 0
        var pinnedEpoch = expectedEpoch

        struct DiskReadPlan {
            let index: Int64
            let id: UInt64
            let url: URL
            let dev: dev_t
            let ino: ino_t
            let inBlock: Int
            let count: Int
        }

        outer: while done < maxCount {
            enum Step {
                case done
                case invalidated
                case readDisk(DiskReadPlan)
            }
            let step: Step = lock.withLock {
                guard usableLocked else { return .invalidated }
                if let expected = pinnedEpoch {
                    guard epoch == expected else { return .invalidated }
                } else {
                    pinnedEpoch = epoch
                }
                while done < maxCount {
                    let at = offset + Int64(done)
                    let avail = Int(min(Int64(maxCount - done), resident.run(from: at)))
                    guard avail > 0 else { return .done }
                    let index = at / Self.blockSize
                    useClock &+= 1
                    if var block = blocks[index] {
                        let inBlock = Int(at - block.start)
                        let n = min(avail, block.length - inBlock)
                        buffer.advanced(by: done).copyMemory(from: block.storage.advanced(by: inBlock), byteCount: n)
                        block.lastUse = useClock
                        blocks[index] = block
                        done += n
                    } else if let spill = spilling[index] {
                        let block = spill.block
                        let inBlock = Int(at - block.start)
                        let n = min(avail, block.length - inBlock)
                        buffer.advanced(by: done).copyMemory(from: block.storage.advanced(by: inBlock), byteCount: n)
                        done += n
                    } else if let disk = diskBlocks[index] {
                        let inBlock = Int(at - disk.start)
                        let n = min(avail, disk.length - inBlock)
                        return .readDisk(DiskReadPlan(
                            index: index, id: disk.id, url: disk.url, dev: disk.dev, ino: disk.ino,
                            inBlock: inBlock, count: n))
                    } else {
                        return .done
                    }
                }
                return .done
            }

            switch step {
            case .invalidated:
                return 0
            case .done:
                break outer
            case .readDisk(let plan):
                diskWillReadForTesting?()
                let result = Self.readDiskFile(
                    url: plan.url, dev: plan.dev, ino: plan.ino,
                    at: plan.inBlock, count: plan.count, into: buffer.advanced(by: done))
                let outcome: Int = lock.withLock {
                    guard usableLocked, epoch == pinnedEpoch else { return -1 }
                    if result == .ok {
                        useClock &+= 1
                        if var db = diskBlocks[plan.index], db.id == plan.id {
                            db.lastUse = useClock
                            diskBlocks[plan.index] = db
                        }
                        return plan.count
                    }
                    if diskBlocks[plan.index]?.id == plan.id {
                        dropDiskBlockLocked(plan.index)
                    }
                    return 0
                }
                if outcome < 0 {
                    return 0
                }
                if outcome == 0 {
                    break outer
                }
                done += outcome
                diskDone += outcome
            }
        }

        guard done > 0 else { return 0 }
        let committed: Int = lock.withLock {
            guard usableLocked, epoch == pinnedEpoch else { return 0 }
            hitBytes += Int64(done)
            diskHitBytes += Int64(diskDone)
            return done
        }
        return committed
    }

    // MARK: - Disk tier

    /// The folder disk blocks go to, nil while the tier is off.
    var diskFolder: URL? { lock.withLock { diskAllowanceBytes >= Int(Self.blockSize) ? _diskFolder : nil } }

    /// Bytes the disk tier holds now.
    var diskBytesNow: Int { lock.withLock { diskBytes } }

    /// Turns the disk tier on in `folder` with `allowanceBytes`. A different folder than before drops
    /// the blocks the old one held (their bytes are no longer held).
    func attachDisk(folder: URL, allowanceBytes: Int) {
        let normalized = folder.standardizedFileURL
        guard lock.withLock({ !ended }) else { return }
        try? FileManager.default.createDirectory(at: normalized, withIntermediateDirectories: true)
        lock.withLock {
            guard !ended else { return }
            if let old = _diskFolder, old != normalized {
                for index in Array(diskBlocks.keys) { dropDiskBlockLocked(index) }
                for spill in Array(spilling.values) { cancelSpillLocked(spill) }
            }
            _diskFolder = normalized
            setDiskAllowanceLocked(allowanceBytes)
        }
    }

    /// Detaches the disk tier when `folder` is still the active folder: drops its disk blocks and
    /// cancels in-flight spills before the owning segment cache deletes its session directory.
    /// A no-op if a newer session has already attached a different folder.
    func detachDisk(folder: URL) {
        let normalized = folder.standardizedFileURL
        lock.withLock {
            guard let current = _diskFolder, current == normalized else { return }
            for index in Array(diskBlocks.keys) { dropDiskBlockLocked(index) }
            for spill in Array(spilling.values) { cancelSpillLocked(spill) }
            _diskFolder = nil
            diskAllowanceBytes = 0
        }
    }

    /// What the disk tier may hold now. The session gives it what the segment cache leaves of their
    /// shared budget, so segments win: a smaller allowance drops the least recently used disk blocks.
    func setDiskAllowance(_ bytes: Int, for folder: URL? = nil) {
        let normalized = folder?.standardizedFileURL
        lock.withLock {
            // A resident-set callback can cross a detach and a new session's attach.
            if let normalized, normalized != _diskFolder { return }
            setDiskAllowanceLocked(bytes)
        }
    }

    private func setDiskAllowanceLocked(_ bytes: Int) {
        diskAllowanceBytes = max(0, bytes)
        while diskBytes > diskAllowanceBytes {
            if let oldest = oldestDiskBlockLocked() {
                dropDiskBlockLocked(oldest)
            } else if let spill = spilling.values.first {
                cancelSpillLocked(spill)
            } else {
                break
            }
        }
    }

    private func oldestDiskBlockLocked() -> Int64? {
        diskBlocks.min(by: { $0.value.lastUse < $1.value.lastUse })?.key
    }

    private func diskFileURL(_ index: Int64) -> URL {
        (_diskFolder ?? URL(fileURLWithPath: NSTemporaryDirectory())).appendingPathComponent("block-\(index).bin")
    }

    private static func removeDiskFile(_ url: URL) {
        _ = Darwin.unlink(url.path)
    }

    private static func readDiskFile(url: URL, dev: dev_t, ino: ino_t, at inBlock: Int, count: Int,
                                     into buffer: UnsafeMutableRawPointer) -> DiskReadResult {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return .unreadable }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_dev == dev, st.st_ino == ino else { return .unreadable }
        var done = 0
        while done < count {
            let n = pread(fd, buffer.advanced(by: done), count - done, off_t(inBlock + done))
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return .unreadable }
            done += n
        }
        return .ok
    }

    private func dropDiskBlockLocked(_ index: Int64) {
        guard let block = diskBlocks.removeValue(forKey: index) else { return }
        // Unlink under the lock so a concurrent re-spill of the same block index cannot race
        // its atomic rename against a deferred unlink of the old path. Cheap enough to keep here:
        // unlinking a 4 MiB block file took 60 to 85 us at p50 and under 150 us at worst (300 runs,
        // Apple silicon Mac, 16 December 2026), once per 4 MiB of disk-tier churn.
        Self.removeDiskFile(block.url)
        resident.remove(block.start..<(block.start + Int64(block.length)))
        diskBytes -= block.length
    }

    /// Starts moving a complete block leaving memory to disk: reserves its room and queues the file
    /// write for `spillQueue`, which takes over the block's memory. False when the disk tier is off,
    /// the spill staging budget is full, or the block is not complete: the caller drops it then.
    private func reserveSpillLocked(_ index: Int64, _ block: Block) -> Bool {
        guard diskEnabledLocked, diskAllowanceBytes >= block.length,
              spillingBytes + block.length <= spillStagingBudgetLocked,
              resident.run(from: block.start, limit: block.start + Int64(block.length)) == Int64(block.length)
        else { return false }
        while diskBytes + block.length > diskAllowanceBytes {
            guard let oldest = oldestDiskBlockLocked() else { return false }
            dropDiskBlockLocked(oldest)
        }
        let spillID = nextID
        nextID &+= 1
        let url = diskFileURL(index)
        let tmpURL = url.deletingLastPathComponent().appendingPathComponent("block-\(index).\(spillID).tmp")
        let spill = Spill(id: spillID, index: index, block: block, tmpURL: tmpURL, url: url)
        spilling[index] = spill
        pendingSpills.append(spill)
        spillingBytes += block.length
        diskBytes += block.length
        return true
    }

    /// A spill will not land: its disk room and resident bytes go immediately. If it has not started
    /// writing yet, its buffer is freed at once; if `spillQueue` is already writing it, its buffer
    /// stays accounted in `spillingBytes` until `spillQueue` finishes and frees it.
    private func cancelSpillLocked(_ spill: Spill) {
        switch spill.state {
        case .queued:
            spill.state = .completed
            spilling.removeValue(forKey: spill.index)
            pendingSpills.removeAll { $0 === spill }
            diskBytes -= spill.block.length
            resident.remove(spill.block.start..<(spill.block.start + Int64(spill.block.length)))
            freeBacking(spill.block)
            spillingBytes -= spill.block.length
        case .writing:
            spill.state = .cancelled
            spilling.removeValue(forKey: spill.index)
            diskBytes -= spill.block.length
            resident.remove(spill.block.start..<(spill.block.start + Int64(spill.block.length)))
        case .cancelled, .completed:
            break
        }
    }

    /// Runs on `spillQueue`: writes queued spills one at a time outside the store lock, commits each
    /// via atomic rename under the lock if still active, or discards its temp file if cancelled, and
    /// frees each spill's backing storage exactly once.
    private func runSpillWorker() {
        while true {
            let nextSpill: Spill? = lock.withLock {
                guard !pendingSpills.isEmpty else {
                    spillWorkerScheduled = false
                    return nil
                }
                let spill = pendingSpills.removeFirst()
                spill.state = .writing
                return spill
            }
            guard let spill = nextSpill else { return }
            spillWillWriteForTesting?()
            var written = false
            var fileDev: dev_t = 0
            var fileIno: ino_t = 0
            if lock.withLock({ spill.state == .writing }) {
                let data = Data(bytesNoCopy: spill.block.storage, count: spill.block.length, deallocator: .none)
                if (try? data.write(to: spill.tmpURL)) != nil {
                    var st = stat()
                    if stat(spill.tmpURL.path, &st) == 0 {
                        written = true
                        fileDev = st.st_dev
                        fileIno = st.st_ino
                    }
                }
            }
            let removeTmp: URL? = lock.withLock {
                let wasWriting = (spill.state == .writing)
                spill.state = .completed
                // Free before releasing the credit, in one critical section: a writer that takes
                // the lock next may allocate against it.
                freeBacking(spill.block)
                spillingBytes -= spill.block.length
                guard wasWriting else {
                    return spill.tmpURL
                }
                spilling.removeValue(forKey: spill.index)
                guard written, Darwin.rename(spill.tmpURL.path, spill.url.path) == 0 else {
                    diskBytes -= spill.block.length
                    resident.remove(spill.block.start..<(spill.block.start + Int64(spill.block.length)))
                    return spill.tmpURL
                }
                diskBlocks[spill.index] = DiskBlock(
                    id: spill.id, start: spill.block.start, length: spill.block.length,
                    lastUse: spill.block.lastUse, url: spill.url, dev: fileDev, ino: fileIno)
                peakDiskBytes = max(peakDiskBytes, diskBytes)
                return nil
            }
            if let removeTmp { Self.removeDiskFile(removeTmp) }
            spillDidFinishForTesting?()
        }
    }

    // MARK: - Planning and claims

    /// Decides, in one step, how a connection at `offset` gets its bytes: through a feed (resident,
    /// or another connection is bringing them) or from the origin (a claim on `[offset, end)` is
    /// registered before the request exists). A playback reader takes a range a side reader claimed:
    /// the side connection is ended (its `preempt` runs on the caller's thread after this returns)
    /// and follows. Never waits.
    func plan(at offset: Int64, end: Int64?, label: String, priority: Priority,
              preempt: @escaping @Sendable () -> Void) -> Plan? {
        let (plan, takeOver) = planDeferringTakeOver(at: offset, end: end, label: label, priority: priority,
                                                     preempt: preempt)
        takeOver()
        return plan
    }

    /// `plan`, with the side connections it took over ended by the returned closure instead of before
    /// returning, so a caller holding its own lock can let go of it first.
    func planDeferringTakeOver(at offset: Int64, end: Int64?, label: String, priority: Priority,
                               preempt: @escaping @Sendable () -> Void) -> (Plan?, () -> Void) {
        var victims: [Claim] = []
        let plan: Plan? = lock.withLock {
            guard usableLocked else { return nil }
            if resident.run(from: offset) > 0 { return .feed }
            while let other = claimCoveringLocked(offset, excluding: nil, for: priority) {
                if priority > other.priority {
                    other.active = false
                    claims.removeValue(forKey: other.id)
                    victims.append(other)
                } else {
                    return .feed
                }
            }
            let claim = Claim(id: nextID, label: label, priority: priority, epoch: epoch, start: offset,
                              end: end ?? .max, preempt: preempt)
            nextID &+= 1
            claims[claim.id] = claim
            return .fetch(claim)
        }
        let takeOver: () -> Void = {
            for victim in victims {
                EngineLog.emit("[SourceByteStore] \(label) took over \(victim.label)'s range at \(offset)",
                               category: .session)
                victim.preempt()
            }
        }
        return (plan, takeOver)
    }

    /// Whether a connection at `offset` would get its bytes without the origin: they are resident, or
    /// another connection is bringing them soon. `plan` without registering anything, for a side
    /// reader deciding whether its next read takes the link (spec, Link sharing rule 1).
    /// `excluding` leaves out the asking reader's own claim, whose connection a new one replaces.
    func wouldFeed(at offset: Int64, excluding: Claim? = nil) -> Bool {
        lock.withLock {
            guard usableLocked else { return false }
            return resident.run(from: offset) > 0 || claimCoveringLocked(offset, excluding: excluding?.id) != nil
        }
    }

    /// The claim that will deliver `offset` soon: its cursor is at or before it and it gets there
    /// within its reach. A claim's range runs to its request's end, tens of megabytes, but a
    /// connection far behind an offset is not bringing it: it stops where another reader's bytes
    /// begin. Counting the whole range made the pump take over a side reader 30 MB behind it on
    /// every write, and the side reader reconnect at once (measured, 3 Mbit/s bench).
    ///
    /// A recovery open can overlap the stalled pump it will replace. Playback feeds consume
    /// resident bytes only, so following that pump's claim would keep replanning the same hole.
    private func claimCoveringLocked(_ offset: Int64, excluding: UInt64?, for reader: Priority = .side) -> Claim? {
        claims.values.filter {
            $0.active && $0.id != excluding && !(reader == .playback && $0.priority == .playback)
                && $0.cursor <= offset && offset < $0.end
                && offset - $0.cursor <= reachLocked($0)
        }
        .min { $0.cursor > $1.cursor }   // the one closest to delivering it
    }

    /// Whether a side reader that may not fetch (one-request origin) can read or wait at `offset`
    /// without registering a claim: the byte is resident, another connection is bringing it, or the
    /// playback reader is still on its way to it.
    /// `.coming` when the byte is resident or another connection is bringing it. `maxAhead` bounds
    /// the wait for a reader still opening (`openWaitAheadBytes`). Registers no claim.
    func storeOnlyReach(at offset: Int64, maxAhead: Int64? = nil) -> PlaybackReach {
        lock.withLock {
            guard usableLocked else { return .never }
            if resident.run(from: offset) > 0 { return .coming }
            if let claim = claimCoveringLocked(offset, excluding: nil), Self.within(maxAhead, offset, of: claim) {
                return .coming
            }
            return playbackReachLocked(offset, maxAhead: maxAhead)
        }
    }

    /// How far past its cursor a claim delivers within `sideFollowSeconds` at its measured rate, or
    /// one skip run while it has no rate yet.
    private func reachLocked(_ claim: Claim) -> Int64 {
        guard claim.bytesPerSecond > 0 else { return Self.skipRunBytes }
        let bytes = claim.bytesPerSecond * Self.sideFollowSeconds
        return Int64(min(bytes, Double(Int64.max / 2)))
    }

    /// Registers a claim without looking at what is held: for a connection that has to go to the
    /// origin anyway (the open's first request, before the length is known).
    func claimForFetch(at offset: Int64, end: Int64?, label: String, priority: Priority,
                       preempt: @escaping @Sendable () -> Void) -> Claim? {
        lock.withLock {
            guard usableLocked else { return nil }
            let claim = Claim(id: nextID, label: label, priority: priority, epoch: epoch, start: offset,
                              end: end ?? .max, preempt: preempt)
            nextID &+= 1
            claims[claim.id] = claim
            return claim
        }
    }

    /// Ends a claim: its connection completed, failed, was cancelled or the reader closed. Feeds
    /// waiting on it re-check asynchronously, and end when nothing else brings their bytes.
    func release(_ claim: Claim) {
        let wake: [Feed] = lock.withLock {
            guard claim.active else { return [] }
            claim.active = false
            claims.removeValue(forKey: claim.id)
            return Array(feeds.values)
        }
        for feed in wake { scheduleDrain(feed) }
    }

    // MARK: - Writes

    /// Adds bytes a reader received from the origin at `offset`, under its claim (nil for a one-off
    /// ranged fetch such as a detour block, which reserves nothing). Bytes already held are kept (the
    /// first copy wins). Returns whether the writer's connection should go on. Never blocks on disk
    /// spills or side-reader feed callbacks.
    @discardableResult
    func write(_ bytes: UnsafeRawBufferPointer, at offset: Int64, claim: Claim?) -> WriteOutcome {
        guard bytes.count > 0, offset >= 0, let base = bytes.baseAddress else { return .proceed }
        var victims: [Claim] = []
        var wake: [Feed] = []
        var startSpillWorker = false
        let outcome: WriteOutcome = lock.withLock {
            guard usableLocked, claim.map({ $0.epoch == epoch }) ?? true else { return .proceed }
            if let length = validators?.totalLength, offset >= length { return .proceed }
            let limit = validators.map { min(offset + Int64(bytes.count), $0.totalLength) }
                ?? (offset + Int64(bytes.count))
            var at = offset
            while at < limit {
                let index = at / Self.blockSize
                if diskBlocks[index] != nil || spilling[index] != nil {
                    // Complete on disk or on its way there: every byte of it is held already.
                    at = min(limit, (index + 1) * Self.blockSize)
                    continue
                }
                guard let block = blockLocked(index) else {
                    // Not kept: everything in memory is worth more than this block. Skip to the next.
                    at = min(limit, (index + 1) * Self.blockSize)
                    continue
                }
                let inBlock = Int(at - block.start)
                let n = Int(min(limit - at, Int64(block.length - inBlock)))
                // Only the bytes not held yet: a held byte is never overwritten.
                var cursor = at
                let end = at + Int64(n)
                while cursor < end {
                    let held = resident.run(from: cursor, limit: end)
                    if held > 0 { cursor += held; continue }
                    let holeEnd = min(end, nextResidentStartLocked(after: cursor, limit: end))
                    let count = Int(holeEnd - cursor)
                    block.storage.advanced(by: Int(cursor - block.start))
                        .copyMemory(from: base.advanced(by: Int(cursor - offset)), byteCount: count)
                    resident.insert(cursor..<holeEnd)
                    cursor = holeEnd
                }
                at = end
            }
            if !pendingSpills.isEmpty && !spillWorkerScheduled {
                spillWorkerScheduled = true
                startSpillWorker = true
            }
            networkBytes += Int64(bytes.count)
            let delivered = offset + Int64(bytes.count)
            wake = Array(feeds.values)
            guard let claim else { return .proceed }
            let now = DispatchTime.now().uptimeNanoseconds
            if claim.active {
                if claim.lastWriteAt > 0, now > claim.lastWriteAt, delivered > claim.cursor {
                    let instant = Double(delivered - claim.cursor) / (Double(now - claim.lastWriteAt) / 1e9)
                    claim.bytesPerSecond = claim.bytesPerSecond == 0 ? instant : claim.bytesPerSecond * 0.8 + instant * 0.2
                }
                claim.lastWriteAt = now
                claim.cursor = max(claim.cursor, delivered)
            }
            // What comes after this write: someone else's bytes, or someone else's connection.
            let next = offset + Int64(bytes.count)
            let run = resident.run(from: next)
            if run >= Self.skipRunBytes || (validators.map { next + run >= $0.totalLength } ?? false) && run > 0 {
                return .stop
            }
            if claim.active, next + run < claim.end {
                while let other = claimCoveringLocked(next + run, excluding: claim.id, for: claim.priority) {
                    if claim.priority > other.priority {
                        other.active = false
                        claims.removeValue(forKey: other.id)
                        victims.append(other)
                    } else {
                        return .stop
                    }
                }
            }
            return .proceed
        }
        if startSpillWorker {
            spillQueue.async { self.runSpillWorker() }
        }
        for victim in victims {
            EngineLog.emit("[SourceByteStore] \(claim?.label ?? "?") took over \(victim.label)'s range at \(victim.cursor)",
                           category: .session)
            victim.preempt()
        }
        for feed in wake { scheduleDrain(feed) }
        return outcome
    }

    private func nextResidentStartLocked(after offset: Int64, limit: Int64) -> Int64 {
        min(resident.nextStart(after: offset) ?? limit, limit)
    }

    private func blockLocked(_ index: Int64) -> Block? {
        if var block = blocks[index] {
            useClock &+= 1
            block.lastUse = useClock
            blocks[index] = block
            return block
        }
        let start = index * Self.blockSize
        var length = Int(Self.blockSize)
        if let total = validators?.totalLength {
            guard start < total else { return nil }
            length = Int(min(Self.blockSize, total - start))
        }
        useClock &+= 1
        let candidate = retentionLocked(start: start, length: length, lastUse: useClock)
        let memCap = memoryTierCapLocked
        let totalCap = totalMemoryCapLocked
        while residentMemoryBytes + length > memCap || allocatedBytesLocked + length > totalCap {
            let allowSpill = allocatedBytesLocked + length <= totalCap
            guard evictOneLocked(above: candidate, allowSpill: allowSpill) else { break }
        }
        guard allocatedBytesLocked + length <= totalCap else { return nil }
        let block = Block(start: start, length: length,
                          storage: allocateBacking(length),
                          lastUse: useClock)
        blocks[index] = block
        residentMemoryBytes += length
        peakAllocatedBytes = max(peakAllocatedBytes, allocatedBytesLocked)
        return block
    }

    // MARK: - Retention

    /// Lower evicts first. Tier 0: behind every reader (LRU). Tier 1: ahead of some reader, the
    /// furthest ahead first. Tier 2: the head, the tail and the pump's neighbourhood.
    private func retentionLocked(start: Int64, length: Int, lastUse: UInt64) -> (tier: Int, order: Int64) {
        let range = start..<(start + Int64(length))
        if start == 0 { return (2, Int64(lastUse)) }
        if let total = validators?.totalLength, range.upperBound >= total { return (2, Int64(lastUse)) }
        var nearestAhead: Int64?
        for reader in readers.values {
            if reader.priority == .playback,
               range.overlaps((reader.offset - Self.pumpAnchorBytes)..<(reader.offset + Self.pumpAheadBytes)) {
                return (2, Int64(lastUse))
            }
            if range.upperBound > reader.offset {
                let distance = max(0, range.lowerBound - reader.offset)
                nearestAhead = min(nearestAhead ?? .max, distance)
            }
        }
        if let nearestAhead { return (1, -nearestAhead) }
        return (0, Int64(lastUse))
    }

    /// Evicts the block worth least, if it is worth less than `incoming` (the block a write wants room
    /// for). Returns false when nothing is, so the incoming block is the one not kept.
    private func evictOneLocked(above incoming: (tier: Int, order: Int64), allowSpill: Bool) -> Bool {
        var victim: (index: Int64, tier: Int, order: Int64)?
        for (index, block) in blocks {
            let r = retentionLocked(start: block.start, length: block.length, lastUse: block.lastUse)
            if victim == nil || r.tier < victim!.tier || (r.tier == victim!.tier && r.order < victim!.order) {
                victim = (index, r.tier, r.order)
            }
        }
        guard let found = victim,
              found.tier < incoming.tier || (found.tier == incoming.tier && found.order < incoming.order)
        else { return false }
        guard let block = blocks.removeValue(forKey: found.index) else { return false }
        if !allowSpill || !reserveSpillLocked(found.index, block) {
            // Freed now, not after the write unlocks: the caller allocates the incoming block
            // against this credit in the same critical section.
            resident.remove(block.start..<(block.start + Int64(block.length)))
            freeBacking(block)
        }
        residentMemoryBytes -= block.length
        evictedBlocks += 1
        return true
    }

    // MARK: - Feeds

    /// Subscribes a reader at `offset`. Initial resident bytes from `offset` on are delivered in
    /// order on the caller's thread before this returns; later bytes arrive in order on `feedQueue`
    /// as writers make them resident. `deliver` returns false to stop the feed (the reader has no
    /// room); `ended` is not called then. `ended` runs once, when the next byte is neither resident
    /// nor (with `followsClaims`) on its way through another connection's claim, nor (with
    /// `waitsForPlayback`) ahead of the playback reader (`playbackWillReach`), or when the store
    /// ends. Returns nil when the store is off.
    func subscribe(at offset: Int64, label: String, followsClaims: Bool, waitsForPlayback: Bool = false,
                   maxAheadOfPlayback: Int64? = nil,
                   deliver: @escaping @Sendable (Data, Int64) -> Bool,
                   ended: @escaping @Sendable () -> Void) -> Feed? {
        // Start with `draining = true` before exposing the feed in `feeds`, so any concurrent writer
        // folds into `feed.again` instead of racing the caller's synchronous first delivery.
        let feed: Feed? = lock.withLock {
            guard usableLocked else { return nil }
            let feed = Feed(id: nextID, label: label, cursor: offset, followsClaims: followsClaims,
                            waitsForPlayback: waitsForPlayback, maxAheadOfPlayback: maxAheadOfPlayback,
                            draining: true, deliver: deliver, ended: ended)
            nextID &+= 1
            feed.store = self
            feeds[feed.id] = feed
            return feed
        }
        if let feed { drain(feed, alreadyClaimed: true) }
        return feed
    }

    fileprivate func dropFeed(_ id: UInt64) {
        lock.withLock { _ = feeds.removeValue(forKey: id) }
    }

    /// Coalesces wakeups per feed so at most one drain task is queued per active feed at any time.
    private func scheduleDrain(_ feed: Feed) {
        let shouldDispatch: Bool = feed.lock.withLock {
            if feed.cancelled || feed.finished { return false }
            if feed.draining || feed.scheduled {
                feed.again = true
                return false
            }
            feed.scheduled = true
            return true
        }
        guard shouldDispatch else { return }
        feedQueue.async { [weak self] in
            self?.drain(feed, alreadyClaimed: false)
        }
    }

    /// Delivers what is resident at the feed's cursor, in order, one drainer at a time per feed.
    private func drain(_ feed: Feed, alreadyClaimed: Bool) {
        if !alreadyClaimed {
            let claimed: Bool = feed.lock.withLock {
                feed.scheduled = false
                guard !feed.cancelled, !feed.finished, !feed.draining else { return false }
                feed.draining = true
                return true
            }
            guard claimed else { return }
        }
        while true {
            feed.lock.lock()
            feed.again = false
            let cancelled = feed.cancelled
            let cursor = feed.cursor
            feed.lock.unlock()
            if cancelled {
                feed.lock.withLock { feed.draining = false; feed.scheduled = false }
                return
            }
            enum Step { case read(Int, UInt64), wait, graceStarted, end }
            let step: Step = lock.withLock {
                guard usableLocked, feeds[feed.id] != nil else { return .end }
                let run = Int(min(Int64(Self.feedChunkBytes), resident.run(from: cursor)))
                if run > 0 { return .read(run, epoch) }
                if let total = validators?.totalLength, cursor >= total {
                    feeds.removeValue(forKey: feed.id)
                    return .end
                }
                if feed.followsClaims, let claim = claimCoveringLocked(cursor, excluding: nil),
                   Self.within(feed.maxAheadOfPlayback, cursor, of: claim) {
                    return .wait
                }
                // One request by contract: the playback reader's writes bring it, however far (and
                // within `maxAheadOfPlayback` while the reader opens).
                if feed.waitsForPlayback {
                    switch playbackReachLocked(cursor, maxAhead: feed.maxAheadOfPlayback) {
                    case .coming:
                        feed.playbackAbsentSince = nil
                        return .wait
                    case .absent:
                        let now = DispatchTime.now()
                        guard let since = feed.playbackAbsentSince else {
                            feed.playbackAbsentSince = now
                            return .graceStarted
                        }
                        let deadline = since + playbackAbsenceGraceSeconds
                        if now < deadline { return .wait }
                    case .never:
                        break
                    }
                }
                feeds.removeValue(forKey: feed.id)
                return .end
            }
            switch step {
            case .read(let run, let readEpoch):
                var data = Data(count: run)
                let copied = data.withUnsafeMutableBytes {
                    copyRange(from: cursor, maxCount: run, into: $0.baseAddress!, expectedEpoch: readEpoch)
                }
                guard copied > 0 else {
                    // The block was evicted, unreadable on disk, or the store was invalidated:
                    // loop to re-check current store state cleanly.
                    continue
                }
                data.count = copied
                let proceed: Bool = feed.lock.withLock {
                    guard !feed.cancelled, !feed.finished else {
                        feed.draining = false
                        feed.scheduled = false
                        return false
                    }
                    feed.cursor = cursor + Int64(copied)
                    return true
                }
                guard proceed else { return }
                SourceReaderByteLedger.shared.addStore(copied, label: feed.label)
                if !feed.deliver(data, cursor) {
                    feed.lock.withLock {
                        feed.cancelled = true
                        feed.finished = true
                        feed.draining = false
                        feed.scheduled = false
                    }
                    dropFeed(feed.id)
                    return
                }
                continue
            case .end:
                let shouldFinish: Bool = feed.lock.withLock {
                    defer {
                        feed.cancelled = true
                        feed.finished = true
                        feed.draining = false
                        feed.scheduled = false
                    }
                    return !feed.finished
                }
                if shouldFinish { feed.ended() }
                return
            case .graceStarted:
                // Look again once the grace is over, also when nothing else wakes the feed.
                feedQueue.asyncAfter(deadline: .now() + playbackAbsenceGraceSeconds + 0.05) { [weak self, weak feed] in
                    guard let self, let feed else { return }
                    self.scheduleDrain(feed)
                }
                fallthrough
            case .wait:
                feed.lock.lock()
                if feed.again && !feed.cancelled {
                    feed.lock.unlock()
                    continue
                }
                feed.draining = false
                feed.scheduled = false
                feed.lock.unlock()
                return
            }
        }
    }
}

/// Shared source bytes: the segment cache and the store's disk tier share one budget, and
/// segments come first. The store may hold on disk what the segment cache leaves of the session's
/// retention budget, refreshed whenever the cache's resident set changes.
final class SourceByteStoreDiskLink: @unchecked Sendable {
    /// The folder, inside the segment cache's session directory so the stale sweep removes it too.
    static let folderName = "source-bytes"

    private weak var store: SourceByteStore?
    private weak var cache: SegmentCache?
    private let folder: URL
    private let budgetBytes: Int
    private let lock = NSLock()
    private var detached = false

    init(store: SourceByteStore, cache: SegmentCache, budgetBytes: Int) {
        self.store = store
        self.cache = cache
        self.folder = cache.sessionDir.appendingPathComponent(Self.folderName, isDirectory: true)
        self.budgetBytes = budgetBytes
        store.attachDisk(folder: folder,
                         allowanceBytes: Self.allowance(budgetBytes: budgetBytes, segmentBytes: cache.totalBytes))
    }

    static func allowance(budgetBytes: Int, segmentBytes: Int) -> Int { max(0, budgetBytes - segmentBytes) }

    /// The segment cache's resident set changed: give the store what is left.
    func refresh() {
        guard !lock.withLock({ detached }), let store, let cache else { return }
        store.setDiskAllowance(Self.allowance(budgetBytes: budgetBytes, segmentBytes: cache.totalBytes), for: folder)
    }

    /// Detaches this link before its segment cache closes and deletes its session folder, so its
    /// resident-set callback cannot clobber a replacement session's allowance and no disk reads or
    /// spills target the deleted directory.
    func detach() {
        let first: Bool = lock.withLock {
            defer { detached = true }
            return !detached
        }
        guard first else { return }
        store?.detachDisk(folder: folder)
    }

    /// Bytes on disk the session's retention claim counts besides the segments.
    var diskBytes: Int { lock.withLock({ detached }) ? 0 : (store?.diskBytesNow ?? 0) }

    /// Holds the link for the cache's resident-set callback, which exists before the link does.
    final class Slot: @unchecked Sendable {
        private let lock = NSLock()
        private var link: SourceByteStoreDiskLink?
        var value: SourceByteStoreDiskLink? {
            get { lock.withLock { link } }
            set { lock.withLock { link = newValue } }
        }
    }
}
