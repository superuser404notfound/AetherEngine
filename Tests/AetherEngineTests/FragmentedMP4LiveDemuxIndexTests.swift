import Testing
import Foundation
import AetherLibavformat
@testable import AetherEngine

/// An endless fMP4 stream through FFmpeg's `mp4` demuxer: its index of every sample read must not grow
/// with the stream, and dropping it at segment boundaries must not change a single packet.
@Suite("fMP4 live demux keeps its index bounded", .offCooperativePool, .timeLimit(.minutes(3)))
struct FragmentedMP4LiveDemuxIndexTests {

    /// Delivers init + segments, one segment per read at most, like `HLSLiveIngestReader` over an
    /// `EXT-X-MAP` playlist. With `reportsBoundaries` off it is a plain forward-only byte source.
    final class SegmentedReader: IOReader, FragmentedSegmentBoundarySource, @unchecked Sendable {
        private let fifo = ByteFIFO(capacity: 64 * 1024 * 1024)
        private let reportsBoundaries: Bool
        init(initSection: Data, segments: [Data], reportsBoundaries: Bool) {
            self.reportsBoundaries = reportsBoundaries
            _ = fifo.write(initSection)
            for segment in segments { _ = fifo.write(segment, endsSegment: reportsBoundaries) }
            fifo.finish()
        }
        var deliveredUpToSegmentBoundary: Bool { reportsBoundaries && fifo.lastReadEndedOnSegmentBoundary }
        var discImageProbeEnabled: Bool { false }
        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            guard let buffer else { return -1 }
            return Int32(fifo.read(into: buffer, maxLength: Int(size)))
        }
        func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
        func close() { fifo.cancel() }
    }

    struct Packet: Equatable {
        let pts: Int64
        let dts: Int64
        let size: Int32
        let isKey: Bool
        var stream: Int32 = 0
    }

    /// Every packet of every stream, and the largest index any stream held after a packet read.
    private func demuxAll(_ reader: SegmentedReader) throws -> (packets: [Packet], maxIndex: Int, trims: Int,
                                                                video: Int32, audio: Int32) {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: reader, formatHint: "mp4", isLive: true)
        var packets: [Packet] = []
        var maxIndex = 0
        let indices = [demuxer.videoStreamIndex, demuxer.audioStreamIndex]
        while let packet = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            packets.append(Packet(pts: packet.pointee.pts, dts: packet.pointee.dts, size: packet.pointee.size,
                                  isKey: packet.pointee.flags & AV_PKT_FLAG_KEY != 0, stream: packet.pointee.stream_index))
            trackedPacketFree(&owned)
            for index in indices where index >= 0 {
                let count = demuxer.withStream(at: index) { Int(avformat_index_get_entries_count($0)) } ?? 0
                maxIndex = max(maxIndex, count)
            }
        }
        return (packets, maxIndex, demuxer.fragmentIndexTrimCount, demuxer.videoStreamIndex, demuxer.audioStreamIndex)
    }

    @Test("FFmpeg-packaged CMAF (styp, sidx, video and audio in one moof, B-frames): same packets, bounded index",
          arguments: [1, 10])
    func packagedCMAF(cycles: Int) throws {
        // Ten cycles step back to the first segment's tfdt every six segments, the shape a looping
        // channel or a repeated discontinuity gives the demuxer.
        let segments = Array(repeating: MuxedCMAFLiveFixture.segments, count: cycles).flatMap { $0 }
        let untrimmed = try demuxAll(SegmentedReader(initSection: MuxedCMAFLiveFixture.initSection,
                                                     segments: segments, reportsBoundaries: false))
        let trimmed = try demuxAll(SegmentedReader(initSection: MuxedCMAFLiveFixture.initSection,
                                                   segments: segments, reportsBoundaries: true))
        #expect(trimmed.video >= 0 && trimmed.audio >= 0)
        #expect(trimmed.packets == untrimmed.packets)
        let video = trimmed.packets.filter { $0.stream == trimmed.video }
        let audio = trimmed.packets.filter { $0.stream == trimmed.audio }
        #expect(video.count == 150 * cycles, "6 s at 25 fps per cycle")
        #expect(audio.count > 40 * cycles)
        #expect(video.contains { $0.pts != $0.dts }, "B-frames: presentation differs from decode order")
        #expect(untrimmed.trims == 0)
        #expect(trimmed.trims >= 6 * cycles - 2)
        #expect(untrimmed.maxIndex >= 150 * cycles - 1)
        #expect(trimmed.maxIndex <= 3 * 25 + 1, "about a segment of index, never the stream")
    }

    /// Reads every video packet, sampling the index size of the video stream after each one.
    private func demux(_ reader: SegmentedReader) throws -> (packets: [Packet], maxIndex: Int, trims: Int) {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: reader, formatHint: "mp4", isLive: true)
        let video = demuxer.videoStreamIndex
        #expect(video >= 0)
        var packets: [Packet] = []
        var maxIndex = 0
        while let packet = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            if packet.pointee.stream_index == video {
                packets.append(Packet(pts: packet.pointee.pts, dts: packet.pointee.dts, size: packet.pointee.size,
                                      isKey: packet.pointee.flags & AV_PKT_FLAG_KEY != 0))
            }
            trackedPacketFree(&owned)
            let count = demuxer.withStream(at: video) { Int(avformat_index_get_entries_count($0)) } ?? 0
            maxIndex = max(maxIndex, count)
        }
        return (packets, maxIndex, demuxer.fragmentIndexTrimCount)
    }

    @Test("400 segments: same packets with and without the trim, index bounded to a few segments with it")
    func indexStaysBounded() throws {
        let segments = FragmentedMP4LiveFixture.continuousVideo(count: 400, startTicks: 1_765_000_000 * 16_384)
        let initSection = FragmentedMP4LiveFixture.initSection(.video)
        let untrimmed = try demux(SegmentedReader(initSection: initSection, segments: segments, reportsBoundaries: false))
        let trimmed = try demux(SegmentedReader(initSection: initSection, segments: segments, reportsBoundaries: true))

        #expect(untrimmed.packets.count == 400 * FragmentedMP4LiveFixture.videoSamplesPerFragment)
        #expect(trimmed.packets == untrimmed.packets)
        // Epoch-sized decode times come through as they are, one fragment after another.
        let first = try #require(trimmed.packets.first)
        #expect(first.dts == 1_765_000_000 * 16_384)
        let keys = trimmed.packets.filter(\.isKey).map(\.dts)
        #expect(keys.count == 800)
        #expect(zip(keys, keys.dropFirst()).allSatisfy { $1 - $0 == 16_384 })
        // Without the trim the index holds every sample read; with it, about a segment's worth.
        #expect(untrimmed.trims == 0)
        #expect(untrimmed.maxIndex >= 390 * FragmentedMP4LiveFixture.videoSamplesPerFragment)
        #expect(trimmed.trims >= 390)
        #expect(trimmed.maxIndex <= 4 * FragmentedMP4LiveFixture.videoSamplesPerFragment)
    }
}
