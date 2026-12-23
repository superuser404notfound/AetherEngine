import Foundation
import AetherLibavcodec
import Testing
@testable import AetherEngine

/// AE#1388. The MP4 of AE#1387, as VLC 2.0.3's stream output wrote it: its first sample opens with
/// x264's version SEI minus the one-byte NAL header. The SEI's payload type, 5, then reads as an IDR
/// slice unit with `nal_ref_idc` 0, which H.264 forbids, and the picture's real IDR slice follows.
///
/// libavcodec's software decoder passes over the unit. With AVPlayer, and with VideoToolbox behind
/// libavcodec's hwaccel, the pictures of the reporting file's first 8 seconds were missing. The
/// demuxer drops the unit where it reads the packet, so the muxer, the decoders and the #409
/// repair's parser all get the picture's IDR slice first.
///
/// The fixtures are the twins of `H264DamagedHeadRepairTests`: one encode, healthy and in the damaged
/// shape, with every later sample the same bytes in both.
@Suite("H.264 sample that opens with a forbidden IDR unit (#1388)", .timeLimit(.minutes(3)))
struct H264ForbiddenIDRHeadDropTests {

    private static func open(base64: String) throws -> Demuxer {
        let data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "mp4")
        return demuxer
    }

    /// The payloads of the next video packets, as `readPacket` hands them out.
    private static func videoPackets(of demuxer: Demuxer, limit: Int = Int.max) -> [[UInt8]] {
        let videoIndex = demuxer.videoStreamIndex
        var result: [[UInt8]] = []
        while result.count < limit, let packet = try? demuxer.readPacket() {
            if packet.pointee.stream_index == videoIndex, let bytes = packet.pointee.data {
                result.append(Array(UnsafeBufferPointer(start: bytes, count: Int(packet.pointee.size))))
            }
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&owned)
        }
        return result
    }

    @Test("the damaged twin's first packet starts on the picture's IDR slice")
    func firstPacketStartsOnTheIDRSlice() throws {
        let healthyDemuxer = try Self.open(base64: H264DamagedHeadRepairTests.healthyFixtureBase64)
        defer { healthyDemuxer.close() }
        let damagedDemuxer = try Self.open(base64: H264DamagedHeadRepairTests.damagedHeadFixtureBase64)
        defer { damagedDemuxer.close() }
        let healthy = Self.videoPackets(of: healthyDemuxer)
        let damaged = Self.videoPackets(of: damagedDemuxer)
        #expect(healthy.count == 30)
        #expect(damaged.count == 30)
        // The healthy first sample is its SEI unit (4 + 682 bytes), then the IDR slice (4 + 495 bytes).
        let healthyFirst = try #require(healthy.first)
        let slice = Array(healthyFirst.dropFirst(686))
        #expect(slice.count == 499)
        #expect(slice.starts(with: [0x00, 0x00, 0x01, 0xEF, 0x65]))
        // As the file holds it, this packet is 1184 bytes and starts `00 00 02 a9 05 ff ff`.
        #expect(damaged.first == slice)
        // Nothing else is touched: every later packet is the healthy twin's, byte for byte.
        #expect(Array(damaged.dropFirst()) == Array(healthy.dropFirst()))
    }

    @Test("a real SEI unit ahead of the IDR slice is delivered")
    func healthyTwinKeepsItsSEI() throws {
        let demuxer = try Self.open(base64: H264DamagedHeadRepairTests.healthyFixtureBase64)
        defer { demuxer.close() }
        let first = try #require(Self.videoPackets(of: demuxer, limit: 1).first)
        #expect(first.count == 1185)
        #expect(first.starts(with: [0x00, 0x00, 0x02, 0xAA, 0x06, 0x05]))
    }

    @Test("a seek back to the start delivers the first packet without the unit again")
    func seekBackToTheStartDropsItAgain() throws {
        let demuxer = try Self.open(base64: H264DamagedHeadRepairTests.damagedHeadFixtureBase64)
        defer { demuxer.close() }
        let head = Self.videoPackets(of: demuxer, limit: 2)
        #expect(head.count == 2)
        #expect(head.first?.count == 499)
        #expect(demuxer.seek(to: 0))
        #expect(Self.videoPackets(of: demuxer, limit: 1).first == head.first)
    }
}
