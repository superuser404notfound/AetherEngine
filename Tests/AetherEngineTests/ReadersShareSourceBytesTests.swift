import Testing
import Foundation
@_spi(Diagnostics) @testable import AetherEngine

/// Shared source bytes: `AVIOReader`s that share a session's `SourceByteStore` against a
/// loopback origin that records every body it serves. Each byte should cross the origin once,
/// whichever reader asked first.
@Suite("Readers share source bytes", .offCooperativePool, .timeLimit(.minutes(3)))
struct ReadersShareSourceBytesTests {
    static let mb = 1024 * 1024

    static func blob(_ size: Int, seed: UInt8 = 0) -> Data {
        PatternBytes.data(count: size, multiplier: 31, shift: 11, seed: seed)
    }

    static func reader(_ origin: KeepAliveRangeOrigin, label: String, store: SourceByteStore?,
                       priority: SourceByteStore.Priority = .side) -> AVIOReader {
        AVIOReader(url: URL(string: "http://127.0.0.1:\(origin.port)/movie.mkv")!, label: label,
                   sourceByteStore: store, storePriority: priority)
    }

    /// Reads `count` bytes at `offset` and returns them.
    static func read(_ reader: AVIOReader, at offset: Int64, count: Int) -> Data {
        _ = reader.seek(offset: offset, whence: SEEK_SET)
        var out = Data(capacity: count)
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 256 * 1024)
        defer { buf.deallocate() }
        while out.count < count {
            let n = reader.read(into: buf, size: Int32(min(256 * 1024, count - out.count)))
            if n <= 0 { break }
            out.append(buf, count: Int(n))
        }
        return out
    }

    /// Bodies that started at or below `offset` and are not the open's tail probe.
    static func dataRequests(_ origin: KeepAliveRangeOrigin, size: Int) -> [KeepAliveRangeOrigin.ServedRange] {
        origin.servedRanges.filter { $0.start < size - 1 * mb }
    }

    @Test("only the pump's profiles rank as the playback reader in the store, whatever their label")
    func storePriorityIsSetWhereProfilesAreBuilt() {
        for profile in [DemuxerOpenProfile.playback, .livePlayback, .restartReopen] {
            #expect(profile.sourceStorePriority == .playback, "\(profile.readerLabel)")
        }
        let sides: [DemuxerOpenProfile] = [
            .attachmentSideReader, .stillExtraction, .iFrameSideDemuxer,
            .subtitleSideDemuxer(callerProbesize: nil, callerMaxAnalyzeDuration: nil),
            .subtitleSideDemuxer(callerProbesize: nil, callerMaxAnalyzeDuration: nil).asSideReader(label: "prefetch"),
            .atmosConfirmationDemuxer(callerProbesize: nil, callerMaxAnalyzeDuration: nil),
            .dolbyVisionRecordAuditDemuxer(callerProbesize: nil, callerMaxAnalyzeDuration: nil),
        ]
        for profile in sides { #expect(profile.sourceStorePriority == .side, "\(profile.readerLabel)") }
        // A side reader named like the pump is still a side reader: the label is only for the log.
        #expect(DemuxerOpenProfile.playback.asSideReader(label: "pump").sourceStorePriority == .side)
        #expect(AVIOReader(url: URL(string: "http://127.0.0.1:9/a.mkv")!, label: "pump").storePriority == .side)
    }

    @Test("a reopened reader reads the head and the delivered range from the store, not the origin")
    func reopenReadsFromTheStore() async throws {
        let size = 24 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }

        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        try pump.open()
        #expect(Self.read(pump, at: 0, count: 8 * Self.mb) == data.prefix(8 * Self.mb))
        // The reader hands bytes on before the store has them, and a close there drops the last few KB (AE#1325).
        try await waitFor { store.status.residentBytes >= Int64(8 * Self.mb) }
        pump.markClosed(); pump.close()

        let reopen = Self.reader(origin, label: "pump", store: store, priority: .playback)
        defer { reopen.markClosed(); reopen.close() }
        try reopen.open()
        #expect(Self.read(reopen, at: 0, count: 8 * Self.mb) == data.prefix(8 * Self.mb))
        #expect(origin.servedBytes(in: 0..<(8 * Self.mb)) == 8 * Self.mb,
                "the reopen asked the origin again for delivered bytes: \(origin.servedRanges)")
        #expect(reopen.storeFedBytes >= Int64(8 * Self.mb))
    }

    @Test("a side reader opened while the pump's connection is on the wire follows it: one request for the range")
    func sideReaderFollowsThePumpsConnection() throws {
        let size = 24 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        origin.holdBodies(after: Self.mb)

        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()                     // 1 MiB arrived, the rest of the range is held on the wire
        let side = Self.reader(origin, label: "subs", store: store)
        defer { side.markClosed(); side.close() }
        try side.open()                     // reads the 1 MiB from the store, then follows the pump
        origin.releaseBodies()

        let sideRead = OwnThreadResult<Data> { Self.read(side, at: 0, count: 6 * Self.mb) }
        #expect(Self.read(pump, at: 0, count: 6 * Self.mb) == data.prefix(6 * Self.mb))
        #expect(sideRead.value() == data.prefix(6 * Self.mb))
        #expect(Self.dataRequests(origin, size: size).filter { $0.start == 0 }.count == 1,
                "the side reader asked the origin for a range the pump was bringing: \(origin.servedRanges)")
        #expect(origin.servedBytes(in: 0..<(6 * Self.mb)) == 6 * Self.mb)
    }

    @Test("the pump reaching bytes a side reader fetched reads them from the store and fetches only the rest")
    func pumpReadsWhatTheSideReaderFetched() throws {
        let size = 32 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }

        let side = Self.reader(origin, label: "subs", store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        #expect(Self.read(side, at: 0, count: 12 * Self.mb) == data.prefix(12 * Self.mb))

        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()
        #expect(Self.read(pump, at: 0, count: 20 * Self.mb) == data.prefix(20 * Self.mb))
        #expect(origin.servedBytes(in: 0..<(12 * Self.mb)) == 12 * Self.mb,
                "the pump downloaded bytes the side reader had already brought: \(origin.servedRanges)")
        // And the side reader, behind the pump now, reads on without the origin.
        #expect(Self.read(side, at: Int64(12 * Self.mb), count: 6 * Self.mb) == data.subdata(in: (12 * Self.mb)..<(18 * Self.mb)))
        #expect(origin.servedBytes(in: 0..<(18 * Self.mb)) <= 18 * Self.mb + Int(SourceByteStore.skipRunBytes))
    }

    @Test("a reader asking for bytes another reader's connection has claimed but not brought yet waits for them: one request")
    func claimedRangeIsFetchedOnce() throws {
        let size = 16 * Self.mb
        let data = Self.blob(size)
        // A declared type, so the transport hands over the first body bytes without sniffing.
        let origin = try #require(KeepAliveRangeOrigin(data: data, contentType: "video/x-matroska"))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        origin.holdBodies(after: 64 * 1024)

        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()                         // 64 KiB in; the pump's range runs to the end of the file
        let side = Self.reader(origin, label: "subs", store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        // 4 MiB is inside the pump's claim and not here yet: the side reader follows instead of asking.
        let sideRead = OwnThreadResult<Data> { Self.read(side, at: Int64(4 * Self.mb), count: Self.mb) }
        origin.releaseBodies()
        #expect(sideRead.value() == data.subdata(in: (4 * Self.mb)..<(5 * Self.mb)))
        #expect(origin.servedBytes(in: (4 * Self.mb)..<(5 * Self.mb)) == Self.mb,
                "the claimed range was fetched twice: \(origin.servedRanges)")
        #expect(Self.dataRequests(origin, size: size).count == 1, "\(origin.servedRanges)")
    }

    @Test("a side reader following the pump's connection reads shared bytes; with the pump gone, or without a store, it does not")
    func nextReadIsSharedFollowsTheStore() throws {
        let size = 24 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        origin.holdBodies(after: Self.mb)
        defer { origin.releaseBodies() }

        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()                     // 1 MiB arrived, the rest of the range is held on the wire
        let side = Self.reader(origin, label: "subs", store: store)
        defer { side.markClosed(); side.close() }
        try side.open()                     // reads the 1 MiB from the store, then follows the pump
        #expect(Self.read(side, at: 0, count: 512 * 1024) == data.prefix(512 * 1024))
        #expect(side.nextReadIsShared, "a side reader following the pump's connection costs the link nothing")
        // Whether the pump's claim reaches 20 MiB depends on its measured rate, so it is asked only once
        // the pump is gone: then nothing brings bytes nothing holds.
        pump.markClosed(); pump.close()
        _ = side.seek(offset: Int64(20 * Self.mb), whence: SEEK_SET)
        #expect(!side.nextReadIsShared, "with the pump gone nobody brings bytes nothing holds: the next read takes the link")

        let plain = Self.reader(origin, label: "subs", store: nil)
        defer { plain.markClosed(); plain.close() }
        #expect(!plain.nextReadIsShared, "without a store every read takes the link")
    }

    @Test("a waiting side reader's request leaves the link and the next read asks again from its frontier; without a store nothing changes")
    func parkedSideReaderReconnectsAtItsFrontier() throws {
        func run(store: SourceByteStore?) throws -> (requests: [KeepAliveRangeOrigin.ServedRange], intact: Bool) {
            let size = 24 * Self.mb
            let data = Self.blob(size)
            let origin = try #require(KeepAliveRangeOrigin(data: data))
            defer { origin.stop() }
            origin.holdBodies(after: Self.mb)
            let side = Self.reader(origin, label: "subs", store: store)
            defer { side.markClosed(); side.close() }
            try side.open()                 // 1 MiB arrived, the rest of the range is held on the wire
            side.parkForLinkYield()
            origin.releaseBodies()
            let intact = Self.read(side, at: 0, count: 4 * Self.mb) == data.prefix(4 * Self.mb)
            return (Self.dataRequests(origin, size: size), intact)
        }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        let parked = try run(store: store)
        #expect(parked.intact)
        #expect(parked.requests.count == 2, "the parked request ended and the read asked again: \(parked.requests)")
        #expect((parked.requests.last?.start ?? 0) > 0, "from the frontier, not from the start: \(parked.requests)")

        let plain = try run(store: nil)
        #expect(plain.intact)
        #expect(plain.requests.count == 1, "without a store the wait leaves the connection alone: \(plain.requests)")
    }

    // MARK: - The random-access (chunk) path

    static func chunkReader(_ origin: KeepAliveRangeOrigin, store: SourceByteStore?) -> AVIOReader {
        AVIOReader(url: URL(string: "http://127.0.0.1:\(origin.port)/movie.mkv")!, label: "iframe",
                   chunkSize: 1 * mb, prefetchEnabled: false, sourceByteStore: store)
    }

    @Test("a random-access reader reads what the session holds from the store: no size probe, no request")
    func chunkReaderReadsResidentBytesFromTheStore() throws {
        let size = 24 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        try pump.open()
        #expect(Self.read(pump, at: 0, count: 8 * Self.mb) == data.prefix(8 * Self.mb))
        pump.markClosed(); pump.close()
        // The pump's tail probe can reach the origin late; "no second tail request" is its own test.
        let before = Self.dataRequests(origin, size: size).count

        let still = Self.chunkReader(origin, store: store)
        defer { still.markClosed(); still.close() }
        try still.open()
        #expect(Self.read(still, at: 2 * Int64(Self.mb), count: 3 * Self.mb) == data[(2 * Self.mb)..<(5 * Self.mb)])
        #expect(Self.dataRequests(origin, size: size).count == before,
                "the open and the reads went to the origin: \(origin.servedRanges)")
    }

    @Test("a random-access reader writes what it fetches into the store, and stops a fetch where held bytes begin")
    func chunkReaderWritesAndTrimsAtResidentBytes() throws {
        let size = 24 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        // No pump: a persistent connection runs ahead by however much the machine lets it, so the
        // store holds exactly the chunks this reader fetched (the head at the open, then the one below).
        let still = Self.chunkReader(origin, store: store)
        defer { still.markClosed(); still.close() }
        try still.open()
        let far = 16 * Self.mb
        #expect(Self.read(still, at: Int64(far), count: Self.mb) == data[far..<(far + Self.mb)])
        #expect(store.residentRun(from: Int64(far)) >= Int64(Self.mb), "the fetched chunk is in the store")

        // A fetch that starts half a chunk before held bytes asks only for the half the store lacks.
        let start = far - Self.mb / 2
        let count = origin.servedRanges.count
        #expect(Self.read(still, at: Int64(start), count: Self.mb) == data[start..<(start + Self.mb)])
        let asked = origin.servedRanges.dropFirst(count)
        #expect(asked.count == 1 && asked.first?.start == start
                && (asked.first?.requestedEnd ?? .max) < far, "asked: \(asked)")
    }

    @Test("a random-access reader without a store asks the origin as before")
    func chunkReaderWithoutAStoreFetches() throws {
        let size = 8 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let still = Self.chunkReader(origin, store: nil)
        defer { still.markClosed(); still.close() }
        try still.open()
        let before = origin.servedRanges.count
        #expect(Self.read(still, at: 2 * Int64(Self.mb), count: Self.mb) == data[(2 * Self.mb)..<(3 * Self.mb)])
        #expect(origin.servedRanges.count > before)
    }

    @Test("a restart inside delivered bytes fetches none of them")
    func restartInsideDeliveredBytesFetchesNothing() async throws {
        let size = 32 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()
        #expect(Self.read(pump, at: 0, count: 14 * Self.mb) == data.prefix(14 * Self.mb))
        // The origin counts a chunk after sending it, so the reader can have the last one before the count does (AE#1325).
        try await waitFor { origin.servedBytes(in: 0..<(14 * Self.mb)) >= 14 * Self.mb }
        let servedBefore = origin.servedBytes(in: 0..<(14 * Self.mb))
        // Back to a "keyframe" well below the window, as a producer restart re-anchors.
        #expect(Self.read(pump, at: Int64(3 * Self.mb), count: 11 * Self.mb) == data.subdata(in: (3 * Self.mb)..<(14 * Self.mb)))
        #expect(origin.servedBytes(in: 0..<(14 * Self.mb)) == servedBefore,
                "the restart refetched delivered bytes: \(origin.servedRanges)")
        #expect(servedBefore == 14 * Self.mb)
    }

    @Test("a reader's open takes the tail another reader fetched from the store: no second tail request")
    func openTakesTheTailFromTheStore() async throws {
        let size = 24 * Self.mb
        let tail = AVIOReader.tailPrefetchBytes
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        func tailRequests() -> Int { origin.servedRanges.filter { $0.start >= size - tail }.count }

        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()
        // The pump's open sends the tail prefetch beside its data connection and writes the answer.
        try await waitFor { store.residentRun(from: Int64(size - tail)) >= Int64(tail) }
        #expect(tailRequests() == 1)

        let side = Self.reader(origin, label: "subs", store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        #expect(Self.read(side, at: Int64(size - tail), count: tail) == data.suffix(tail))
        #expect(tailRequests() == 1, "the second open asked the origin for the tail again: \(origin.servedRanges)")
    }

    @Test("an origin whose file changed disables the store, and readers go on with network bytes")
    func changedSourceDisablesTheStore() async throws {
        let size = 24 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        let log = EngineLogCapture()
        defer { log.end() }

        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()
        #expect(Self.read(pump, at: 0, count: 2 * Self.mb) == data.prefix(2 * Self.mb))
        let changed = Self.blob(size + 4096, seed: 0x5A)
        origin.replaceData(changed)
        // Far ahead: a new response, which carries the new length.
        _ = Self.read(pump, at: Int64(20 * Self.mb), count: Self.mb)
        try await waitFor { !store.isEnabled }
        #expect(log.lines.contains { $0.contains("[SourceByteStore] validators changed (length)") })
        let side = Self.reader(origin, label: "subs", store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        #expect(Self.read(side, at: 0, count: 2 * Self.mb) == changed.prefix(2 * Self.mb))
    }

    @Test("markClosed releases an active claim before close() runs")
    func markClosedReleasesClaim() async throws {
        let size = 16 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        origin.holdBodies(after: 64 * 1024)
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }

        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        defer { pump.close() }
        try pump.open()
        try await waitFor { store.status.claims == 1 }

        pump.markClosed()
        #expect(!store.playbackWillReach(Int64(2 * Self.mb)))
        #expect(store.status.claims == 0, "markClosed left a dead reader's claim active until close()")
        origin.releaseBodies()
    }

    @Test("a store feed is not cut off by boundedInitialFetch and logs no range-end over-delivery")
    func storeFeedIgnoresBoundedRangeEnd() throws {
        let size = 8 * Self.mb
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }

        let pump = Self.reader(origin, label: "pump", store: store, priority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()
        #expect(Self.read(pump, at: 0, count: size) == data)
        // The pump's tail probe can reach the origin late; "no second tail request" is its own test.
        let requests = Self.dataRequests(origin, size: size).count

        let log = EngineLogCapture()
        defer { log.end() }
        let side = AVIOReader(
            url: URL(string: "http://127.0.0.1:\(origin.port)/clip.mkv")!,
            label: "subs", boundedInitialFetch: Int64(2 * Self.mb), sourceByteStore: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        #expect(Self.read(side, at: 0, count: 6 * Self.mb) == data.prefix(6 * Self.mb))
        #expect(Self.dataRequests(origin, size: size).count == requests, "\(origin.servedRanges)")
        #expect(!log.lines.contains { $0.contains("audit DMX-1") }, "a store feed must not trip the HTTP range-end check")
    }

    @Test("adopting a prewarmed source seeds the store so side readers reuse head and tail without fetching")
    func prewarmSeedsTheStore() throws {
        let size = 8 * Self.mb
        let headLen = 512 * 1024
        let tailLen = 64 * 1024
        let data = Self.blob(size)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let url = URL(string: "http://127.0.0.1:\(origin.port)/prewarmed.mkv")!
        let warm = PrewarmedSource(
            head: ResidentSpan(start: 0, data: data.prefix(headLen)),
            tail: ResidentSpan(start: Int64(size - tailLen), data: data.suffix(tailLen)),
            contentLength: Int64(size),
            requestHeaders: [:],
            resolvedURL: nil)
        _ = SourcePrewarmStore.shared.store(warm, for: url)
        defer { _ = SourcePrewarmStore.shared.take(for: url) }

        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        store.forbidSideFetches()

        let pump = AVIOReader(url: url, label: "pump", sourceByteStore: store, storePriority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()
        #expect(store.residentRun(from: 0) >= Int64(headLen))
        #expect(store.residentRun(from: Int64(size - tailLen)) >= Int64(tailLen))

        // On a one-request origin, a side reader can open immediately using the prewarmed head and
        // read both head and tail with zero origin requests. The pump's own continuation GET may
        // land at `headLen` asynchronously, but neither reader may fetch byte 0 or the tail.
        let side = AVIOReader(url: url, label: "subs", sourceByteStore: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        #expect(Self.read(side, at: 0, count: headLen) == data.prefix(headLen))
        #expect(Self.read(side, at: Int64(size - tailLen), count: tailLen) == data.suffix(tailLen))
        // The pump's continuation GET starts at `headLen` (or `rangeCheckBytes` earlier for the
        // AE#958 range honesty probe); neither reader may fetch byte 0 or a separate tail request.
        #expect(origin.servedRanges.count <= 1, "unexpected origin requests: \(origin.servedRanges)")
        let continuationStart = headLen - AVIOReader.rangeCheckBytes
        #expect(origin.servedRanges.allSatisfy { $0.start == headLen || $0.start == continuationStart },
                "prewarmed head/tail were refetched: \(origin.servedRanges)")
    }

    @Test("without a store the origin sees exactly the requests it saw before the store existed")
    func noStoreKeepsTodaysRequestPattern() throws {
        // A file inside one window, read front to back: the one shape whose requests do not depend on
        // timing (a return below the window takes the detour or a reconnect depending on measured
        // throughput, so it is no regression guard).
        let size = 12 * Self.mb
        let data = Self.blob(size)
        func run(store: SourceByteStore?) throws -> [String] {
            let origin = try #require(KeepAliveRangeOrigin(data: data))
            defer { origin.stop() }
            let reader = Self.reader(origin, label: "pump", store: store, priority: .playback)
            try reader.open()
            reader.markOpenPhaseFinished()
            #expect(Self.read(reader, at: 0, count: size) == data)
            reader.markClosed(); reader.close()
            return origin.servedRanges.map { "\($0.start)-\($0.requestedEnd)" }.sorted()
        }
        // Recorded against the reader before the store existed (upstream 66aaed03 plus the per-label
        // byte counter): the ranged open and the open's tail probe.
        let today = ["0-12582911", "12517376-12582911"]
        #expect(try run(store: nil) == today)
        // One reader alone asks for nothing more with a store.
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        #expect(try run(store: store) == today)
    }
}

/// Runs a blocking closure on its own thread and hands back its result.
final class OwnThreadResult<T: Sendable>: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var result: T?
    init(_ work: @escaping @Sendable () -> T) {
        Thread.detachNewThread { [self] in
            result = work()
            done.signal()
        }
    }
    func value() -> T {
        done.wait()
        done.signal()
        return result!
    }
}
