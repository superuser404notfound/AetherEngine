import Testing
import Foundation
@testable import AetherEngine

/// What the store guarantees under concurrency:
/// - live backing buffers (resident blocks and spills) stay inside the memory budget, under concurrent
///   writes and cancellations
/// - disk reads run outside the store lock and never return bytes from before an invalidation
/// - spill writes and side-reader feed delivery never block the playback writer
/// - a validator mismatch disables and purges the store atomically
/// - a closed reader releases its claim, and a fabricated range disables the store fail-closed
@Suite("Source byte store concurrency, bounds and isolation", .offCooperativePool, .timeLimit(.minutes(3)))
struct SourceByteStoreConcurrencyAndBoundsTests {
    static let block = SourceByteStore.blockSize
    static func bytes(_ range: Range<Int64>) -> [UInt8] { PatternBytes.bytes(range, multiplier: 13, shift: 11) }
    static func blockRange(_ index: Int64) -> Range<Int64> { (index * block)..<((index + 1) * block) }

    static func write(_ store: SourceByteStore, _ range: Range<Int64>, claim: SourceByteStore.Claim? = nil) {
        let data = bytes(range)
        data.withUnsafeBytes { _ = store.write($0, at: range.lowerBound, claim: claim) }
    }

    static func read(_ store: SourceByteStore, at offset: Int64, count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        let n = out.withUnsafeMutableBytes { store.read(at: offset, into: $0.baseAddress!, maxLength: count, label: "t") }
        return Array(out.prefix(n))
    }

    static func tempFolder(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ssb-adv-\(tag)-\(UUID().uuidString)", isDirectory: true)
    }

    // MARK: - spill memory accounting, hard bound, and non-blocking playback writes

    @Test("a blocked spill stays charged to allocatedBytes, never stalls playback writes, and caps live memory under cancellations")
    func blockedAndCancelledSpillStaysAccountedAndBounded() async throws {
        let folder = Self.tempFolder("f1")
        defer { try? FileManager.default.removeItem(at: folder) }
        // 8 MiB budget (2 blocks): 4 MiB memory tier + 4 MiB spill staging -> hard 8 MiB total cap.
        let budget = 2 * Int(Self.block)
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: budget,
                                    diskFolder: folder, diskBudgetBytes: 8 * Int(Self.block))
        defer { store.end() }

        let spillGate = SyncGate()
        let spillEntered = StoreFeedFlag()
        let spillCount = LockedInt()
        store.spillWillWriteForTesting = {
            if spillCount.increment() == 1 {
                spillEntered.set()
                spillGate.wait()
            }
        }
        defer { spillGate.open() }

        // Block 2 fills memory tier (4 MiB); block 3 evicts block 2 into the async spill worker.
        Self.write(store, Self.blockRange(2))
        let writerReturned = StoreFeedFlag()
        Thread.detachNewThread {
            Self.write(store, Self.blockRange(3))
            writerReturned.set()
        }

        try await waitFor { spillEntered.isSet }
        // playback write must return without waiting for the blocked spill worker.
        try await waitFor { writerReturned.isSet }

        // both block 2 (in-flight spill) and block 3 (in memory) are accounted in allocatedBytes.
        let duringSpill = store.status
        #expect(duringSpill.allocatedBytes == budget)
        #expect(duringSpill.spillingBytes == Int(Self.block))
        #expect(duringSpill.peakAllocatedBytes <= budget)

        // Cancel the in-flight spill while still parked, re-enable disk allowance, and hammer from
        // multiple writer threads. Live memory must stay within budget and no second spill may start
        // while the cancelled spill still holds the staging budget.
        store.setDiskAllowance(0)
        store.setDiskAllowance(8 * Int(Self.block))
        #expect(store.status.allocatedBytes == budget)
        #expect(store.status.spillingBytes == Int(Self.block))

        let writersDone = LockedInt()
        let overshoot = StoreFeedFlag()
        for t in 0..<4 {
            Thread.detachNewThread {
                for step in 0..<3 {
                    let idx = Int64(4 + t * 3 + step)
                    Self.write(store, Self.blockRange(idx))
                    let s = store.status
                    if s.allocatedBytes > budget || s.peakAllocatedBytes > budget {
                        overshoot.set()
                    }
                }
                writersDone.increment()
            }
        }
        try await waitFor { writersDone.value == 4 }
        #expect(!overshoot.isSet, "concurrent writes exceeded the 8 MiB budget while a cancelled spill was held")
        #expect(spillCount.value == 1, "no second spill may start while the cancelled spill holds the staging budget")

        // Ending the store while the cancelled spill is parked keeps its live buffer accounted until freed.
        store.end()
        #expect(store.status.allocatedBytes == Int(Self.block))
        #expect(store.status.spillingBytes == Int(Self.block))

        spillGate.open()
        try await waitFor { store.status.allocatedBytes == 0 }
        #expect(store.status.spillingBytes == 0)
        #expect(store.status.peakAllocatedBytes <= budget)
        #expect(store.status.diskBytes == 0)
        let remainingFiles = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        #expect(remainingFiles.isEmpty, "cancelled spill left files behind: \(remainingFiles)")
    }

    @Test("a single multi-block write keeps live backing buffers within memoryBudgetBytes even when spilling")
    func singleMultiBlockWriteStaysWithinBudget() async throws {
        let folder = Self.tempFolder("f1-multi")
        defer { try? FileManager.default.removeItem(at: folder) }
        let budget = 2 * Int(Self.block)
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: budget,
                                    diskFolder: folder, diskBudgetBytes: 8 * Int(Self.block))
        let backing = LiveBackingProbe()
        store.backingDidChangeForTesting = backing.record
        defer { store.end() }

        let spillGate = SyncGate()
        store.spillWillWriteForTesting = { spillGate.wait() }
        defer { spillGate.open() }

        // 4 complete blocks (16 MiB) in one call into an 8 MiB store while spills are stalled: block 2
        // goes to the parked spill, blocks 3 and 4 are dropped, block 5 stays. A dropped block's buffer
        // must be gone before the next block is allocated in the same write.
        let fourBlocks = (2 * Self.block)..<(6 * Self.block)
        Self.write(store, fourBlocks)
        let s = store.status
        #expect(backing.peak <= budget, "live backing peaked at \(backing.peak) bytes over a \(budget) byte budget")
        #expect(backing.live == s.allocatedBytes)
        #expect(s.peakAllocatedBytes <= budget)
        #expect(Self.read(store, at: Self.blockRange(2).lowerBound, count: 4096)
            == Self.bytes(Self.blockRange(2).prefix(4096)))
        #expect(Self.read(store, at: Self.blockRange(5).lowerBound, count: 4096)
            == Self.bytes(Self.blockRange(5).prefix(4096)))

        spillGate.open()
        store.waitForSpillsForTesting()
        #expect(store.status.spillingBytes == 0)
        #expect(store.status.diskBytes == Int(Self.block))
        #expect(backing.peak <= budget)
        #expect(backing.live == store.status.allocatedBytes)
        #expect(Self.read(store, at: Self.blockRange(2).upperBound - 4096, count: 4096)
            == Self.bytes(Self.blockRange(2).suffix(4096)))

        store.end()
        #expect(backing.live == 0)
        let remainingFiles = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        #expect(remainingFiles.isEmpty, "ended store left files behind: \(remainingFiles)")
    }

    @Test("a committed spill frees its buffer before a writer can allocate against its budget")
    func committedSpillFreesBeforeItsBudgetIsReused() async throws {
        let folder = Self.tempFolder("f1-commit")
        defer { try? FileManager.default.removeItem(at: folder) }
        let budget = 2 * Int(Self.block)
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: budget,
                                    diskFolder: folder, diskBudgetBytes: 8 * Int(Self.block))
        let backing = LiveBackingProbe()
        store.backingDidChangeForTesting = backing.record
        defer { store.end() }

        // The first spill to finish writes block 4 from the spill worker, right after the commit.
        let finishes = LockedInt()
        let wroteAfterCommit = StoreFeedFlag()
        store.spillDidFinishForTesting = {
            guard finishes.increment() == 1 else { return }
            Self.write(store, Self.blockRange(4))
            wroteAfterCommit.set()
        }

        // Block 3 evicts block 2 into a spill; its commit hands block 4 the credit.
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        try await waitFor { wroteAfterCommit.isSet }
        store.waitForSpillsForTesting()

        #expect(backing.peak <= budget, "live backing peaked at \(backing.peak) bytes over a \(budget) byte budget")
        #expect(backing.live == store.status.allocatedBytes)
        #expect(store.status.diskBytes == 2 * Int(Self.block))
        for index: Int64 in [2, 3, 4] {
            #expect(Self.read(store, at: Self.blockRange(index).lowerBound + 100, count: 4096)
                == Array(Self.bytes(Self.blockRange(index).dropFirst(100).prefix(4096))), "block \(index)")
        }
        store.end()
        #expect(backing.live == 0)
    }

    @Test("a spill cancelled mid-write frees its buffer before a writer can allocate against its budget")
    func cancelledSpillFreesBeforeItsBudgetIsReused() async throws {
        let folder = Self.tempFolder("f1-cancel")
        defer { try? FileManager.default.removeItem(at: folder) }
        let budget = 2 * Int(Self.block)
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: budget,
                                    diskFolder: folder, diskBudgetBytes: 8 * Int(Self.block))
        let backing = LiveBackingProbe()
        store.backingDidChangeForTesting = backing.record
        defer { store.end() }

        let spillGate = SyncGate()
        let spillEntered = StoreFeedFlag()
        store.spillWillWriteForTesting = {
            spillEntered.set()
            spillGate.wait()
        }
        defer { spillGate.open() }
        let finishes = LockedInt()
        let wroteAfterDiscard = StoreFeedFlag()
        store.spillDidFinishForTesting = {
            guard finishes.increment() == 1 else { return }
            Self.write(store, Self.blockRange(4))
            wroteAfterDiscard.set()
        }

        // Block 2's spill parks mid-write; a zero disk allowance cancels it. Its buffer stays live
        // and charged until the worker discards it.
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        try await waitFor { spillEntered.isSet }
        store.setDiskAllowance(0)
        #expect(store.status.spillingBytes == Int(Self.block))
        #expect(backing.live == store.status.allocatedBytes)

        spillGate.open()
        try await waitFor { wroteAfterDiscard.isSet }
        store.waitForSpillsForTesting()

        #expect(backing.peak <= budget, "live backing peaked at \(backing.peak) bytes over a \(budget) byte budget")
        #expect(backing.live == store.status.allocatedBytes)
        #expect(store.status.spillingBytes == 0)
        #expect(Self.read(store, at: Self.blockRange(2).lowerBound, count: 1).isEmpty)
        for index: Int64 in [3, 4] {
            #expect(Self.read(store, at: Self.blockRange(index).lowerBound, count: 4096)
                == Array(Self.bytes(Self.blockRange(index).prefix(4096))), "block \(index)")
        }
        let remainingFiles = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        #expect(remainingFiles.isEmpty, "cancelled spill left files behind: \(remainingFiles)")
        store.end()
        #expect(backing.live == 0)
    }

    // MARK: - disk reads outside the store lock

    @Test("a blocked disk read does not hold the store lock or block playback memory reads, writes, or planning")
    func blockedDiskReadDoesNotBlockPlayback() async throws {
        let folder = Self.tempFolder("f2-lock")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: 2 * Int(Self.block),
                                    diskFolder: folder, diskBudgetBytes: 4 * Int(Self.block))
        defer { store.end() }
        #expect(store.admitResponse(totalLength: 16 * Self.block, etag: nil, lastModified: nil))

        // Spill block 2 to disk and keep block 3 in memory.
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        store.waitForSpillsForTesting()
        #expect(store.status.diskBytes == Int(Self.block))

        let diskGate = SyncGate()
        let diskEntered = StoreFeedFlag()
        let lockWasHeldDuringDiskRead = StoreFeedFlag()
        store.diskWillReadForTesting = {
            if store.isLockedForTesting { lockWasHeldDuringDiskRead.set() }
            diskEntered.set()
            diskGate.wait()
        }
        defer { diskGate.open() }

        let sideBytes = OwnThreadResult<[UInt8]> {
            Self.read(store, at: Self.blockRange(2).lowerBound + 512, count: 4096)
        }
        try await waitFor { diskEntered.isSet }
        #expect(!lockWasHeldDuringDiskRead.isSet, "the disk read ran while holding the store lock")
        #expect(!store.isLockedForTesting)

        // While the side reader is parked on disk I/O, playback must make immediate progress on
        // memory reads, writes, and claim planning.
        let playbackDone = StoreFeedFlag()
        let memoryReadOK = StoreFeedFlag()
        let planOK = StoreFeedFlag()
        Thread.detachNewThread {
            let mem = Self.read(store, at: Self.blockRange(3).lowerBound, count: 1024)
            if mem == Self.bytes((Self.blockRange(3).lowerBound)..<(Self.blockRange(3).lowerBound + 1024)) {
                memoryReadOK.set()
            }
            if case .fetch(let claim) = store.plan(at: 10 * Self.block, end: nil, label: "pump",
                                                   priority: .playback, preempt: {}) {
                planOK.set()
                Self.write(store, (10 * Self.block)..<(10 * Self.block + 4096), claim: claim)
                store.release(claim)
            }
            playbackDone.set()
        }
        try await waitFor { playbackDone.isSet }
        #expect(memoryReadOK.isSet)
        #expect(planOK.isSet)

        diskGate.open()
        let expected = Self.bytes((Self.blockRange(2).lowerBound + 512)..<(Self.blockRange(2).lowerBound + 4608))
        #expect(sideBytes.value() == expected)
    }

    @Test("invalidating the store during an in-flight disk read discards the read fail-closed")
    func invalidationDuringDiskReadReturnsZero() async throws {
        let folder = Self.tempFolder("f2-inv")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: 2 * Int(Self.block),
                                    diskFolder: folder, diskBudgetBytes: 4 * Int(Self.block))
        defer { store.end() }
        #expect(store.admitResponse(totalLength: 16 * Self.block, etag: "\"v1\"", lastModified: nil))
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        store.waitForSpillsForTesting()

        let diskGate = SyncGate()
        let diskEntered = StoreFeedFlag()
        store.diskWillReadForTesting = {
            diskEntered.set()
            diskGate.wait()
        }
        defer { diskGate.open() }

        let readResult = OwnThreadResult<[UInt8]> {
            Self.read(store, at: Self.blockRange(2).lowerBound, count: 4096)
        }
        try await waitFor { diskEntered.isSet }

        // Validator mismatch invalidates and bumps epoch while the disk read is paused.
        #expect(!store.admitResponse(totalLength: 16 * Self.block, etag: "\"v2\"", lastModified: nil))
        #expect(!store.isEnabled)
        diskGate.open()
        #expect(readResult.value().isEmpty, "a disk read crossing invalidation must fail closed and return 0 bytes")
        #expect(store.status.hitBytes == 0)
    }

    @Test("evicting and replacing a disk block during an in-flight disk read never corrupts or drops the newer block")
    func diskBlockReplacedDuringRead() async throws {
        let folder = Self.tempFolder("f2-rep")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: 2 * Int(Self.block),
                                    diskFolder: folder, diskBudgetBytes: 4 * Int(Self.block))
        defer { store.end() }
        #expect(store.admitResponse(totalLength: 16 * Self.block, etag: nil, lastModified: nil))
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        store.waitForSpillsForTesting()

        let diskGate = SyncGate()
        let diskEntered = StoreFeedFlag()
        let hooked = LockedInt()
        store.diskWillReadForTesting = {
            if hooked.increment() == 1 {
                diskEntered.set()
                diskGate.wait()
            }
        }
        defer { diskGate.open() }

        let staleRead = OwnThreadResult<[UInt8]> {
            Self.read(store, at: Self.blockRange(2).lowerBound, count: 1024)
        }
        try await waitFor { diskEntered.isSet }

        // Drop old block-2.bin, re-write block 2 and re-spill it to a new inode while the old read
        // is parked before open(). Writing block 2 spills block 3, and writing block 4 spills block 2.
        // The staging budget holds one spill, so block 3's spill must land before block 4 is
        // written, or block 2 is dropped instead of spilled.
        store.setDiskAllowance(0)
        store.setDiskAllowance(4 * Int(Self.block))
        Self.write(store, Self.blockRange(2))
        store.waitForSpillsForTesting()
        Self.write(store, Self.blockRange(4))
        store.waitForSpillsForTesting()
        #expect(store.status.diskBytes == 2 * Int(Self.block))

        // Old read resumes: inode mismatch yields a clean cache miss (empty) WITHOUT dropping the newer block 2.
        diskGate.open()
        #expect(staleRead.value().isEmpty, "stale-generation disk read must return a miss on inode mismatch")
        #expect(store.status.diskBytes == 2 * Int(Self.block), "stale miss must not drop the newer generation disk block")
        let fresh = Self.read(store, at: Self.blockRange(2).lowerBound, count: 1024)
        #expect(fresh == Self.bytes((Self.blockRange(2).lowerBound)..<(Self.blockRange(2).lowerBound + 1024)))
        #expect(store.status.diskHitBytes == 1024)
    }

    // MARK: - F3b: slow side feed never stalls playback writer

    @Test("a blocked side-reader feed callback does not stall playback writes, noteReadPosition, release, or unrelated reads")
    func blockedSideFeedDoesNotStallPlaybackWriter() async throws {
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: 4 * Int(Self.block))
        defer { store.end() }
        store.forbidSideFetches()
        #expect(store.admitResponse(totalLength: 16 * Self.block, etag: nil, lastModified: nil))
        let pumpReaderID = store.registerReader(priority: .playback)

        let pump = try #require({ () -> SourceByteStore.Claim? in
            if case .fetch(let c) = store.plan(at: 0, end: nil, label: "pump", priority: .playback, preempt: {}) { return c }
            return nil
        }())

        let feedGate = SyncGate()
        let feedEntered = StoreFeedFlag()
        let receivedA = LockedBytes()
        let receivedB = LockedBytes()
        let endedA = StoreFeedFlag()
        let endedB = StoreFeedFlag()
        let firstChunkDelivered = LockedInt()
        defer { feedGate.open() }

        let feedA = store.subscribe(
            at: 0, label: "subs-a", followsClaims: true, waitsForPlayback: true,
            deliver: { data, offset in
                receivedA.append(data, at: offset)
                if firstChunkDelivered.increment() == 1 {
                    feedEntered.set()
                    feedGate.wait()
                }
                return true
            },
            ended: { endedA.set() })
        let feedB = store.subscribe(
            at: 0, label: "subs-b", followsClaims: true, waitsForPlayback: true,
            deliver: { data, offset in
                receivedB.append(data, at: offset)
                return true
            },
            ended: { endedB.set() })
        _ = try #require(feedA)
        _ = try #require(feedB)

        // First write schedules feedA on feedQueue, where it blocks on feedGate.
        let firstWriteReturned = StoreFeedFlag()
        Thread.detachNewThread {
            Self.write(store, 0..<4096, claim: pump)
            firstWriteReturned.set()
        }
        try await waitFor { feedEntered.isSet }
        try await waitFor { firstWriteReturned.isSet }

        // While feedA is blocked, playback continues writing, updating position, reading, and releasing.
        let playbackDone = StoreFeedFlag()
        Thread.detachNewThread {
            Self.write(store, 4096..<8192, claim: pump)
            Self.write(store, 8192..<16384, claim: pump)
            store.noteReadPosition(pumpReaderID, offset: 32768)
            _ = Self.read(store, at: 8192, count: 4096)
            store.release(pump)
            playbackDone.set()
        }
        try await waitFor { playbackDone.isSet }

        // Unblock feedA: both feeds must receive every byte in strict order and then end cleanly
        // (because pump moved past 16384 and released its claim).
        feedGate.open()
        try await waitFor { endedA.isSet && endedB.isSet }
        let expected = Self.bytes(0..<Int64(16384))
        #expect(receivedA.value == expected)
        #expect(receivedB.value == expected)
        #expect(store.status.feeds == 0)
    }

    @Test("cancelling a feed or ending the store while a feed callback is blocked completes promptly")
    func cancelAndEndWhileFeedBlocked() async throws {
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: 4 * Int(Self.block))
        defer { store.end() }
        #expect(store.admitResponse(totalLength: 4 * Self.block, etag: nil, lastModified: nil))
        let pump = try #require({ () -> SourceByteStore.Claim? in
            if case .fetch(let c) = store.plan(at: 0, end: nil, label: "pump", priority: .playback, preempt: {}) { return c }
            return nil
        }())
        defer { store.release(pump) }

        let gate = SyncGate()
        let entered = StoreFeedFlag()
        let ended = StoreFeedFlag()
        let deliveries = LockedInt()
        defer { gate.open() }

        let rawFeed = store.subscribe(
            at: 0, label: "subs", followsClaims: true,
            deliver: { _, _ in
                if deliveries.increment() == 1 {
                    entered.set()
                    gate.wait()
                }
                return true
            },
            ended: { ended.set() })
        let feed = try #require(rawFeed)

        Self.write(store, 0..<4096, claim: pump)
        try await waitFor { entered.isSet }

        // Cancel while blocked, then write more bytes: cancel must return immediately and no further
        // deliveries or ended callbacks may fire after unblocking.
        feed.cancel()
        Self.write(store, 4096..<8192, claim: pump)
        gate.open()
        store.waitForFeedsForTesting()
        #expect(deliveries.value == 1)
        #expect(!ended.isSet)
        #expect(store.status.feeds == 0)
    }

    // MARK: - atomic validator mismatch invalidation

    @Test("validator mismatch atomically disables the store, bumps epoch, purges bytes, and keeps side fetches forbidden")
    func validatorMismatchIsAtomicAgainstConcurrentAccess() async throws {
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: 4 * Int(Self.block))
        defer { store.end() }
        store.forbidSideFetches()
        #expect(store.admitResponse(totalLength: 4 * Self.block, etag: "\"v1\"", lastModified: nil))
        let pump = try #require({ () -> SourceByteStore.Claim? in
            if case .fetch(let c) = store.plan(at: 0, end: nil, label: "pump", priority: .playback, preempt: {}) { return c }
            return nil
        }())
        Self.write(store, 0..<65536, claim: pump)

        let feedEnded = StoreFeedFlag()
        let rawFeed = store.subscribe(at: 65536, label: "subs", followsClaims: true,
                                      deliver: { _, _ in true }, ended: { feedEnded.set() })
        _ = try #require(rawFeed)
        let epochBefore = store.currentEpoch

        // Trigger mismatch while concurrent threads hammer read/write/plan.
        let stopWorkers = StoreFeedFlag()
        let sawEnabledAfterMismatch = StoreFeedFlag()
        let mismatchReturned = StoreFeedFlag()
        let workersDone = LockedInt()
        for _ in 0..<4 {
            Thread.detachNewThread {
                var buf = [UInt8](repeating: 0, count: 1024)
                while !stopWorkers.isSet {
                    let afterMismatch = mismatchReturned.isSet
                    let n = buf.withUnsafeMutableBytes { store.read(at: 0, into: $0.baseAddress!, maxLength: 1024, label: "r") }
                    let enabled = store.isEnabled
                    if afterMismatch && (n > 0 || enabled) {
                        sawEnabledAfterMismatch.set()
                    }
                    if case .fetch(let c) = store.plan(at: 1024, end: nil, label: "s", priority: .side, preempt: {}) {
                        store.release(c)
                        if afterMismatch { sawEnabledAfterMismatch.set() }
                    }
                }
                workersDone.increment()
            }
        }

        let admitted = store.admitResponse(totalLength: 4 * Self.block, etag: "\"v2\"", lastModified: nil)
        mismatchReturned.set()
        #expect(!admitted)
        #expect(!store.isEnabled)
        #expect(store.currentEpoch > epochBefore)
        #expect(store.status.residentBytes == 0)
        #expect(store.status.allocatedBytes == 0)
        #expect(store.status.claims == 0)
        #expect(store.status.feeds == 0)
        #expect(!store.sideFetchesAllowed, "one-request side-fetch ban must survive validator disable")
        #expect(feedEnded.isSet)

        // Late writes carrying the old claim epoch must be dropped.
        Self.write(store, 65536..<131072, claim: pump)
        #expect(store.status.residentBytes == 0)

        stopWorkers.set()
        try await waitFor { workersDone.value == 4 }
        #expect(!sawEnabledAfterMismatch.isSet)
    }

    // MARK: - AVIOReader claim cleanup and fabricated-range fail-closed

    @Test("closing a sequential AVIOReader without prior markClosed immediately releases its streaming claim")
    func closeWithoutMarkClosedReleasesStreamingClaim() async throws {
        let data = ReadersShareSourceBytesTests.blob(8 * 1024 * 1024)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        origin.holdBodies(after: 64 * 1024)
        defer { origin.releaseBodies() }

        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }

        let pump = AVIOReader(
            url: URL(string: "http://127.0.0.1:\(origin.port)/seq.mkv")!,
            label: "pump", sequentialOnly: true, sourceByteStore: store, storePriority: .playback)
        try pump.open()
        try await waitFor { store.status.claims == 1 }

        // Close directly without calling markClosed() first; the streaming claim must drop immediately
        // even while the origin is still holding the body.
        pump.close()
        #expect(store.status.claims == 0, "close() without markClosed() leaked streamClaim")
    }

    @Test("a fabricated-range origin immediately releases its claim and disables the store fail-closed")
    func fabricatedRangeDisablesStoreAndReleasesClaim() async throws {
        let size: Int64 = 128 * 1024 * 1024
        let chunkAlign: Int64 = 8 * 1024 * 1024
        let respond: @Sendable (Int, Int64, String) -> ThrottledOriginServer.Directive = { _, offset, _ in
            guard offset > 0, offset < size / 2 else { return .serve206 }
            return .serve206Fabricated(bodyFrom: offset - offset % chunkAlign)
        }
        let server = try #require(ThrottledOriginServer(totalSize: size, patternedBody: true, respond: respond))
        defer { server.stop() }
        let url = URL(string: "http://127.0.0.1:\(server.port)/fabricated-ssb.ts")!

        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: 8 * Int(Self.block))
        defer { store.end() }
        let reader = AVIOReader(url: url, label: "pump", sourceByteStore: store, storePriority: .playback)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 1024 * 1024)
        defer { buf.deallocate() }
        var pos: Int64 = 0
        let limit = AVIOReader.persistentRangeBytes + 4 * 1024 * 1024
        while pos < limit {
            let n = reader.read(into: buf, size: Int32(1024 * 1024))
            if n <= 0 { break }
            pos += Int64(n)
        }
        #expect(!store.isEnabled, "fabricated-range detection must disable the shared store fail-closed")
        #expect(store.status.claims == 0, "fabricated-range detection must release the reader's claim immediately")
        #expect(store.status.residentBytes == 0)
    }

    @Test("disk tier reuse: a second side reader reads evicted blocks directly from the segment cache disk tier with zero origin fetches")
    func secondReaderReusesEvictedBlocksFromDiskTier() throws {
        let baseDir = Self.tempFolder("disk-reuse")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let size = 24 * 1024 * 1024
        let data = ReadersShareSourceBytesTests.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }

        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10, baseDirectory: baseDir)
        defer { cache.close() }
        // 8 MiB store memory budget (4 MiB memory tier + 4 MiB spill staging) forces blocks behind
        // the pump onto the linked disk tier as the pump advances through 20 MiB.
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: 2 * Int(Self.block))
        defer { store.end() }
        let link = SourceByteStoreDiskLink(store: store, cache: cache, budgetBytes: 8 * Int(Self.block))
        defer { link.detach() }

        let url = URL(string: "http://127.0.0.1:\(origin.port)/movie.mkv")!
        // Use deterministic 4 MiB chunk reads so each block completes and spills cleanly without
        // an asynchronous persistent window outrunning the 1-block staging cap under heavy load.
        let pump = AVIOReader(url: url, label: "pump", chunkSize: Int(Self.block),
                              prefetchEnabled: false, sourceByteStore: store, storePriority: .playback)
        try pump.open()
        for step in 0..<4 {
            let start = Int64(step) * Self.block
            let chunk = ReadersShareSourceBytesTests.read(pump, at: start, count: Int(Self.block))
            #expect(chunk == data.subdata(in: Int(start)..<Int(start + Self.block)))
            store.waitForSpillsForTesting()
        }
        pump.markClosed(); pump.close()
        store.waitForSpillsForTesting()

        let afterPump = store.status
        #expect(afterPump.diskBytes == 3 * Int(Self.block), "blocks 0, 1, and 2 must reside on the disk tier")
        #expect(afterPump.peakAllocatedBytes <= 2 * Int(Self.block))

        // A random-access side reader opens and reads back all 4 blocks across disk and memory tiers
        // with zero new origin requests and verifies direct disk-tier hits for all 3 disk blocks.
        let requestsBeforeSide = origin.servedRanges.count
        let diskHitsBefore = store.status.diskHitBytes
        let side = AVIOReader(url: url, label: "iframe", chunkSize: 1024 * 1024,
                              prefetchEnabled: false, sourceByteStore: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        for blockIdx in 0..<4 {
            let start = Int64(blockIdx) * Self.block
            let got = ReadersShareSourceBytesTests.read(side, at: start, count: Int(Self.block))
            #expect(got == data.subdata(in: Int(start)..<Int(start + Self.block)))
        }
        #expect(origin.servedRanges.count == requestsBeforeSide,
                "side reader hit the origin instead of the disk tier: \(origin.servedRanges.dropFirst(requestsBeforeSide))")
        let diskHits = store.status.diskHitBytes - diskHitsBefore
        #expect(diskHits == Int64(afterPump.diskBytes),
                "expected direct disk-tier hits == \(afterPump.diskBytes), got \(diskHits)")
    }
}

private final class SyncGate: @unchecked Sendable {
    private let cond = NSCondition()
    private var isOpen = false
    func wait() {
        cond.lock()
        while !isOpen { cond.wait() }
        cond.unlock()
    }
    func open() {
        cond.lock()
        isOpen = true
        cond.broadcast()
        cond.unlock()
    }
}

/// Live and peak backing bytes, counted at the store's allocation and free sites.
private final class LiveBackingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _live = 0
    private var _peak = 0
    func record(_ delta: Int) {
        lock.withLock {
            _live += delta
            _peak = max(_peak, _live)
        }
    }
    var live: Int { lock.withLock { _live } }
    var peak: Int { lock.withLock { _peak } }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    @discardableResult func increment() -> Int { lock.withLock { _value += 1; return _value } }
    var value: Int { lock.withLock { _value } }
}

private final class LockedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var expected: Int64 = 0
    func append(_ data: Data, at offset: Int64) {
        lock.withLock {
            precondition(offset == expected, "feed delivered out of order: got \(offset), expected \(expected)")
            bytes += data
            expected = offset + Int64(data.count)
        }
    }
    var value: [UInt8] { lock.withLock { bytes } }
}
