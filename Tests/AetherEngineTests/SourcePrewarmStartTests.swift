import Testing
import Foundation
@testable import AetherEngine

extension PrewarmStoreSuites {
    /// A warm that also holds the bytes a resumed load reads first.
    @Suite("Source prewarm at the start position", .serialized, .timeLimit(.minutes(3)))
    struct SourcePrewarmStartTests {

        /// `OneSecondGOPFixture` (fast-start, a keyframe every second for 12 s) with padding on both
        /// ends of its `mdat`, so the media lies far behind a warm head and far before the end of the file.
        private static let gap = 2 * 1024 * 1024
        private static let rest = 256 * 1024

        private static func film() throws -> Data {
            var data = OneSecondGOPFixture.data
            let mdat = try #require(data.range(of: Data("mdat".utf8))).lowerBound - 4
            let stco = try #require(data.range(of: Data("stco".utf8))).lowerBound + 12
            let offset = data[stco..<stco + 4].reduce(0) { $0 << 8 | Int($1) } + gap
            data.replaceSubrange(stco..<stco + 4, with: withUnsafeBytes(of: UInt32(offset).bigEndian) { Data($0) })
            let size = data[mdat..<mdat + 4].reduce(0) { $0 << 8 | Int($1) } + gap + rest
            data.replaceSubrange(mdat..<mdat + 4, with: withUnsafeBytes(of: UInt32(size).bigEndian) { Data($0) })
            data.insert(contentsOf: Data(count: gap), at: mdat + 8)
            data.append(Data(count: rest))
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

        /// `OneSecondClusterFixture` with 48 KB of Void in front of its Cues. libavformat reads through a gap
        /// under 32 KB instead of seeking over it, and no real film has one that small.
        private static func matroska() throws -> Data {
            var data = OneSecondClusterFixture.data
            let void = 48 * 1024
            let cuesID = Data([0x1C, 0x53, 0xBB, 0x6B])
            let cues = try #require(data.range(of: cuesID, options: .backwards)).lowerBound
            // SeekPosition of the Cues, two bytes behind ID and size.
            let seek = try #require(data.range(of: cuesID)).upperBound + 3
            let position = Int(data[seek]) << 8 | Int(data[seek + 1])
            data.replaceSubrange(seek..<seek + 2, with: withUnsafeBytes(of: UInt16(position + void).bigEndian) { Data($0) })
            let size = try #require(data.range(of: Data([0x18, 0x53, 0x80, 0x67]))).upperBound + 1
            let bytes = data[size..<size + 7].reduce(0) { $0 << 8 | Int($1) } + void
            data.replaceSubrange(size..<size + 7, with: withUnsafeBytes(of: UInt64(bytes).bigEndian) { Data($0.dropFirst()) })
            let header = Data([0xEC, 0x01]) + withUnsafeBytes(of: UInt64(void - 9).bigEndian) { Data($0.dropFirst()) }
            data.insert(contentsOf: header + Data(count: void - 9), at: cues)
            return data
        }

        @Test("a Matroska is looked up through the Cues in the tail")
        func locatesTheCluster() throws {
            let film = try Self.matroska()
            let clusterID = Data([0x1F, 0x43, 0xB6, 0x75])
            var clusters: [Int] = []
            while let next = film.range(of: clusterID, in: (clusters.last.map { $0 + 4 } ?? 0)..<film.count) {
                clusters.append(next.lowerBound)
            }
            #expect(clusters.count == 48)
            let cues = try #require(film.range(of: Data([0x1C, 0x53, 0xBB, 0x6B]), options: .backwards)).lowerBound
            let point = try #require(SourcePrewarmStartPoint.locate(
                head: film.prefix(4096), tail: ResidentSpan(start: Int64(cues), data: Data(film.suffix(from: cues))),
                total: Int64(film.count), startPosition: 38.5, vodSegmentDuration: nil))
            #expect(point.positions == 36..<40)
            #expect(point.offset == Int64(clusters[36]))
            #expect(point.accepts(film.suffix(from: clusters[36])))
            #expect(SourcePrewarmStartPoint.locate(head: film.prefix(4096), tail: nil, total: Int64(film.count),
                                                   startPosition: 38.5, vodSegmentDuration: nil) == nil)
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
            // The keyframe itself: a 0x33 byte IDR slice.
            #expect(start.span.data.starts(with: [0, 0, 0, 0x33, 0x65]))
        }

        @Test("a warm cancelled during the start fetch keeps nothing")
        func cancelKeepsNothing() async throws {
            SourcePrewarmStore.shared.clear()
            let film = try Self.film()
            let origin = try #require(RangeFilesOrigin())
            defer { origin.stop() }
            origin.serve("/film.mp4", film, contentType: "video/mp4")
            // Stops the start request after its first bytes; the head ends far below.
            let start = try #require(locate(6.5, cut: nil, film: film)).offset
            origin.hold("/film.mp4", at: Int(start) + 8 * 1024)
            let url = try #require(URL(string: origin.baseURL + "/film.mp4"))
            let warm = Task {
                await SourcePrewarmFetcher.warm(url: url, extraHeaders: [:], byteBudget: Self.headBytes,
                                                startPosition: 6.5, into: .shared)
            }
            try await waitFor { origin.requests(to: "/film.mp4").contains { $0.range?.hasPrefix("bytes=\(start)-") == true } }
            #expect(SourcePrewarmStore.shared.isWarm(for: url))
            warm.cancel()
            let report = await warm.value
            #expect(!report.isWarm)
            #expect(!SourcePrewarmStore.shared.isWarm(for: url))
        }

        @Test("the span begins at the audio in front of an MP4 keyframe, within reason")
        func audioLead() {
            #expect(SourcePrewarmStartPoint.leadBytes(video: 10_000_000, audio: [8_400_000, 9_900_000]) == 1_600_000)
            #expect(SourcePrewarmStartPoint.leadBytes(video: 10_000_000, audio: [10_200_000]) == 0)
            #expect(SourcePrewarmStartPoint.leadBytes(video: 10_000_000, audio: [1_000]) == 0)
            #expect(SourcePrewarmStartPoint.leadBytes(video: 10_000_000, audio: []) == 0)
        }

        @Test("bytes that are not the Cluster the index names are refused")
        func fabricatedClusterIsRefused() {
            let point = SourcePrewarmStartPoint.Point(offset: 5000, positions: 1..<2, isCluster: true)
            #expect(point.accepts(Data([0x1F, 0x43, 0xB6, 0x75, 0x01])))
            #expect(!point.accepts(Data([0x47, 0x40, 0x00, 0x10])))
            #expect(point.starting(at: 6000).accepts(Data([0x47])), "cut at the head's end, it begins mid-Cluster")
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
            // In steps, as libavformat reads.
            let step = 64 * 1024
            for offset in stride(from: startOffset, to: end, by: step) {
                #expect(read(reader, at: offset, step) == Data(ThrottledOriginServer.patternBytes(at: offset, count: step)))
            }
            // Straight on into the connection.
            let next = read(reader, at: end, 256 * 1024)
            let want = Data(ThrottledOriginServer.patternBytes(at: end, count: 256 * 1024))
            #expect(next == want)
            let starts = server.requestedRanges.map(\.start)
            #expect(starts.contains(end - Int64(AVIOReader.rangeCheckBytes)), "requests: \(starts)")
            #expect(!starts.contains { $0 >= startOffset - 4096 && $0 < end - 4096 }, "requests: \(starts)")
        }

        @Test("the connection is checked even when one read takes the whole span, and audio in front keeps it",
              arguments: [true, false])
        func spanEdges(whole: Bool) throws {
            let server = try #require(ThrottledOriginServer(totalSize: fileSize, patternedBody: true))
            defer { server.stop() }
            let url = store(server)
            let reader = AVIOReader(url: url, startPosition: 102)
            defer { reader.markClosed(); reader.close() }
            try reader.open()
            reader.markOpenPhaseFinished()
            reader.notePlaybackRepositioned()
            let end = startOffset + Int64(spanBytes)
            if whole {
                #expect(read(reader, at: startOffset, spanBytes) != nil)
            } else {
                #expect(read(reader, at: startOffset, 64 * 1024) != nil)
                // An audio chunk 5 MB before the picture, then the picture again.
                #expect(read(reader, at: startOffset - 5 * 1024 * 1024, 4096) != nil)
                #expect(read(reader, at: startOffset + 64 * 1024, 64 * 1024) != nil)
            }
            #expect(read(reader, at: end, 4096) != nil)
            let starts = server.requestedRanges.map(\.start)
            #expect(starts.filter { $0 == end - Int64(AVIOReader.rangeCheckBytes) }.count == 1, "requests: \(starts)")
            #expect(!starts.contains { $0 >= startOffset && $0 < end - 4096 }, "requests: \(starts)")
        }

        @Test("a read far from the span frees it")
        func farReadFreesTheSpan() throws {
            let server = try #require(ThrottledOriginServer(totalSize: fileSize, patternedBody: true))
            defer { server.stop() }
            let url = store(server)
            let reader = AVIOReader(url: url, startPosition: 102)
            defer { reader.markClosed(); reader.close() }
            try reader.open()
            reader.markOpenPhaseFinished()
            #expect(read(reader, at: startOffset, 64 * 1024) != nil)
            #expect(read(reader, at: startOffset - 100 * 1024 * 1024, 4096) != nil)
            #expect(read(reader, at: startOffset + 64 * 1024, 4096) != nil)
            let starts = server.requestedRanges.map(\.start)
            #expect(starts.contains { $0 > startOffset - 8 * 1024 * 1024 && $0 <= startOffset + 64 * 1024 }, "requests: \(starts)")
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
