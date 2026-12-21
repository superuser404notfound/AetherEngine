import Testing
import Foundation
@_spi(Diagnostics) @testable import AetherEngine

/// Shared source bytes: on an origin that takes one request by contract
/// (`heldSourceConnection`, `sequentialOrigin`) the playback reader's request writes into the
/// session's store, and side readers read only from it. A side reader waits for bytes the playback
/// reader will bring and gives up on any other; it never asks the origin.
@Suite("Side readers read only the store on one-request origins", .offCooperativePool, .timeLimit(.minutes(3)))
struct SideReadersReadOnlyTheStoreOnOneRequestOriginsTests {
    static let mb = 1024 * 1024

    static func url(_ origin: KeepAliveRangeOrigin) -> URL {
        URL(string: "http://127.0.0.1:\(origin.port)/movie.mkv")!
    }

    static func side(_ origin: KeepAliveRangeOrigin, store: SourceByteStore) -> AVIOReader {
        AVIOReader(url: url(origin), label: "subs", sourceByteStore: store)
    }

    /// A store that knows the source's length and holds its first `head` bytes, with a playback reader
    /// registered at `pumpAt`: what the session's one request has brought so far.
    static func store(_ data: Data, head: Int, pumpAt: Int64) -> (SourceByteStore, UInt64) {
        let store = SourceByteStore(hostDescription: "test")
        store.playbackAbsenceGraceSeconds = 0.2
        store.forbidSideFetches()
        #expect(store.admitResponse(totalLength: Int64(data.count), etag: nil, lastModified: nil))
        write(store, data, 0..<head)
        let pump = store.registerReader(priority: .playback)
        store.noteReadPosition(pump, offset: pumpAt)
        return (store, pump)
    }

    static func write(_ store: SourceByteStore, _ data: Data, _ range: Range<Int>) {
        data.subdata(in: range).withUnsafeBytes { _ = store.write($0, at: Int64(range.lowerBound), claim: nil) }
    }

    /// Reads up to `count` bytes at `offset`; returns them and the last read's result.
    static func read(_ reader: AVIOReader, at offset: Int64, count: Int) -> (Data, Int32) {
        _ = reader.seek(offset: offset, whence: SEEK_SET)
        var out = Data(capacity: count)
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 256 * 1024)
        defer { buf.deallocate() }
        var last: Int32 = 0
        while out.count < count {
            last = reader.read(into: buf, size: Int32(min(256 * 1024, count - out.count)))
            if last <= 0 { break }
            out.append(buf, count: Int(last))
        }
        return (out, last)
    }

    // MARK: - The store

    @Test("side fetches stay forbidden while the session lives, also after the store is disabled, and not after it ends")
    func forbiddenWhileTheSessionLives() {
        let store = SourceByteStore(hostDescription: "test")
        #expect(store.sideFetchesAllowed)
        store.forbidSideFetches()
        #expect(!store.sideFetchesAllowed)
        store.disable(reason: "test")
        #expect(!store.sideFetchesAllowed)
        store.end()
        #expect(store.sideFetchesAllowed, "a reader that outlives the session reads the origin again")
    }

    @Test("an end after a failure keeps the ban, so still-mounted side readers do not all ask the origin")
    func failureEndKeepsTheBan() {
        let store = SourceByteStore(hostDescription: "test")
        store.forbidSideFetches()
        store.end(keepsSideFetchBan: true)
        #expect(!store.sideFetchesAllowed)
        store.liftSideFetchBan()
        #expect(store.sideFetchesAllowed, "after the teardown a kept extractor reads the origin again")

        let open = SourceByteStore(hostDescription: "test")
        open.end(keepsSideFetchBan: true)
        #expect(open.sideFetchesAllowed, "a ranged origin never had a ban to keep")
    }

    @Test("a side reader that outlives the session reads the origin as it would without a store")
    func readerAfterTheSessionEnded() throws {
        let data = ReadersShareSourceBytesTests.blob(8 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let (store, _) = Self.store(data, head: Self.mb, pumpAt: Int64(Self.mb))
        store.end()

        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        #expect(Self.read(side, at: Int64(2 * Self.mb), count: Self.mb).0 == data.subdata(in: (2 * Self.mb)..<(3 * Self.mb)))
        #expect(!origin.servedRanges.isEmpty)
    }

    @Test("the playback reader will reach an offset at or after its position inside the source, and no other")
    func playbackWillReach() {
        let data = Data(count: 8 * Self.mb)
        let (store, pump) = Self.store(data, head: 0, pumpAt: Int64(2 * Self.mb))
        defer { store.end() }
        #expect(store.playbackWillReach(Int64(2 * Self.mb)))
        #expect(store.playbackWillReach(Int64(6 * Self.mb)))
        #expect(!store.playbackWillReach(Int64(Self.mb)))
        #expect(!store.playbackWillReach(Int64(8 * Self.mb)))
        store.unregisterReader(pump)
        #expect(!store.playbackWillReach(Int64(6 * Self.mb)))
    }

    // MARK: - A side reader

    @Test("a side reader opens on the store's head and reads it without asking the origin")
    func opensAndReadsFromTheStore() throws {
        let data = ReadersShareSourceBytesTests.blob(16 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let (store, _) = Self.store(data, head: 4 * Self.mb, pumpAt: Int64(4 * Self.mb))
        defer { store.end() }

        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        #expect(Self.read(side, at: 0, count: 3 * Self.mb).0 == data.prefix(3 * Self.mb))
        #expect(origin.servedRanges.isEmpty, "a side reader asked the origin: \(origin.servedRanges)")
    }

    @Test("a side reader ahead of the playback reader waits for its bytes on its one feed and reads them as they are written")
    func waitsForThePlaybackReader() throws {
        let data = ReadersShareSourceBytesTests.blob(16 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let (store, pump) = Self.store(data, head: Self.mb, pumpAt: Int64(Self.mb / 2))
        defer { store.end() }

        let capture = EngineLogCapture()
        defer { capture.end() }
        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        let opened = side.connectionGenerationForTesting
        // The next byte after the head: the open's feed waits there for the playback reader.
        let ahead = OwnThreadResult<Data> { Self.read(side, at: Int64(Self.mb), count: 2 * Self.mb).0 }
        // The playback reader's request brings the stretch up to and past it.
        Self.write(store, data, Self.mb..<(8 * Self.mb))
        store.noteReadPosition(pump, offset: Int64(8 * Self.mb))
        #expect(ahead.value() == data.subdata(in: Self.mb..<(3 * Self.mb)))
        #expect(side.connectionGenerationForTesting == opened,
                "the waiting side reader reconnected instead of waiting on its feed: \(capture.lines.filter { $0.contains("subs") || $0.contains("SourceByteStore") }.joined(separator: "\n"))")
        #expect(origin.servedRanges.isEmpty, "a side reader asked the origin: \(origin.servedRanges)")
    }

    @Test("a side reader waiting on the playback reader reads end of file when the playback reader closes")
    func playbackReaderLeaving() async throws {
        let data = ReadersShareSourceBytesTests.blob(16 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let (store, pump) = Self.store(data, head: Self.mb, pumpAt: Int64(Self.mb / 2))
        defer { store.end() }

        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        let ahead = OwnThreadResult<(Data, Int32)> { Self.read(side, at: Int64(6 * Self.mb), count: Self.mb) }
        try await waitFor { store.status.feeds == 1 }
        store.unregisterReader(pump)
        let (bytes, last) = ahead.value()
        #expect(bytes.isEmpty)
        #expect(last == FFmpegErr.eof)
        #expect(side.storeOnlyGaveUp)
        #expect(origin.servedRanges.isEmpty, "a side reader asked the origin: \(origin.servedRanges)")
    }

    @Test("a side reader behind the playback reader on bytes the store does not hold reads end of file, no request")
    func behindThePlaybackReaderGivesUp() throws {
        let data = ReadersShareSourceBytesTests.blob(16 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let (store, _) = Self.store(data, head: Self.mb, pumpAt: Int64(10 * Self.mb))
        defer { store.end() }

        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        let (bytes, last) = Self.read(side, at: Int64(6 * Self.mb), count: Self.mb)
        #expect(bytes.isEmpty)
        #expect(last == FFmpegErr.eof)
        #expect(origin.servedRanges.isEmpty, "a side reader asked the origin: \(origin.servedRanges)")
        // A seek back onto what the store holds reads again.
        #expect(Self.read(side, at: 0, count: Self.mb / 2).0 == data.prefix(Self.mb / 2))
    }

    @Test("a side reader still opening gives up at once on a read far ahead of the playback reader, end of file")
    func openingReadFarAheadEndsAtOnce() throws {
        let data = ReadersShareSourceBytesTests.blob(48 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let (store, _) = Self.store(data, head: Self.mb, pumpAt: Int64(Self.mb))
        defer { store.end() }

        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        // A container's open seeks to its trailing elements; on a sequential origin the playback
        // reader brings them only after the whole file. The open must not wait for that.
        let (bytes, last) = Self.read(side, at: Int64(44 * Self.mb), count: 64 * 1024)
        #expect(bytes.isEmpty)
        #expect(last == FFmpegErr.eof, "a parse tolerates end of file there, as on a truncated file")
        #expect(store.status.feeds == 0, "the far read waited on a feed")
        #expect(origin.servedRanges.isEmpty, "a side reader asked the origin: \(origin.servedRanges)")
    }

    @Test("after the open, a side reader waits however far ahead of the playback reader it reads")
    func readFarAheadWaitsAfterTheOpen() async throws {
        let data = ReadersShareSourceBytesTests.blob(48 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let (store, pump) = Self.store(data, head: Self.mb, pumpAt: Int64(Self.mb))
        defer { store.end() }

        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        side.markOpenPhaseFinished()
        let ahead = OwnThreadResult<Data> { Self.read(side, at: Int64(44 * Self.mb), count: Self.mb).0 }
        try await waitFor { store.status.feeds == 1 }
        Self.write(store, data, (44 * Self.mb)..<(46 * Self.mb))
        store.noteReadPosition(pump, offset: Int64(46 * Self.mb))
        #expect(ahead.value() == data.subdata(in: (44 * Self.mb)..<(45 * Self.mb)))
        #expect(origin.servedRanges.isEmpty, "a side reader asked the origin: \(origin.servedRanges)")
    }

    @Test("after the open, a side reader that gives up reports an I/O error, not end of file")
    func giveUpAfterTheOpenIsAnError() throws {
        let data = ReadersShareSourceBytesTests.blob(16 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let (store, _) = Self.store(data, head: Self.mb, pumpAt: Int64(10 * Self.mb))
        defer { store.end() }

        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        side.markOpenPhaseFinished()
        // Behind the playback reader on bytes the store does not hold: the track is not over, so a
        // subtitle reader must not mark it finished (it restarts on an error instead).
        let (bytes, last) = Self.read(side, at: Int64(6 * Self.mb), count: Self.mb)
        #expect(bytes.isEmpty)
        #expect(last == FFmpegErr.eio)
        #expect(side.storeOnlyGaveUp)
        #expect(origin.servedRanges.isEmpty, "a side reader asked the origin: \(origin.servedRanges)")
    }

    nonisolated static func holdRestartGap() { Thread.sleep(forTimeInterval: 0.2) }

    @Test("a waiting side reader keeps waiting through a playback reader restart and reads the new reader's bytes")
    func waitsThroughAPlaybackRestart() async throws {
        let data = ReadersShareSourceBytesTests.blob(16 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let (store, oldPump) = Self.store(data, head: Self.mb, pumpAt: Int64(Self.mb / 2))
        store.playbackAbsenceGraceSeconds = 30
        defer { store.end() }

        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        side.markOpenPhaseFinished()
        let opened = side.connectionGenerationForTesting
        // The next byte after the head: the open's feed waits there for the playback reader.
        let ahead = OwnThreadResult<(Data, Int32)> { Self.read(side, at: Int64(Self.mb), count: Self.mb) }
        try await waitFor { store.status.feeds == 1 }
        // The old pump leaves before the new one registers, as a restart does. The gap is held with a
        // thread sleep, not `Task.sleep`: on the one-thread pool the test task resumed so late that the
        // 200 ms gap outlasted the 30 s absence grace and the feed ended (extended CI, 2026-12-21).
        store.unregisterReader(oldPump)
        Self.holdRestartGap()
        let newPump = store.registerReader(priority: .playback)
        store.noteReadPosition(newPump, offset: Int64(Self.mb / 2))
        Self.write(store, data, Self.mb..<(4 * Self.mb))
        store.noteReadPosition(newPump, offset: Int64(4 * Self.mb))
        let (bytes, _) = ahead.value()
        #expect(bytes == data.subdata(in: Self.mb..<(2 * Self.mb)))
        #expect(!side.storeOnlyGaveUp)
        #expect(side.connectionGenerationForTesting == opened,
                "the feed ended in the gap and the reader planned again instead of waiting through it")
        #expect(origin.servedRanges.isEmpty, "a side reader asked the origin: \(origin.servedRanges)")
    }

    @Test("a side reader does not open when the store does not hold the source's head, and asks nothing")
    func noHeadNoOpen() throws {
        let data = ReadersShareSourceBytesTests.blob(8 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        store.forbidSideFetches()

        let side = Self.side(origin, store: store)
        #expect(throws: AVIOReaderError.sideFetchForbidden) { try side.open() }
        #expect(origin.servedRanges.isEmpty, "a side reader asked the origin: \(origin.servedRanges)")
    }

    // MARK: - The one request writes into the store

    @Test("an unranged GET cannot bypass the ban on side requests")
    func noSideStreamingGET() throws {
        let data = Data(count: 1024)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let (store, _) = Self.store(data, head: 512, pumpAt: 512)
        defer { store.end() }
        let side = AVIOReader(url: Self.url(origin), label: "subs", sequentialOnly: true, sourceByteStore: store)
        defer { side.close() }
        #expect(throws: AVIOReaderError.sideFetchForbidden) { try side.open() }
        #expect(origin.servedRanges.isEmpty)
    }

    @Test("the held connection writes what it brings into the store, and a side reader reads it with no request")
    func heldConnectionWrites() throws {
        let data = ReadersShareSourceBytesTests.blob(24 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        store.forbidSideFetches()

        let pump = AVIOReader(url: Self.url(origin), label: "pump", heldConnection: true, sourceByteStore: store, storePriority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()
        #expect(Self.read(pump, at: 0, count: 8 * Self.mb).0 == data.prefix(8 * Self.mb))
        #expect(store.residentRun(from: 0) >= Int64(8 * Self.mb))
        // The pump's tail probe can reach the origin late, so it is left out of the count.
        let requests = ReadersShareSourceBytesTests.dataRequests(origin, size: data.count).count

        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        #expect(Self.read(side, at: Int64(2 * Self.mb), count: 4 * Self.mb).0
                == data.subdata(in: (2 * Self.mb)..<(6 * Self.mb)))
        #expect(ReadersShareSourceBytesTests.dataRequests(origin, size: data.count).count == requests,
                "a side reader asked the origin: \(origin.servedRanges)")
    }

    @Test("a seekable store-only side reader misses immediately without sleeping through chunk retries")
    func seekableStoreOnlyMissesWithoutRetrySleep() throws {
        let data = ReadersShareSourceBytesTests.blob(8 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        store.playbackAbsenceGraceSeconds = 0.05
        defer { store.end() }
        #expect(store.admitResponse(totalLength: Int64(data.count), etag: nil, lastModified: nil))
        data.prefix(Self.mb).withUnsafeBytes { _ = store.write($0, at: 0, claim: nil) }
        store.forbidSideFetches()

        let side = AVIOReader(url: Self.url(origin), label: "iframe", prefetchEnabled: false, sourceByteStore: store)
        defer { side.markClosed(); side.close() }
        try side.open()

        let start = DispatchTime.now()
        let (_, code) = Self.read(side, at: Int64(4 * Self.mb), count: 64 * 1024)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        #expect(code < 0)
        // No playback reader is registered, so the miss waits out the (shortened) absence grace once.
        #expect(elapsedMs < 500, "seekable store-only miss spent \(Int(elapsedMs))ms in retry sleeps")
        #expect(origin.servedRanges.isEmpty)
    }

    @Test("the one GET of a sequential origin writes into the store and forbids side fetches; side readers follow it")
    func sequentialGETWrites() throws {
        let data = ReadersShareSourceBytesTests.blob(24 * Self.mb)
        let origin = try #require(KeepAliveRangeOrigin(data: data))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }

        let pump = AVIOReader(url: Self.url(origin), label: "pump", sequentialOnly: true, sourceByteStore: store, storePriority: .playback)
        defer { pump.markClosed(); pump.close() }
        try pump.open()
        #expect(!store.sideFetchesAllowed, "the reader's one GET did not forbid side fetches")
        #expect(Self.read(pump, at: 0, count: 8 * Self.mb).0 == data.prefix(8 * Self.mb))
        #expect(store.knownLength == Int64(data.count))
        #expect(store.residentRun(from: 0) >= Int64(8 * Self.mb))

        let side = Self.side(origin, store: store)
        defer { side.markClosed(); side.close() }
        try side.open()
        #expect(Self.read(side, at: Int64(Self.mb), count: 4 * Self.mb).0
                == data.subdata(in: Self.mb..<(5 * Self.mb)))
        #expect(origin.servedRanges.count == 1, "more than the one GET reached the origin: \(origin.servedRanges)")
    }
}
