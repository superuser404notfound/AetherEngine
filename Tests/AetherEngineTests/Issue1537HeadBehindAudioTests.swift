import AetherLibavcodec
import AetherLibavutil
import Foundation
import Testing
@testable import AetherEngine

/// AE#1537: a film whose TrueHD starts 0.84 s before the picture has about 1000 audio packets in front of the
/// first video packet, and every walk over the head of a file gave up before it.
@Suite("AE#1537: HDR10+ behind a run of audio packets")
struct Issue1537HeadBehindAudioTests {

    private static func id(_ value: UInt32) -> [UInt8] {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> UInt32($0)) }
        return Array(bytes.drop { $0 == 0 })
    }

    private static func element(_ value: UInt32, _ body: [UInt8]) -> [UInt8] {
        let size = (0..<8).reversed().map { UInt8(truncatingIfNeeded: body.count >> ($0 * 8)) }
        return id(value) + [0x01] + size.dropFirst() + body
    }

    private static func text(_ value: UInt32, _ string: String) -> [UInt8] { element(value, Array(string.utf8)) }

    private static func block(track: UInt8, milliseconds: Int, _ payload: [UInt8]) -> [UInt8] {
        element(0xA3, [0x80 | track, UInt8(milliseconds >> 8), UInt8(milliseconds & 0xFF), 0x80] + payload)
    }

    /// The HDR10+ fixture's pictures in a Matroska file, behind `audioPackets` short PCM packets.
    private static func film(audioPackets: Int) throws -> Data {
        let source = Demuxer()
        defer { source.close() }
        try source.open(
            reader: DataIOReader(data: ProbeTestFixtures.decode(HDR10PlusProbeIntegrationTests.hdr10PlusBase64)),
            formatHint: "mp4")
        let stream = try #require(source.stream(at: source.videoStreamIndex))
        let parameters = try #require(stream.pointee.codecpar)
        let configuration = Array(UnsafeBufferPointer(
            start: try #require(parameters.pointee.extradata), count: Int(parameters.pointee.extradata_size)))
        var pictures: [[UInt8]] = []
        while let packet = try source.readPacket() {
            pictures.append(Array(UnsafeBufferPointer(
                start: try #require(packet.pointee.data), count: Int(packet.pointee.size))))
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&owned)
        }

        let header = element(0x1A45DFA3, text(0x4282, "matroska") + element(0x4287, [4]) + element(0x4285, [2]))
        let video = element(0xAE, element(0xD7, [1]) + element(0x73C5, [1]) + element(0x83, [1])
            + text(0x86, "V_MPEGH/ISO/HEVC") + element(0x63A2, configuration)
            + element(0xE0, element(0xB0, [64]) + element(0xBA, [64])))
        let audio = element(0xAE, element(0xD7, [2]) + element(0x73C5, [2]) + element(0x83, [2])
            + text(0x86, "A_PCM/INT/LIT")
            + element(0xE1, element(0xB5, [0x45, 0xBB, 0x80, 0x00]) + element(0x9F, [2]) + element(0x6264, [16])))
        var cluster = element(0xE7, [0])
        for index in 0..<audioPackets {
            cluster += block(track: 2, milliseconds: index * 838 / max(audioPackets, 1), [UInt8](repeating: 0, count: 160))
        }
        for (index, picture) in pictures.enumerated() {
            cluster += block(track: 1, milliseconds: 838 + index * 42, picture)
        }
        let info = element(0x1549A966, element(0x2AD7B1, [0x0F, 0x42, 0x40]))
        return Data(header + element(0x18538067,
                                     info + element(0x1654AE6B, video + audio) + element(0x1F43B675, cluster)))
    }

    private static func open(audioPackets: Int) throws -> Demuxer {
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: film(audioPackets: audioPackets)), formatHint: "matroska")
        return demuxer
    }

    @Test("both head walks reach the picture behind the audio", .timeLimit(.minutes(3)), arguments: [0, 1006, 3000])
    func reachesThePicture(audioPackets: Int) throws {
        let converted = try Self.open(audioPackets: audioPackets)
        defer { converted.close() }
        #expect(HDR10PlusDolbyVisionPolicy.headCarriesHDR10Plus(
            demuxer: converted, videoStreamIndex: converted.videoStreamIndex))
        // The peek hands every packet back.
        var packets = 0
        while let packet = try converted.readPacket() {
            packets += 1
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&owned)
        }
        #expect(packets == audioPackets + 2)

        let forced = try Self.open(audioPackets: audioPackets)
        defer { forced.close() }
        #expect(ForcedDolbyVisionHDR10Plus.headCarriesHDR10Plus(
            demuxer: forced, streamIndex: forced.videoStreamIndex))
    }
}
