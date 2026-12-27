import Foundation
import Testing
@testable import AetherEngine

/// Audit SEG-104 (A): the pump checked for a stop only before it read. A read already in flight when
/// the session stopped the producer (the #79 restart aborts it with `markClosed`, which Matroska, TS
/// and fMP4 report as end of file) came back as source EOF, and the abandoned pump adopted its
/// half-written segment into the cache under the full index, where a later backward seek hits it.
@Suite("A stopped pump does not act on its in-flight read", .serialized)
struct StoppedPumpInFlightReadTests {

    /// Serves the fixture a few bytes at a time and, once armed, parks the read that reaches
    /// `blockAt` until released, then answers it with end of file.
    private final class ParkingReader: IOReader, @unchecked Sendable {
        private let bytes: Data
        private let condition = NSCondition()
        private var position = 0
        private var blockAt: Int?
        private var parked = false
        private var released = false

        init(_ bytes: Data) { self.bytes = bytes }

        func arm(blockAt offset: Int) { condition.withLock { blockAt = offset } }
        var isParked: Bool { condition.withLock { parked } }
        func release() {
            condition.lock()
            released = true
            condition.broadcast()
            condition.unlock()
        }

        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            guard let buffer, size > 0 else { return -1 }
            condition.lock()
            defer { condition.unlock() }
            if let blockAt, position >= blockAt {
                parked = true
                while !released { condition.wait() }
                return 0
            }
            var n = min(Int(size), 64, bytes.count - position)
            if let blockAt { n = min(n, blockAt - position) }
            guard n > 0 else { return 0 }
            bytes.withUnsafeBytes { raw in _ = memcpy(buffer, raw.baseAddress! + position, n) }
            position += n
            return Int32(n)
        }

        func seek(offset: Int64, whence: Int32) -> Int64 {
            condition.withLock {
                switch whence {
                case 65536: return Int64(bytes.count)
                case SEEK_SET: position = Int(max(0, min(offset, Int64(bytes.count))))
                case SEEK_CUR: position = max(0, min(position + Int(offset), bytes.count))
                case SEEK_END: position = max(0, min(bytes.count + Int(offset), bytes.count))
                default: return -1
                }
                return Int64(position)
            }
        }

        func close() {}
        var discImageProbeEnabled: Bool { false }
    }

    private final class Exit: @unchecked Sendable {
        private let lock = NSLock()
        private var _reason: HLSSegmentProducer.PumpExitReason?
        func set(_ r: HLSSegmentProducer.PumpExitReason) { lock.withLock { _reason = r } }
        var reason: HLSSegmentProducer.PumpExitReason? { lock.withLock { _reason } }
    }

    /// Start of the SimpleBlock element carrying the 7.2 s frame of the Issue234 fixture (15 s of
    /// H.264 at 5 fps in Matroska): past everything the open's stream probe reads, and on an element
    /// boundary, so the parked read comes back as a clean end of file rather than a torn element.
    private static let parkOffset = 2237

    @Test("a read that returns end of file after stop() exits as a stop and adopts nothing",
          .timeLimit(.minutes(3)))
    func eofAfterStopAdoptsNothing() async throws {
        let data = try #require(Data(base64Encoded: Issue234SideReaderSeekAnchorTests.fixtureBase64,
                                     options: .ignoreUnknownCharacters))
        let reader = ParkingReader(data)
        let demuxer = Demuxer()
        try demuxer.open(reader: reader, formatHint: "matroska")
        defer { demuxer.close() }
        reader.arm(blockAt: Self.parkOffset)

        let videoIndex = demuxer.videoStreamIndex
        let stream = try #require(demuxer.stream(at: videoIndex))
        let cache = SegmentCache(forwardWindow: 4, backwardWindow: 4)
        defer { cache.close() }
        let producer = HLSSegmentProducer(
            demuxer: demuxer, videoStreamIndex: videoIndex,
            video: .init(codecpar: UnsafePointer(stream.pointee.codecpar),
                         timeBase: stream.pointee.time_base, codecTagOverride: nil),
            cache: cache, videoFallbackDurationPts: 200, desiredFirstVideoTfdtPts: 0,
            segmentBoundaries: [0, 15_000])
        let exit = Exit()
        producer.onPumpFinished = { exit.set($0) }
        producer.start()

        try await waitFor { reader.isParked }
        #expect(producer.packetsWrittenCount > 0, "the segment in flight has to be partly written")
        producer.stop()
        reader.release()
        try await waitFor { exit.reason != nil }

        let reason = try #require(exit.reason)
        var exitedAsStop = false
        if case .stopRequested = reason { exitedAsStop = true }
        #expect(exitedAsStop, "a stopped pump exited as \(reason)")
        #expect(cache.count == 0, "the abandoned pump adopted its partial segment")
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        func add() { lock.withLock { _count += 1 } }
        var count: Int { lock.withLock { _count } }
    }

    /// The long-GOP fixture with 5 s cut out of it at a picture: both streams jump ahead by that much. The sound behind
    /// the cut is left out, so the pump reads ahead for it.
    /// Returns the bytes and where the cut is.
    private static func clipWithAShortJump() throws -> (data: Data, cut: Int) {
        let bytes = [UInt8](try LongGOPTransportStreamFixture.data())
        var pictures: [(offset: Int, seconds: Double)] = []
        for offset in stride(from: 0, to: bytes.count, by: 188) {
            guard bytes[offset + 1] & 0x40 != 0, Int(bytes[offset + 1] & 0x1F) << 8 | Int(bytes[offset + 2]) == 256 else { continue }
            let pes = offset + 4 + (bytes[offset + 3] & 0x20 != 0 ? 1 + Int(bytes[offset + 4]) : 0)
            let p = bytes[(pes + 9)..<(pes + 14)].map(Int64.init)
            let ticks = (p[0] >> 1 & 7) << 30 | p[1] << 22 | (p[2] >> 1) << 15 | p[3] << 7 | p[4] >> 1
            pictures.append((offset, Double(ticks) / 90_000))
        }
        let start = try #require(pictures.first?.seconds)
        let from = try #require(pictures.first { $0.seconds - start >= 6 }), to = try #require(pictures.first { $0.seconds - start >= 11 })
        var behind: [UInt8] = []
        for offset in stride(from: to.offset, to: bytes.count, by: 188) {
            let isSound = Int(bytes[offset + 1] & 0x1F) << 8 | Int(bytes[offset + 2]) == 257
            if isSound, offset < to.offset + 80 * 188 { continue }
            behind += bytes[offset..<(offset + 188)]
        }
        return (Data(bytes[..<from.offset] + behind), from.offset)
    }

    @Test("a stop during the read-ahead of a short clock jump writes nothing more", .timeLimit(.minutes(3)),
          arguments: [10, 20, 30, 40])
    func stopDuringShortJumpReadAhead(packetsBehindTheCut: Int) async throws {
        let (data, cut) = try Self.clipWithAShortJump()
        let reader = ParkingReader(data)
        let demuxer = Demuxer()
        try demuxer.open(reader: reader, formatHint: "mpegts")
        defer { demuxer.close() }
        reader.arm(blockAt: cut + packetsBehindTheCut * 188)
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        let sound = try #require(demuxer.stream(at: demuxer.audioStreamIndex))
        let cache = SegmentCache(forwardWindow: 32, backwardWindow: 32)
        defer { cache.close() }
        let producer = HLSSegmentProducer(
            demuxer: demuxer, videoStreamIndex: demuxer.videoStreamIndex,
            video: .init(codecpar: UnsafePointer(stream.pointee.codecpar),
                         timeBase: stream.pointee.time_base, codecTagOverride: "avc1"),
            audio: .init(codecpar: UnsafePointer(sound.pointee.codecpar), timeBase: sound.pointee.time_base,
                         sourceStreamIndex: demuxer.audioStreamIndex, inputTimeBase: sound.pointee.time_base,
                         sourceTimeBase: sound.pointee.time_base, bridge: nil, stripAacAdts: true),
            cache: cache, targetSegmentDurationSeconds: 1, videoFallbackDurationPts: 3_750, desiredFirstVideoTfdtPts: 0,
            segmentBoundaries: [], isLive: true, bufferAheadSegments: 32)
        let exit = Exit(), rebases = Counter()
        producer.onPumpFinished = { exit.set($0) }
        producer.onLiveTimelineRebase = { _, _ in rebases.add() }
        producer.onLiveSegmentFinalized = { _, _, _, _ in }
        producer.start()
        try await waitFor { reader.isParked || exit.reason != nil }
        #expect(reader.isParked)
        let before = rebases.count, wrote = producer.packetsWrittenCount
        #expect(producer.packetsWrittenCount > 0)
        producer.stop()
        reader.release()
        try await waitFor { exit.reason != nil }
        // One picture was waiting for its duration and is written on the way out.
        #expect(producer.packetsWrittenCount <= wrote + 1, "the stopped pump wrote the packet that jumped")
        #expect(rebases.count == before)
    }
}
