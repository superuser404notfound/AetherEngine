import Testing
import Foundation
@testable import AetherEngine

extension PrewarmStoreSuites {
    /// A warm that also holds the bytes a resumed load reads first.
    @Suite("Source prewarm at the start position", .serialized, .timeLimit(.minutes(3)))
    struct SourcePrewarmStartTests {

        /// `OneSecondGOPFixture` (fast-start, a keyframe every second for 12 s) with padding at the
        /// front of its `mdat`, so the media lies far behind a warm head, as in a real film.
        private static let gap = 2 * 1024 * 1024

        private static func film() throws -> Data {
            var data = OneSecondGOPFixture.data
            let mdat = try #require(data.range(of: Data("mdat".utf8))).lowerBound - 4
            let stco = try #require(data.range(of: Data("stco".utf8))).lowerBound + 12
            let offset = data[stco..<stco + 4].reduce(0) { $0 << 8 | Int($1) } + gap
            data.replaceSubrange(stco..<stco + 4, with: withUnsafeBytes(of: UInt32(offset).bigEndian) { Data($0) })
            let size = data[mdat..<mdat + 4].reduce(0) { $0 << 8 | Int($1) } + gap
            data.replaceSubrange(mdat..<mdat + 4, with: withUnsafeBytes(of: UInt32(size).bigEndian) { Data($0) })
            data.insert(contentsOf: Data(count: gap), at: mdat + 8)
            return data
        }

        private static let headBytes = 64 * 1024

        private func locate(_ position: Double, cut: Double?, film: Data) -> SourcePrewarmStartPoint.Point? {
            SourcePrewarmStartPoint.locate(head: film.prefix(Self.headBytes), tail: nil, total: Int64(film.count),
                                           startPosition: position, vodSegmentDuration: cut)
        }

        @Test("the position is looked up in the plan the session will make")
        func locatesThePlannedSegment() throws {
            let film = try Self.film()
            let standard = try #require(locate(6.5, cut: nil, film: film))
            #expect(standard.positions == 4..<8)
            let short = try #require(locate(6.5, cut: 1, film: film))
            #expect(short.positions == 6..<7)
            #expect(short.offset >= standard.offset)
            #expect(standard.offset > Int64(Self.headBytes))
        }

        @Test("the first segment needs no span of its own")
        func firstSegmentIsTheHead() throws {
            let film = try Self.film()
            #expect(locate(2, cut: nil, film: film) == nil)
            #expect(locate(0, cut: nil, film: film) == nil)
        }

        @Test("a head without an index names no position")
        func noIndexNoPoint() {
            let transport = Data(repeating: 0x47, count: Self.headBytes)
            #expect(SourcePrewarmStartPoint.locate(head: transport, tail: nil, total: 1 << 30,
                                                   startPosition: 600, vodSegmentDuration: nil) == nil)
            let film = OneSecondGOPFixture.data.prefix(200)
            #expect(SourcePrewarmStartPoint.locate(head: film, tail: nil, total: 1 << 30,
                                                   startPosition: 600, vodSegmentDuration: nil) == nil)
        }

        @Test("a warm with a start position fetches there and says so")
        func warmFetchesTheStart() async throws {
            SourcePrewarmStore.shared.clear()
            let film = try Self.film()
            let origin = try #require(RangeFilesOrigin())
            defer { origin.stop() }
            origin.serve("/film.mp4", film, contentType: "video/mp4")
            let url = try #require(URL(string: origin.baseURL + "/film.mp4"))

            let report = await SourcePrewarmFetcher.warm(url: url, extraHeaders: [:], byteBudget: Self.headBytes,
                                                         startPosition: 6.5, into: .shared)
            #expect(report.startPositionBytes == Self.headBytes)
            let entry = try #require(SourcePrewarmStore.shared.take(for: url))
            let start = try #require(entry.warmedStart)
            #expect(start.span.data == film.subdata(in: Int(start.span.start)..<Int(start.span.end)))
            #expect(report.retainedBytes == entry.byteCount)
        }

        // MARK: - Adoption

        private let fileSize: Int64 = 1 << 30
        private let startOffset: Int64 = 400 * 1024 * 1024
        private let spanBytes = 512 * 1024

        private func store(_ server: ThrottledOriginServer) -> URL {
            let url = URL(string: "http://127.0.0.1:\(server.port)/movie.bin")!
            SourcePrewarmStore.shared.clear()
            var source = PrewarmedSource(
                head: ResidentSpan(start: 0, data: Data(ThrottledOriginServer.patternBytes(at: 0, count: spanBytes))),
                tail: ResidentSpan(start: fileSize - 65536, data: Data(ThrottledOriginServer.patternBytes(at: fileSize - 65536, count: 65536))),
                contentLength: fileSize, requestHeaders: [:], resolvedURL: nil)
            source.warmedStart = WarmedStart(
                span: ResidentSpan(start: startOffset, data: Data(ThrottledOriginServer.patternBytes(at: startOffset, count: spanBytes))),
                positions: 100..<105)
            SourcePrewarmStore.shared.store(source, for: url)
            return url
        }

        private func read(_ reader: AVIOReader, at offset: Int64, _ size: Int) -> Data? {
            _ = reader.seek(offset: offset, whence: SEEK_SET)
            var data = Data(count: size)
            let n = data.withUnsafeMutableBytes {
                reader.read(into: $0.bindMemory(to: UInt8.self).baseAddress!, size: Int32(size))
            }
            return n == Int32(size) ? data : nil
        }

        @Test("a load at the warmed position reads it without a request and connects behind it")
        func adoptedStartServes() async throws {
            let server = try #require(ThrottledOriginServer(totalSize: fileSize, patternedBody: true))
            defer { server.stop() }
            let url = store(server)
            let reader = AVIOReader(url: url, startPosition: 102)
            defer { reader.markClosed(); reader.close() }
            try reader.open()
            reader.markOpenPhaseFinished()
            // The HDR10+ head scan: back to the head, the Cues in the tail, then the end of the file.
            #expect(read(reader, at: 0, 1024) != nil)
            #expect(read(reader, at: fileSize - 1024, 1024) != nil)
            #expect(read(reader, at: fileSize, 1024) == nil)
            reader.notePlaybackRepositioned()

            let end = startOffset + Int64(spanBytes)
            #expect(read(reader, at: startOffset, spanBytes) == Data(ThrottledOriginServer.patternBytes(at: startOffset, count: spanBytes)))
            // Straight on into the connection.
            let next = read(reader, at: end, 256 * 1024)
            let want = Data(ThrottledOriginServer.patternBytes(at: end, count: 256 * 1024))
            #expect(next == want)
            let starts = server.requestedRanges.map(\.start)
            #expect(starts == [end - Int64(AVIOReader.rangeCheckBytes)], "requests: \(starts)")
        }

        @Test("a load that starts elsewhere takes the head only", arguments: [nil, 50, 105] as [Double?])
        func otherPositionIgnoresTheSpan(position: Double?) async throws {
            let server = try #require(ThrottledOriginServer(totalSize: fileSize))
            defer { server.stop() }
            let url = store(server)
            let reader = AVIOReader(url: url, startPosition: position)
            defer { reader.markClosed(); reader.close() }
            try reader.open()
            let frontier = Int64(spanBytes) - Int64(AVIOReader.rangeCheckBytes)
            try await waitFor { server.requestedRanges.contains { $0.start == frontier } }
        }

        // MARK: - Store

        private func entry() -> PrewarmedSource {
            PrewarmedSource(head: ResidentSpan(start: 0, data: Data(count: 100)), tail: nil,
                            contentLength: 1 << 20, requestHeaders: [:], resolvedURL: nil)
        }

        @Test("a load that comes mid-transfer takes what has arrived and ends it")
        func partialStartIsTaken() throws {
            let store = SourcePrewarmStore()
            let url = try #require(URL(string: "http://origin/film.mkv"))
            store.store(entry(), for: url)
            let cancelled = Mutex(false)
            let handle = InFlightWarmedStart(point: .init(offset: 5000, positions: 1..<2))
            #expect(store.registerInFlightStart(handle, for: url))
            handle.attach(receivedBytes: { Data(count: InFlightWarmedStart.minimumBytes) },
                          cancel: { cancelled.withLock { $0 = true } })

            let taken = try #require(store.take(for: url)?.warmedStart)
            #expect(taken.span.start == 5000)
            #expect(cancelled.withLock { $0 })
            #expect(!store.commitStart(taken, replacing: handle, for: url))
            #expect(!store.isWarm(for: url))
            #expect(store.retainedBytes == 0)
        }

        @Test("a start span over the cap leaves its entry as it was")
        func capKeepsTheHead() throws {
            let store = SourcePrewarmStore(totalByteCap: 1000)
            let url = try #require(URL(string: "http://origin/film.mkv"))
            store.store(entry(), for: url)
            let handle = InFlightWarmedStart(point: .init(offset: 5000, positions: 1..<2))
            #expect(store.registerInFlightStart(handle, for: url))
            let big = WarmedStart(span: ResidentSpan(start: 5000, data: Data(count: 2000)), positions: 1..<2)
            #expect(!store.commitStart(big, replacing: handle, for: url))
            #expect(store.take(for: url)?.byteCount == 100)
        }
    }
}
