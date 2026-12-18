import Testing
import Foundation
@testable import AetherEngine

/// The store's disk tier lives in the segment cache's session folder and holds only what
/// the segments leave of the session's retention budget. Segments come first.
@Suite("Source byte store disk tier shares the segment cache's budget", .offCooperativePool, .timeLimit(.minutes(3)))
struct SourceByteStoreDiskSharesTheSegmentBudgetTests {

    static let block = SourceByteStore.blockSize

    static func write(_ store: SourceByteStore, block index: Int64) {
        let bytes = [UInt8](repeating: UInt8(truncatingIfNeeded: index), count: Int(block))
        bytes.withUnsafeBytes { _ = store.write($0, at: index * block, claim: nil) }
        store.waitForSpillsForTesting()
    }

    static func base() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ssb-link-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("the allowance is what the segments leave of the budget, never negative")
    func allowanceArithmetic() {
        #expect(SourceByteStoreDiskLink.allowance(budgetBytes: 100, segmentBytes: 30) == 70)
        #expect(SourceByteStoreDiskLink.allowance(budgetBytes: 100, segmentBytes: 130) == 0)
    }

    @Test("the link puts the disk tier in the cache's session folder, and segments growing shrink it")
    func segmentsComeFirst() throws {
        let baseDir = Self.base()
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10, baseDirectory: baseDir)
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: Int(Self.block))
        defer { store.end() }
        let link = SourceByteStoreDiskLink(store: store, cache: cache, budgetBytes: 3 * Int(Self.block))
        #expect(store.diskFolder == cache.sessionDir.appendingPathComponent(SourceByteStoreDiskLink.folderName, isDirectory: true))

        for index: Int64 in 2...5 { Self.write(store, block: index) }   // 2, 3, 4 go to disk
        #expect(store.diskBytesNow == 3 * Int(Self.block))
        #expect(link.diskBytes == 3 * Int(Self.block))

        #expect(cache.store(index: 0, data: Data(count: Int(Self.block) + 1)))
        link.refresh()
        #expect(store.diskBytesNow == Int(Self.block), "a segment of just over one block leaves room for one block")
        var probe = [UInt8](repeating: 0, count: 1)
        let fromNewest = probe.withUnsafeMutableBytes { store.read(at: 4 * Self.block, into: $0.baseAddress!, maxLength: 1, label: "t") }
        let fromOldest = probe.withUnsafeMutableBytes { store.read(at: 2 * Self.block, into: $0.baseAddress!, maxLength: 1, label: "t") }
        #expect(fromNewest == 1 && fromOldest == 0, "the least recently used disk blocks go first")
    }

    @Test("attaching another folder drops what the old one held")
    func reattachDrops() {
        let a = Self.base(), b = Self.base()
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: Int(Self.block),
                                    diskFolder: a, diskBudgetBytes: 4 * Int(Self.block))
        defer { store.end() }
        Self.write(store, block: 2)
        Self.write(store, block: 3)
        #expect(store.diskBytesNow == Int(Self.block))
        store.attachDisk(folder: b, allowanceBytes: 4 * Int(Self.block))
        #expect(store.diskBytesNow == 0)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: a.path)) ?? []).isEmpty)
        #expect(store.status.residentBytes == Self.block, "only the block still in memory is held")
    }

    @Test("detaching a link drops its disk blocks and ignores late refreshes, without disturbing a replacement link")
    func detachDropsAndIsolatesReplacement() {
        let a = Self.base(), b = Self.base()
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let cacheA = SegmentCache(forwardWindow: 10, backwardWindow: 10, baseDirectory: a)
        let cacheB = SegmentCache(forwardWindow: 10, backwardWindow: 10, baseDirectory: b)
        let store = SourceByteStore(hostDescription: "test", memoryBudgetBytes: Int(Self.block))
        defer { store.end() }

        let linkA = SourceByteStoreDiskLink(store: store, cache: cacheA, budgetBytes: 4 * Int(Self.block))
        Self.write(store, block: 2)
        Self.write(store, block: 3)
        #expect(store.diskBytesNow == Int(Self.block))

        linkA.detach()
        #expect(store.diskBytesNow == 0)
        #expect(linkA.diskBytes == 0)
        #expect(store.diskFolder == nil)

        // Replacement session attaches with a tighter budget; a late refresh or detach from linkA
        // must neither clobber linkB's allowance nor detach linkB's folder.
        let linkB = SourceByteStoreDiskLink(store: store, cache: cacheB, budgetBytes: Int(Self.block))
        Self.write(store, block: 4)
        Self.write(store, block: 5)
        #expect(store.diskBytesNow == Int(Self.block))
        linkA.refresh()
        linkA.detach()
        #expect(store.diskFolder == cacheB.sessionDir.appendingPathComponent(SourceByteStoreDiskLink.folderName, isDirectory: true))
        #expect(store.diskBytesNow == Int(Self.block))
        #expect(linkB.diskBytes == Int(Self.block))
    }

    @Test("a refresh from a superseded cache cannot change the current cache's allowance")
    func overlappingLinks() {
        let a = Self.base(), b = Self.base()
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let cacheA = SegmentCache(forwardWindow: 10, backwardWindow: 10, baseDirectory: a)
        let cacheB = SegmentCache(forwardWindow: 10, backwardWindow: 10, baseDirectory: b)
        let store = SourceByteStore(hostDescription: "test")
        let old = SourceByteStoreDiskLink(store: store, cache: cacheA, budgetBytes: 0)
        let current = SourceByteStoreDiskLink(store: store, cache: cacheB, budgetBytes: Int(Self.block))
        defer { current.detach() }
        old.refresh()
        old.detach()
        #expect(store.diskFolder == cacheB.sessionDir.appendingPathComponent(SourceByteStoreDiskLink.folderName, isDirectory: true))
    }

    @Test("the video engine attaches the disk tier where it builds the segment cache, and refreshes it")
    func engineWiresTheLink() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AetherEngine/Video/HLSVideoEngine.swift"), encoding: .utf8)
        let build = try #require(source.range(of: "let segmentCache = SegmentCache("))
        let after = source[build.upperBound...].prefix(2000)
        #expect(after.contains("storeDiskLink.value?.refresh()"), "the resident-set callback no longer refreshes the allowance")
        #expect(after.contains("SourceByteStoreDiskLink(store: byteStore, cache: segmentCache"))
        #expect(after.contains("storeDiskLink.value?.diskBytes"), "the retention claim no longer counts the store's disk bytes")
    }
}
