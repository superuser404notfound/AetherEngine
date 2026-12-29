import Foundation
import Testing
@testable import AetherEngine

/// A read can fail without failing the still it belongs to, and leave the open worse off than before. The
/// extractor has to say that it failed, and not keep an open whose index it may have cut.
@Suite("Stills and failed reads", .timeLimit(.minutes(3)))
struct StillReadFailureTests {

    /// The host's reader. Hands out short reads, so that not every byte is in hand after the open, and
    /// fails the ones a test tells it to.
    private final class FailingReader: IOReader, @unchecked Sendable {
        private let base: DataIOReader
        private let lock = NSLock()
        private var position: Int64 = 0
        private var _failsFrom = Int64.max
        private var _offsets: [Int64] = []
        init(_ data: Data) { base = DataIOReader(data: data) }

        /// Reads at this byte or later fail.
        var failsFrom: Int64 {
            get { lock.withLock { _failsFrom } }
            set { lock.withLock { _failsFrom = newValue } }
        }
        /// Where each read since the last call started.
        func takeOffsets() -> [Int64] {
            lock.withLock { defer { _offsets = [] }; return _offsets }
        }
        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            lock.withLock {
                _offsets.append(position)
                guard position < _failsFrom else { return -5 }
                let count = base.read(buffer, size: min(size, 512))
                position += Int64(max(0, count))
                return count
            }
        }
        func seek(offset: Int64, whence: Int32) -> Int64 {
            lock.withLock {
                let landed = base.seek(offset: offset, whence: whence)
                if whence != 65536, landed >= 0 { position = landed }
                return landed
            }
        }
        func close() { base.close() }
        var discImageProbeEnabled: Bool { false }
    }

    /// Several MiB, so a still away from the last one has to read: every packet of the 32 s fixture
    /// followed by null packets.
    private static func wideTransportStream() throws -> Data {
        let source = [UInt8](try LongGOPTransportStreamFixture.data())
        let null = [0x47, 0x1F, 0xFF, 0x10] + [UInt8](repeating: 0xFF, count: 184)
        let padding = Array(repeatElement(null, count: 8_000_000 / source.count).joined())
        var wide = Data()
        for start in stride(from: 0, to: source.count - 187, by: 188) {
            wide.append(contentsOf: source[start..<start + 188])
            wide.append(contentsOf: padding)
        }
        return wide
    }

    private static func isUnavailable(_ still: TimedStill) -> Bool {
        if case .unavailable = still.outcome { return true }
        return false
    }

    @Test("an index cut by a failed read is read again by the next still")
    func cutIndexIsReadAgain() async throws {
        let data = OneSecondClusterFixture.data
        // The last hit: the SeekHead names the Cues too.
        let cues = Int64(try #require(data.range(of: Data([0x1C, 0x53, 0xBB, 0x6B]), options: .backwards)).lowerBound)
        let reader = FailingReader(data)
        let extractor = FrameExtractor(reader: reader, formatHint: "matroska")

        reader.failsFrom = cues
        #expect(await extractor.timedThumbnail(at: 40, maxWidth: 64).sourceReadFailed)
        #expect(reader.takeOffsets().contains { $0 >= cues }, "the read that failed was the index")

        reader.failsFrom = .max
        // Another second: the first still may have found a picture without the index, and that one is cached.
        let again = await extractor.timedThumbnail(at: 30, maxWidth: 64)
        #expect(again.outcome.image != nil && !again.sourceReadFailed)
        #expect(abs(try #require(again.actualSeconds) - 30) < 0.01)
        let offsets = reader.takeOffsets()
        #expect(offsets.contains(0) && offsets.contains { $0 >= cues }, "from the start, the index included")

        #expect(await extractor.timedThumbnail(at: 20, maxWidth: 64).outcome.image != nil)
        #expect(!reader.takeOffsets().contains(0), "what gave a picture stays open")

        // Opened anew after an idle close, it has to prove itself again.
        await extractor.releaseDecoder()
        reader.failsFrom = cues
        #expect(await extractor.timedThumbnail(at: 10, maxWidth: 64).sourceReadFailed)
        _ = reader.takeOffsets()
        reader.failsFrom = .max
        #expect(await extractor.timedThumbnail(at: 5, maxWidth: 64).outcome.image != nil)
        #expect(reader.takeOffsets().contains(0))
        await extractor.shutdown()
    }

    @Test("a failed read after a good picture is reported, and the open file is kept")
    func wholeOpenSurvivesAFailedRead() async throws {
        let reader = FailingReader(try Self.wideTransportStream())
        let extractor = FrameExtractor(reader: reader, formatHint: "mpegts")
        let first = await extractor.timedThumbnail(at: 2, maxWidth: 16)
        #expect(first.outcome.image != nil && !first.sourceReadFailed)
        #expect(reader.takeOffsets().contains(0))

        reader.failsFrom = 0
        let cut = await extractor.timedThumbnail(at: 25, maxWidth: 16)
        #expect(Self.isUnavailable(cut) && cut.sourceReadFailed)
        _ = reader.takeOffsets()

        reader.failsFrom = .max
        let next = await extractor.timedThumbnail(at: 25, maxWidth: 16)
        #expect(next.outcome.image != nil && !next.sourceReadFailed)
        #expect(!reader.takeOffsets().contains(0), "not opened again")
        await extractor.shutdown()
    }

    @Test("a file whose pictures do not decode is not a failed read, and stays open")
    func undecodablePictureIsNoReadFailure() async throws {
        // Every slice renamed to filler data, which a decoder drops.
        var data = OneSecondClusterFixture.data
        for (slice, filler) in [([0, 0, 0, 0x33, 0x65], 0x6C), ([0, 0, 0, 0x06, 0x41], 0x4C)] as [([UInt8], UInt8)] {
            while let found = data.range(of: Data(slice)) { data[found.upperBound - 1] = filler }
        }
        let reader = FailingReader(data)
        let extractor = FrameExtractor(reader: reader, formatHint: "matroska")
        let first = await extractor.timedThumbnail(at: 40, maxWidth: 64)
        #expect(Self.isUnavailable(first) && !first.sourceReadFailed)
        #expect(reader.takeOffsets().contains(0))
        let second = await extractor.timedThumbnail(at: 20, maxWidth: 64)
        #expect(Self.isUnavailable(second) && !second.sourceReadFailed)
        #expect(!reader.takeOffsets().contains(0))
        await extractor.shutdown()
    }

    @Test("a still that ran out of its reading time says the read failed, on the session's axis too")
    @MainActor func deadlineIsAFailedRead() async throws {
        let data = try Self.wideTransportStream()
        let engine = try AetherEngine()
        defer { engine.stop() }
        try await engine.load(source: .custom(DataIOReader(data: data), formatHint: "mpegts"), options: LoadOptions(autoplay: false))
        let reader = FailingReader(data)
        let extractor = try #require(engine.makeFrameExtractor(reader: reader, formatHint: "mpegts"))
        func still() async throws -> TimedStill {
            while true {
                for _ in 0..<FrameExtractor.yieldHealthyTicksRequired { engine.extractorYieldState.recordTick(healthy: true) }
                let still = await engine.timedStill(atSeconds: 25, from: extractor, maxWidth: 16)
                guard case .yielded = still.outcome else { return still }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        // Already over when the decode starts. The open is not under it.
        await extractor.setReadDeadlineForTesting(0)
        let late = try await still()
        #expect(Self.isUnavailable(late) && late.sourceReadFailed)
        #expect(reader.takeOffsets().contains(0))

        await extractor.setReadDeadlineForTesting(stillReadDeadlineBeyondTimeLimit)
        let next = try await still()
        #expect(next.outcome.image != nil && !next.sourceReadFailed)
        #expect(reader.takeOffsets().contains(0), "the first open never gave a picture")
        await extractor.shutdown()
    }

    @Test("an extractor over a URL follows the same rule")
    func overHTTP() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        let data = try Self.wideTransportStream()
        let url = try #require(URL(string: origin.baseURL + "/wide.ts"))
        origin.serve("/wide.ts", data)
        var asked = 0
        /// Whether the start of the file was asked for since the last call.
        func startWasRead() -> Bool {
            defer { asked = origin.requests.count }
            return origin.requests.dropFirst(asked).contains { $0.range?.hasPrefix("bytes=0-1048575") == true }
        }
        let extractor = FrameExtractor(url: url)
        await extractor.setReadDeadlineForTesting(0)
        let late = await extractor.timedThumbnail(at: 25, maxWidth: 16)
        #expect(Self.isUnavailable(late) && late.sourceReadFailed)
        #expect(startWasRead())

        await extractor.setReadDeadlineForTesting(stillReadDeadlineBeyondTimeLimit)
        #expect(await extractor.timedThumbnail(at: 25, maxWidth: 16).outcome.image != nil)
        #expect(startWasRead(), "the first open never gave a picture")

        origin.refuse("/wide.ts")
        let refused = await extractor.timedThumbnail(at: 12, maxWidth: 16)
        #expect(Self.isUnavailable(refused) && refused.sourceReadFailed)
        origin.serve("/wide.ts", data)
        _ = startWasRead()
        let next = await extractor.timedThumbnail(at: 12, maxWidth: 16)
        #expect(next.outcome.image != nil && !next.sourceReadFailed)
        #expect(!startWasRead(), "the second one did, so it was kept")
        await extractor.shutdown()
    }

    @Test("a URL that cannot be opened says whether the source answered", arguments: [true, false])
    func failedOpenOverHTTP(refused: Bool) async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/clip.mkv", refused ? OneSecondClusterFixture.data : Data(repeating: 0x20, count: 4_096))
        if refused { origin.refuse("/clip.mkv") }
        let extractor = FrameExtractor(url: try #require(URL(string: origin.baseURL + "/clip.mkv")))
        let still = await extractor.timedThumbnail(at: 1, maxWidth: 16)
        #expect(Self.isUnavailable(still) && still.sourceReadFailed == refused)
        await extractor.shutdown()
    }

    @Test("an origin that is gone is a failed read")
    func originGone() async throws {
        let origin = try #require(RangeFilesOrigin())
        let url = try #require(URL(string: origin.baseURL + "/clip.mkv"))
        origin.stop()
        let extractor = FrameExtractor(url: url)
        let still = await extractor.timedThumbnail(at: 1, maxWidth: 16)
        #expect(Self.isUnavailable(still) && still.sourceReadFailed)
        await extractor.shutdown()
    }
}
