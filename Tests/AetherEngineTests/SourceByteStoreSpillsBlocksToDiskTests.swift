import Testing
import Foundation
@testable import AetherEngine

/// Disk tier: a complete block memory evicts moves to a file in the session folder and is
/// read back from there, within its own byte budget; an incomplete block is dropped as before.
@Suite("Source byte store spills complete blocks to disk", .offCooperativePool, .timeLimit(.minutes(3)))
struct SourceByteStoreSpillsBlocksToDiskTests {

    static let block = SourceByteStore.blockSize
    static func bytes(_ range: Range<Int64>) -> [UInt8] { PatternBytes.bytes(range, multiplier: 7, shift: 13) }

    /// A store with one block of memory, so the second block written evicts the first.
    static func store(diskBlocks: Int) -> (SourceByteStore, URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssb-disk-\(UUID().uuidString)", isDirectory: true)
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: Int(block),
                                    diskFolder: folder, diskBudgetBytes: diskBlocks * Int(block))
        return (store, folder)
    }

    static func write(_ store: SourceByteStore, _ range: Range<Int64>, waitForSpills: Bool = true) {
        let data = bytes(range)
        data.withUnsafeBytes { _ = store.write($0, at: range.lowerBound, claim: nil) }
        if waitForSpills { store.waitForSpillsForTesting() }
    }

    static func read(_ store: SourceByteStore, at offset: Int64, count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        let n = out.withUnsafeMutableBytes { store.read(at: offset, into: $0.baseAddress!, maxLength: count, label: "t") }
        return Array(out.prefix(n))
    }

    /// Blocks 2 and up: away from the head, which retention keeps in memory.
    static func blockRange(_ index: Int64) -> Range<Int64> { (index * block)..<((index + 1) * block) }

    static func files(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    @Test("a complete block evicted from memory is read back from disk byte for byte")
    func spilledBlockReadsBack() {
        let (store, folder) = Self.store(diskBlocks: 4)
        defer { store.end(); try? FileManager.default.removeItem(at: folder) }
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        let status = store.status
        #expect(status.allocatedBytes == Int(Self.block), "memory holds one block")
        #expect(status.diskBytes == Int(Self.block))
        #expect(status.residentBytes == 2 * Self.block, "both blocks are held, in one tier or the other")
        let r = Self.blockRange(2)
        #expect(Self.read(store, at: r.lowerBound, count: Int(Self.block)) == Self.bytes(r))
        #expect(Self.read(store, at: r.lowerBound + 12_345, count: 777) == Self.bytes((r.lowerBound + 12_345)..<(r.lowerBound + 13_122)))
        #expect(Self.files(folder) == ["block-2.bin"])
    }

    @Test("a feed delivers bytes from the disk tier")
    func feedReadsDisk() throws {
        let (store, folder) = Self.store(diskBlocks: 4)
        defer { store.end(); try? FileManager.default.removeItem(at: folder) }
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        let got = Locked<[UInt8]>([])
        let feed = store.subscribe(at: Self.blockRange(2).lowerBound, label: "t", followsClaims: false,
                                   deliver: { data, _ in got.mutate { $0 += data }; return true }, ended: {})
        _ = try #require(feed)
        #expect(got.value == Self.bytes(Self.blockRange(2).lowerBound..<Self.blockRange(3).upperBound))
    }

    @Test("an incomplete block leaving memory is dropped, not spilled")
    func incompleteBlockDropped() {
        let (store, folder) = Self.store(diskBlocks: 4)
        defer { store.end(); try? FileManager.default.removeItem(at: folder) }
        let r = Self.blockRange(2)
        Self.write(store, r.lowerBound..<(r.lowerBound + Self.block / 2))
        Self.write(store, Self.blockRange(3))
        #expect(store.status.diskBytes == 0)
        #expect(Self.read(store, at: r.lowerBound, count: 16).isEmpty)
        #expect(Self.files(folder).isEmpty)
    }

    @Test("the disk budget drops the least recently used disk block")
    func diskBudgetEvicts() {
        let (store, folder) = Self.store(diskBlocks: 1)
        defer { store.end(); try? FileManager.default.removeItem(at: folder) }
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))   // 2 -> disk
        Self.write(store, Self.blockRange(4))   // 3 -> disk, 2 dropped for room
        #expect(store.status.diskBytes == Int(Self.block))
        #expect(Self.read(store, at: Self.blockRange(2).lowerBound, count: 16).isEmpty)
        #expect(Self.read(store, at: Self.blockRange(3).lowerBound, count: 16) == Self.bytes(Self.blockRange(3).prefix(16)))
        #expect(Self.files(folder) == ["block-3.bin"])
    }

    @Test("writing over a block the disk holds allocates no memory and changes nothing")
    func writeOverDiskBlock() {
        let (store, folder) = Self.store(diskBlocks: 4)
        defer { store.end(); try? FileManager.default.removeItem(at: folder) }
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        let before = store.status
        Self.write(store, Self.blockRange(2))
        #expect(store.status.allocatedBytes == before.allocatedBytes)
        #expect(store.status.diskBytes == before.diskBytes)
        #expect(Self.read(store, at: Self.blockRange(2).lowerBound, count: 64) == Self.bytes(Self.blockRange(2).prefix(64)))
    }

    @Test("a disk block that cannot be read back is dropped, and the read returns nothing for it")
    func unreadableDiskBlockDropped() {
        let (store, folder) = Self.store(diskBlocks: 4)
        defer { store.end(); try? FileManager.default.removeItem(at: folder) }
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("block-2.bin"))
        #expect(Self.read(store, at: Self.blockRange(2).lowerBound, count: 16).isEmpty)
        #expect(store.status.diskBytes == 0)
        #expect(store.status.residentBytes == Self.block)
    }

    @Test("ending the store deletes its disk blocks")
    func endDeletesFiles() {
        let (store, folder) = Self.store(diskBlocks: 4)
        defer { try? FileManager.default.removeItem(at: folder) }
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        #expect(!Self.files(folder).isEmpty)
        store.end()
        #expect(Self.files(folder).isEmpty)
        #expect(store.status.diskBytes == 0)
    }

    @Test("a spill's file is written with the store lock free, and the block reads from memory meanwhile")
    func spillWritesOutsideTheLock() {
        let (store, folder) = Self.store(diskBlocks: 4)
        defer { store.end(); try? FileManager.default.removeItem(at: folder) }
        let seen = Locked<(locked: Bool, bytes: [UInt8], onDisk: Int)?>(nil)
        let r = Self.blockRange(2)
        store.spillWillWriteForTesting = { [unowned store] in
            let locked = store.isLockedForTesting
            // Reading takes the lock, so only when it is free (a held lock would hang the test).
            let bytes = locked ? [] : Self.read(store, at: r.lowerBound + 100, count: 32)
            seen.mutate { $0 = (locked, bytes, Self.files(folder).count) }
        }
        Self.write(store, r)
        Self.write(store, Self.blockRange(3))
        let s = seen.value
        #expect(s?.locked == false, "the file write ran under the store lock")
        #expect(s?.bytes == Self.bytes((r.lowerBound + 100)..<(r.lowerBound + 132)))
        #expect(s?.onDisk == 0, "the hook runs before the file exists")
        #expect(Self.files(folder) == ["block-2.bin"])
        #expect(store.status.diskBytes == Int(Self.block))
    }

    @Test("a purge during a spill's file write leaves no file and no bytes")
    func purgeDuringSpill() {
        let (store, folder) = Self.store(diskBlocks: 4)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.spillWillWriteForTesting = { [unowned store] in store.end() }
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        #expect(Self.files(folder).isEmpty)
        #expect(store.status.diskBytes == 0)
        #expect(store.status.residentBytes == 0)
    }

    @Test("an allowance that shrinks during a spill's file write drops the block it was writing")
    func allowanceShrinksDuringSpill() {
        let (store, folder) = Self.store(diskBlocks: 4)
        defer { store.end(); try? FileManager.default.removeItem(at: folder) }
        store.spillWillWriteForTesting = { [unowned store] in store.setDiskAllowance(0) }
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        #expect(Self.files(folder).isEmpty)
        #expect(store.status.diskBytes == 0)
        #expect(Self.read(store, at: Self.blockRange(2).lowerBound, count: 16).isEmpty)
        #expect(Self.read(store, at: Self.blockRange(3).lowerBound, count: 16) == Self.bytes(Self.blockRange(3).prefix(16)),
                "the block in memory is untouched")
    }

    @Test("a cancelled spill finishing late never overwrites or deletes a newer spill of the same block")
    func cancelledSpillDoesNotClobberNewerSpill() {
        // 64 MiB (16 blocks) reserves 2 staging blocks (8 MiB), so a newer spill of block 2 can be
        // queued while the cancelled first spill of block 2 is still in flight.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssb-disk-clobber-\(UUID().uuidString)", isDirectory: true)
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: 16 * Int(Self.block),
                                    diskFolder: folder, diskBudgetBytes: 8 * Int(Self.block))
        defer { store.end(); try? FileManager.default.removeItem(at: folder) }
        let fired = Locked<Bool>(false)
        store.spillWillWriteForTesting = { [unowned store] in
            var first = false
            fired.mutate {
                if !$0 { $0 = true; first = true }
            }
            guard first else { return }
            // Cancel the first spill of block 2, then re-write and re-spill block 2 before the
            // first spill finishes its write and cleanup.
            store.setDiskAllowance(0)
            store.setDiskAllowance(8 * Int(Self.block))
            Self.write(store, Self.blockRange(2), waitForSpills: false)
            // Touch blocks 4...16 so block 2 is oldest and gets evicted into the second spill slot.
            for idx: Int64 in 4...16 { _ = Self.read(store, at: idx * Self.block, count: 1) }
            Self.write(store, (17 * Self.block)..<(17 * Self.block + 64), waitForSpills: false)
        }
        // Block 2 is complete (spills); blocks 3...15 are partial (drop on eviction without taking a spill slot).
        Self.write(store, Self.blockRange(2), waitForSpills: false)
        for idx: Int64 in 3...15 {
            Self.write(store, (idx * Self.block)..<(idx * Self.block + 64), waitForSpills: false)
        }
        Self.write(store, (16 * Self.block)..<(16 * Self.block + 64))
        #expect(Self.files(folder) == ["block-2.bin"])
        #expect(Self.read(store, at: Self.blockRange(2).lowerBound, count: 64) == Self.bytes(Self.blockRange(2).prefix(64)))
        #expect(store.status.diskBytes == Int(Self.block))
        #expect(store.status.peakAllocatedBytes <= 16 * Int(Self.block))
    }

    @Test("without a disk budget an evicted block is dropped")
    func noDiskBudget() {
        let (store, folder) = Self.store(diskBlocks: 0)
        defer { store.end(); try? FileManager.default.removeItem(at: folder) }
        Self.write(store, Self.blockRange(2))
        Self.write(store, Self.blockRange(3))
        #expect(store.status.diskBytes == 0)
        #expect(Self.read(store, at: Self.blockRange(2).lowerBound, count: 16).isEmpty)
        #expect(store.diskFolder == nil)
    }
}

private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T { lock.withLock { _value } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&_value) } }
}
