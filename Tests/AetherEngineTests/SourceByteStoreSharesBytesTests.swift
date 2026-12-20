import Testing
import Foundation
@testable import AetherEngine

/// Shared source bytes: the session store on its own (no network). Bytes, identity, claims,
/// feeds and the memory budget.
@Suite("Source byte store shares bytes between readers", .offCooperativePool, .timeLimit(.minutes(3)))
struct SourceByteStoreSharesBytesTests {
    let block = Int(SourceByteStore.blockSize)

    /// The synthetic source over `range`.
    static func bytes(_ range: Range<Int64>) -> [UInt8] { PatternBytes.bytes(range, multiplier: 7, shift: 13) }

    static func store(length: Int64, budget: Int? = nil) -> SourceByteStore {
        let s = SourceByteStore(hostDescription: "test", memoryBudgetBytes: budget)
        #expect(s.admitResponse(totalLength: length, etag: nil, lastModified: nil))
        return s
    }

    @discardableResult
    static func fill(_ store: SourceByteStore, _ range: Range<Int64>, claim: SourceByteStore.Claim) -> SourceByteStore.WriteOutcome {
        bytes(range).withUnsafeBytes { store.write($0, at: range.lowerBound, claim: claim) }
    }

    static func fetchClaim(_ store: SourceByteStore, at offset: Int64, end: Int64? = nil, label: String = "pump",
                           priority: SourceByteStore.Priority = .playback,
                           preempt: @escaping @Sendable () -> Void = { @Sendable in }) -> SourceByteStore.Claim? {
        if case .fetch(let claim) = store.plan(at: offset, end: end, label: label, priority: priority, preempt: preempt) {
            return claim
        }
        return nil
    }

    static func read(_ store: SourceByteStore, at offset: Int64, count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        let n = out.withUnsafeMutableBytes { store.read(at: offset, into: $0.baseAddress!, maxLength: count, label: "t") }
        return Array(out.prefix(n))
    }

    @Test("bytes written at any offset read back, across a block boundary and in the short last block")
    func readsBackAcrossBlocks() throws {
        let length = Int64(2 * block + 1000)
        let s = Self.store(length: length)
        let claim = try #require(Self.fetchClaim(s, at: 0))
        Self.fill(s, 4_000_000..<4_300_000, claim: claim)       // straddles block 0 and 1
        Self.fill(s, length - 600..<length, claim: claim)         // the short last block
        #expect(Self.read(s, at: 4_000_000, count: 300_000) == Self.bytes(4_000_000..<4_300_000))
        #expect(Self.read(s, at: length - 600, count: 10_000) == Self.bytes(length - 600..<length))
        #expect(Self.read(s, at: 3_999_999, count: 10).isEmpty)
        #expect(s.residentRun(from: 4_100_000) == 200_000)
        #expect(s.firstHole(from: 4_000_000, limit: length) == 4_300_000)
    }

    @Test("an overlapping write keeps the first copy and fills only the gap")
    func overlappingWritesAreIdempotent() throws {
        let s = Self.store(length: Int64(block))
        let claim = try #require(Self.fetchClaim(s, at: 0))
        Self.fill(s, 100..<200, claim: claim)
        // Different bytes over the held part, real bytes after it.
        let bogus = [UInt8](repeating: 0xEE, count: 100) + Self.bytes(200..<300)
        bogus.withUnsafeBytes { _ = s.write($0, at: 100, claim: claim) }
        #expect(Self.read(s, at: 100, count: 200) == Self.bytes(100..<300))
    }

    @Test("validators: a different length or strong ETag disables the store, a weak ETag and missing ones are tolerated")
    func validatorsFailClosed() throws {
        let s = SourceByteStore(hostDescription: "test")
        #expect(s.admitResponse(totalLength: 1000, etag: "W/\"a\"", lastModified: nil))
        #expect(s.admitResponse(totalLength: 1000, etag: "W/\"b\"", lastModified: nil))   // weak: ignored
        #expect(s.admitResponse(totalLength: 1000, etag: "\"x\"", lastModified: nil))     // joins the set
        #expect(s.admitResponse(totalLength: 1000, etag: nil, lastModified: nil))          // missing: tolerated
        let claim = try #require(Self.fetchClaim(s, at: 0))
        Self.fill(s, 0..<1000, claim: claim)
        #expect(!s.admitResponse(totalLength: 1000, etag: "\"y\"", lastModified: nil))
        #expect(!s.isEnabled)
        #expect(Self.read(s, at: 0, count: 10).isEmpty)
        #expect(s.status.residentBytes == 0)

        let t = Self.store(length: 1000)
        #expect(!t.admitResponse(totalLength: 1001, etag: nil, lastModified: nil))
        #expect(!t.isEnabled)
    }

    @Test("writes from before a purge are dropped")
    func staleEpochWritesAreDropped() throws {
        let s = Self.store(length: Int64(block))
        let claim = try #require(Self.fetchClaim(s, at: 0))
        s.end()
        Self.fill(s, 0..<100, claim: claim)
        #expect(s.status.residentBytes == 0)
    }

    @Test("planning is one step: a second reader of a claimed range follows instead of fetching")
    func claimsAreSingleFlight() throws {
        let s = Self.store(length: Int64(4 * block))
        let first = try #require(Self.fetchClaim(s, at: 0, label: "subs", priority: .side))
        // Another side reader planning at the same offset before any byte arrived.
        guard case .feed = s.plan(at: 0, end: nil, label: "subs2", priority: .side, preempt: {}) else {
            Issue.record("a second side reader opened its own request for a claimed range")
            return
        }
        s.release(first)
        #expect(Self.fetchClaim(s, at: 0, label: "subs2", priority: .side) != nil)
    }

    @Test("the pump never waits on a side reader: it takes the range over and the side reader is told to stop")
    func pumpPreemptsSideClaim() throws {
        let s = Self.store(length: Int64(4 * block))
        let preempted = StoreFeedFlag()
        let onPreempt: @Sendable () -> Void = { preempted.set() }
        let side = try #require(Self.fetchClaim(s, at: 1000, label: "subs", priority: .side, preempt: onPreempt))
        Self.fill(s, 1000..<5000, claim: side)
        let pump = try #require(Self.fetchClaim(s, at: 5000, label: "pump", priority: .playback))
        #expect(preempted.isSet)
        #expect(pump.start == 5000)
        // The side reader now follows the pump.
        guard case .feed = s.plan(at: 5000, end: nil, label: "subs", priority: .side, preempt: {}) else {
            Issue.record("the side reader did not follow the pump")
            return
        }
    }

    @Test("a replacement pump can fetch past a stalled pump without retiring it before open succeeds")
    func replacementPumpIgnoresStalledClaim() throws {
        let store = Self.store(length: Int64(block))
        let retired = StoreFeedFlag()
        let onPreempt: @Sendable () -> Void = { retired.set() }
        let old = try #require(Self.fetchClaim(store, at: 0, preempt: onPreempt))
        Self.fill(store, 0..<100, claim: old)
        #expect(store.wouldFeed(at: 100), "a side reader would follow the old pump")
        let replacement = try #require(Self.fetchClaim(store, at: 100))
        #expect(Self.fill(store, 100..<200, claim: replacement) == .proceed)
        #expect(!retired.isSet)
        #expect(store.status.claims == 2)
        store.release(old)
        #expect(Self.read(store, at: 0, count: 200) == Self.bytes(0..<200))
    }

    @Test("a claim far behind an offset does not cover it: the pump writing ahead leaves a trailing side claim alone")
    func farClaimsDoNotCover() throws {
        let s = Self.store(length: Int64(16 * block))
        let preempted = StoreFeedFlag()
        let onPreempt: @Sendable () -> Void = { preempted.set() }
        // A side reader behind the playhead claims a long range that runs over the pump's.
        let side = try #require(Self.fetchClaim(s, at: 0, end: Int64(12 * block), label: "prefetch",
                                                priority: .side, preempt: onPreempt))
        Self.fill(s, 0..<1000, claim: side)
        // The pump fetches 10 blocks further on, well past the side claim's reach.
        let pumpAt = Int64(10 * block)
        let pump = try #require(Self.fetchClaim(s, at: pumpAt, label: "pump", priority: .playback))
        #expect(Self.fill(s, pumpAt..<(pumpAt + 4096), claim: pump) == .proceed)
        #expect(!preempted.isSet)
        // The side reader keeps fetching its own bytes, and still stops where the pump's begin.
        #expect(Self.fill(s, 1000..<5000, claim: side) == .proceed)
    }

    @Test("wouldFeed answers what plan would, without claiming: resident, brought soon, or not")
    func wouldFeedMirrorsPlan() throws {
        let s = Self.store(length: Int64(16 * block))
        let pump = try #require(Self.fetchClaim(s, at: 0))
        Self.fill(s, 0..<4096, claim: pump)
        #expect(s.wouldFeed(at: 100), "resident")
        #expect(s.wouldFeed(at: 5000), "the pump's connection brings it next")
        #expect(!s.wouldFeed(at: Int64(10 * block)), "far past the pump's reach nobody brings it")
        #expect(s.status.claims == 1, "asking registers nothing")
        s.release(pump)
        #expect(s.wouldFeed(at: 100) && !s.wouldFeed(at: 5000), "a released claim brings nothing")
        s.disable(reason: "test")
        #expect(!s.wouldFeed(at: 100), "a disabled store feeds nobody")
    }

    @Test("a connection stops at a long resident run and at a range an outranking connection brings")
    func writesStopAtResidentRunsAndBetterClaims() throws {
        let length = Int64(8 * block)
        let s = Self.store(length: length)
        let side = try #require(Self.fetchClaim(s, at: 10_000_000, label: "subs", priority: .side))
        Self.fill(s, 10_000_000..<(10_000_000 + SourceByteStore.skipRunBytes), claim: side)
        let pump = try #require(Self.fetchClaim(s, at: 0, end: 10_000_000 + SourceByteStore.skipRunBytes + 1))
        #expect(Self.fill(s, 0..<5_000_000, claim: pump) == .proceed)
        #expect(Self.fill(s, 5_000_000..<10_000_000, claim: pump) == .stop)    // the side reader's run follows

        // A side connection that runs into the pump's claim stops and lets the pump bring it.
        let t = Self.store(length: length)
        let pump2 = try #require(Self.fetchClaim(t, at: 2_000_000))
        let side2 = try #require(Self.fetchClaim(t, at: 0, end: 4_000_000, label: "subs", priority: .side))
        #expect(Self.fill(t, 0..<2_000_000, claim: side2) == .stop)
        t.release(pump2)
    }

    @Test("a feed hands over resident bytes at once, then bytes as a claim brings them, then ends")
    func feedFollowsAClaim() throws {
        let s = Self.store(length: Int64(block))
        let pump = try #require(Self.fetchClaim(s, at: 0))
        Self.fill(s, 0..<1000, claim: pump)
        let got = TestBytes()
        let ended = StoreFeedFlag()
        let feed = s.subscribe(at: 0, label: "subs", followsClaims: true,
                               deliver: { data, offset in got.append(data, at: offset); return true },
                               ended: { ended.set() })
        #expect(feed != nil)
        #expect(got.value == Self.bytes(0..<1000))
        #expect(!ended.isSet)                        // the pump's claim covers the next byte
        Self.fill(s, 1000..<3000, claim: pump)
        s.waitForFeedsForTesting()
        #expect(got.value == Self.bytes(0..<3000))
        s.release(pump)
        s.waitForFeedsForTesting()
        #expect(ended.isSet)                         // nothing brings byte 3000 any more
    }

    @Test("a feed that does not follow claims ends at the first missing byte, and end() ends every feed")
    func feedEnds() throws {
        let s = Self.store(length: Int64(block))
        let pump = try #require(Self.fetchClaim(s, at: 0))
        Self.fill(s, 0..<10, claim: pump)
        let ended = StoreFeedFlag()
        _ = s.subscribe(at: 0, label: "pump", followsClaims: false, deliver: { _, _ in true }, ended: { ended.set() })
        #expect(ended.isSet)

        let waiting = StoreFeedFlag()
        _ = s.subscribe(at: 10, label: "subs", followsClaims: true, deliver: { _, _ in true }, ended: { waiting.set() })
        #expect(!waiting.isSet)
        s.end()
        #expect(waiting.isSet)
        #expect(s.status.allocatedBytes == 0)
    }

    @Test("playback takes over every overlapping side claim, not only the nearest one")
    func playbackPreemptsAllOverlappingSideClaims() throws {
        let s = Self.store(length: Int64(4 * block))
        let preemptedA = StoreFeedFlag()
        let preemptedB = StoreFeedFlag()
        let claimA = s.claimForFetch(at: 0, end: Int64(block), label: "subs-a", priority: .side,
                                     preempt: { preemptedA.set() })
        let claimB = s.claimForFetch(at: 0, end: Int64(block), label: "subs-b", priority: .side,
                                     preempt: { preemptedB.set() })
        _ = try #require(claimA)
        _ = try #require(claimB)
        guard case .fetch(let pump) = s.plan(at: 1024, end: Int64(block), label: "pump", priority: .playback, preempt: {}) else {
            Issue.record("expected playback fetch")
            return
        }
        defer { s.release(pump) }
        #expect(preemptedA.isSet && preemptedB.isSet)
        #expect(s.status.claims == 1)
    }

    @Test("one-request store-only check registers no claim and playback jump wakes waiting feeds")
    func storeOnlyCheckAndPlaybackJumpWake() async throws {
        let b = Int64(block)
        let s = Self.store(length: 10 * b)
        s.playbackAbsenceGraceSeconds = 0.1
        s.forbidSideFetches()
        let pumpID = s.registerReader(priority: .playback)
        s.noteReadPosition(pumpID, offset: 0)

        #expect(s.storeOnlyReach(at: 2 * b) == .coming)
        #expect(s.status.claims == 0, "checking store-only reach must not register a phantom claim")

        let ended = StoreFeedFlag()
        let feed = s.subscribe(at: 2 * b, label: "subs", followsClaims: true, waitsForPlayback: true,
                               deliver: { _, _ in true }, ended: { ended.set() })
        #expect(feed != nil)
        #expect(!ended.isSet)

        // Pump jumps past 2 * b without writing (e.g. reading resident bytes after a forward seek):
        // the waiting side feed wakes and, after the absence grace, ends rather than hanging.
        s.noteReadPosition(pumpID, offset: 5 * b)
        try await waitFor { ended.isSet }
        #expect(s.storeOnlyReach(at: 2 * b) == .absent)
    }

    @Test("a reader still opening waits only a bounded distance ahead of the playback reader")
    func openWaitIsBounded() {
        let b = Int64(block)
        let s = Self.store(length: 20 * b)
        s.forbidSideFetches()
        let pumpID = s.registerReader(priority: .playback)
        s.noteReadPosition(pumpID, offset: b)
        let limit = SourceByteStore.openWaitAheadBytes
        #expect(s.storeOnlyReach(at: b + limit, maxAhead: limit) == .coming)
        #expect(s.storeOnlyReach(at: b + limit + 1, maxAhead: limit) == .never)
        #expect(s.storeOnlyReach(at: b + limit + 1) == .coming, "after the open, however far")
        #expect(s.storeOnlyReach(at: 20 * b) == .never, "past the end")
        s.unregisterReader(pumpID)
        #expect(s.storeOnlyReach(at: 2 * b) == .absent)
    }

    @Test("a fast claim ahead of the reader does not lift the open bound")
    func openBoundHoldsUnderAFastClaim() async throws {
        let b = Int64(block)
        let s = Self.store(length: 40 * b)
        s.forbidSideFetches()
        let pump = s.registerReader(priority: .playback)
        let made = s.claimForFetch(at: 0, end: nil, label: "pump", priority: .playback, preempt: {})
        let claim = try #require(made)
        defer { s.release(claim) }
        // Two writes 10 ms apart give the claim a rate of hundreds of MB/s, so it reaches far.
        Self.bytes(0..<b).withUnsafeBytes { _ = s.write($0, at: 0, claim: claim) }
        try await Task.sleep(for: .milliseconds(10))
        Self.bytes(b..<(2 * b)).withUnsafeBytes { _ = s.write($0, at: b, claim: claim) }
        s.noteReadPosition(pump, offset: 2 * b)
        // Just past the bound: the claim covers it at any rate above about 3.5 MB/s, so the two writes
        // may sit more than a second apart on a slow runner and the claim still reaches it.
        let past = 2 * b + SourceByteStore.openWaitAheadBytes + 1024 * 1024
        #expect(s.storeOnlyReach(at: past) == .coming, "the claim brings it")
        #expect(s.storeOnlyReach(at: past, maxAhead: SourceByteStore.openWaitAheadBytes) == .never,
                "a reader still opening must not wait past the bound because the claim is fast")
    }

    @Test("a feed that reaches the end of the source releases its subscription")
    func feedReachesEOF() {
        let store = Self.store(length: 10)
        Self.bytes(0..<10).withUnsafeBytes { _ = store.write($0, at: 0, claim: nil) }
        let ended = StoreFeedFlag()
        _ = store.subscribe(at: 0, label: "subs", followsClaims: true,
                            deliver: { _, _ in true }, ended: { ended.set() })
        #expect(ended.isSet)
        #expect(store.status.feeds == 0)
    }

    @Test("a short move past a missing byte also wakes a store-only reader")
    func shortMovePastHole() async throws {
        let store = Self.store(length: 100)
        store.playbackAbsenceGraceSeconds = 0.05
        store.forbidSideFetches()
        let pump = store.registerReader(priority: .playback)
        let ended = StoreFeedFlag()
        _ = store.subscribe(at: 20, label: "subs", followsClaims: true, waitsForPlayback: true,
                            deliver: { _, _ in true }, ended: { ended.set() })
        store.noteReadPosition(pump, offset: 20)
        store.waitForFeedsForTesting()
        #expect(!ended.isSet)
        store.noteReadPosition(pump, offset: 21)
        // It ends after the absence grace, which a restart of the playback reader may need.
        try await waitFor { ended.isSet }
    }

    @Test("admitResponse trims whitespace and ignores empty validators")
    func validatorWhitespaceAndEmpty() {
        let s = SourceByteStore(hostDescription: "test")
        #expect(s.admitResponse(totalLength: 4096, etag: "  \"abc\"  ", lastModified: "   "))
        #expect(s.admitResponse(totalLength: 4096, etag: "\"abc\"", lastModified: "Mon, 01 Jan 2026 00:00:00 GMT"))
        #expect(s.admitResponse(totalLength: 4096, etag: " ", lastModified: " Mon, 01 Jan 2026 00:00:00 GMT "))
        #expect(s.isEnabled)
    }

    @Test("memory stays inside the budget: passed blocks go first, then the furthest ahead, the pump and the head last")
    func evictionKeepsTheBudgetAndThePump() throws {
        let b = Int64(block)
        let s = Self.store(length: 40 * b, budget: 3 * block)
        let pumpID = s.registerReader(priority: .playback)
        let sideID = s.registerReader(priority: .side)
        let claim = try #require(Self.fetchClaim(s, at: 0))
        Self.fill(s, 0..<b, claim: claim)                        // the head
        Self.fill(s, 10 * b..<12 * b, claim: claim)              // blocks 10 and 11
        s.noteReadPosition(pumpID, offset: 30 * b)
        s.noteReadPosition(sideID, offset: 11 * b)               // block 10 is behind every reader
        Self.fill(s, 30 * b..<31 * b, claim: claim)              // the pump's block takes block 10's place
        #expect(s.residentRun(from: 0) == b)
        #expect(s.residentRun(from: 10 * b) == 0)
        #expect(s.residentRun(from: 11 * b) == b)
        #expect(s.residentRun(from: 30 * b) == b)
        // Further ahead of the side reader than block 11, so it is the one not kept.
        Self.fill(s, 20 * b..<21 * b, claim: claim)
        #expect(s.residentRun(from: 20 * b) == 0)
        #expect(s.residentRun(from: 11 * b) == b)
        #expect(s.status.peakAllocatedBytes <= 3 * block)
        // The side reader moved on: block 11 is passed now, and gives way.
        s.noteReadPosition(sideID, offset: 19 * b)
        Self.fill(s, 20 * b..<21 * b, claim: claim)
        #expect(s.residentRun(from: 20 * b) == b)
        #expect(s.residentRun(from: 11 * b) == 0)
        #expect(s.residentRun(from: 0) == b)
        #expect(s.status.peakAllocatedBytes <= 3 * block)
    }
}

/// A flag a callback sets, readable from the test.
final class StoreFeedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// Bytes a feed delivered, checked to arrive in order.
final class TestBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var next: Int64 = 0
    func append(_ data: Data, at offset: Int64) {
        lock.withLock {
            precondition(offset == next, "feed delivered out of order")
            bytes += data
            next = offset + Int64(data.count)
        }
    }
    var value: [UInt8] { lock.withLock { bytes } }
}
