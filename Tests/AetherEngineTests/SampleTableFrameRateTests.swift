import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import Foundation
import Testing
@testable import AetherEngine

/// An MP4 whose average rate is not a broadcast rate (its first frame stands longer) is measured from its
/// sample table: no packet is read for it.
@Suite("Frame rate from an MP4's sample table")
struct SampleTableFrameRateTests {
    @Test("The sample table gives the rate and no further packet is held back")
    func measuredWithoutReading() throws {
        let file = try Self.clip()
        defer { try? FileManager.default.removeItem(at: file) }
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: file)
        let stream = try #require(demuxer.stream(at: 0))
        let declared = stream.pointee.avg_frame_rate
        #expect(!SourceFrameRateMeasurement.isStandard(declared))
        #expect(demuxer.sampleTableTimestamps(streamIndex: 0, limit: 120).count == Self.frames)
        let heldByTheOpen = demuxer.heldPacketCount
        let rate = SourceFrameRateMeasurement.measure(
            demuxer: demuxer, videoStreamIndex: 0, declared: declared, timeBase: stream.pointee.time_base)
        #expect(rate?.num == 24000 && rate?.den == 1001)
        #expect(demuxer.heldPacketCount == heldByTheOpen)
    }

    @Test("A Matroska index names keyframes only, so it gives no frame times")
    func matroskaIsReadAsBefore() throws {
        let file = try MultiSubtitleContainerFixture.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: file)
        #expect(demuxer.sampleTableTimestamps(streamIndex: MultiSubtitleContainerFixture.videoStreamIndex, limit: 120).isEmpty)
    }

    private static let frames = 60
    private struct Refused: Error { let step: String }

    private static func clip() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rate-\(UUID().uuidString).mp4")
        var opened: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_alloc_output_context2(&opened, nil, "mp4", url.path) >= 0, let output = opened,
              let stream = avformat_new_stream(output, nil) else { throw Refused(step: "output") }
        defer { avformat_free_context(output) }
        stream.pointee.time_base = AVRational(num: 1, den: 24000)
        stream.pointee.codecpar.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        stream.pointee.codecpar.pointee.codec_id = AV_CODEC_ID_MPEG4
        stream.pointee.codecpar.pointee.width = 32
        stream.pointee.codecpar.pointee.height = 32
        guard avio_open(&output.pointee.pb, url.path, AVIO_FLAG_WRITE) >= 0 else { throw Refused(step: "file") }
        defer { avio_closep(&output.pointee.pb) }
        guard avformat_write_header(output, nil) >= 0 else { throw Refused(step: "header") }
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        for (index, source) in MPEG4CacheTimingFixture.packets.prefix(frames).enumerated() {
            guard let bytes = Data(base64Encoded: source.2), let packet,
                  av_new_packet(packet, Int32(bytes.count)) >= 0 else { throw Refused(step: "packet") }
            bytes.copyBytes(to: packet.pointee.data, count: bytes.count)
            let at = Int64(index) * 1001 + (index == 0 ? 0 : 900)
            packet.pointee.pts = at
            packet.pointee.dts = at
            packet.pointee.duration = 1001
            packet.pointee.flags = source.1 ? AV_PKT_FLAG_KEY : 0
            av_packet_rescale_ts(packet, AVRational(num: 1, den: 24000), stream.pointee.time_base)
            guard av_interleaved_write_frame(output, packet) >= 0 else { throw Refused(step: "write") }
        }
        guard av_write_trailer(output) >= 0 else { throw Refused(step: "trailer") }
        return url
    }
}
