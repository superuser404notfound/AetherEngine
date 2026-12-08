import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

@Suite("VideoPacketMetadata: the Dolby Vision RPU and HDR10+ payload a packet carries", .timeLimit(.minutes(3)))
struct VideoPacketMetadataTests {
    private static let header: [UInt8] = [0xB5, 0x00, 0x3C, 0x00, 0x01, 0x04]

    /// A minimal valid ST 2094-40 body (one window, no grids, no tone mapping), as in HDR10PlusMetadataScanTests.
    private static func t35() -> [UInt8] {
        var bits: [UInt8] = []
        func write(_ value: Int, _ width: Int) { for s in (0..<width).reversed() { bits.append(UInt8((value >> s) & 1)) } }
        write(0, 8); write(1, 2); write(500, 27); write(0, 1)
        for v in [17000, 16000, 15000, 12000] { write(v, 17) }
        write(1, 4); write(50, 7); write(10000, 17); write(100, 10); write(0, 1); write(0, 1); write(0, 1)
        let bytes = stride(from: 0, to: bits.count, by: 8).map { start in
            (0..<8).reduce(UInt8(0)) { b, i in (b << 1) | (start + i < bits.count ? bits[start + i] : 0) }
        }
        return header + bytes
    }

    private static func escaped(_ rbsp: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [], zeros = 0
        for b in rbsp {
            if zeros >= 2, b <= 3 { out.append(3); zeros = 0 }
            out.append(b); zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    private static func sei(_ payload: [UInt8], type: Int = 4, hevc: Bool = true) -> [UInt8] {
        let h: [UInt8] = hevc ? [0x4E, 0x01] : [0x06]
        return h + escaped([UInt8(type), UInt8(payload.count)] + payload + [0x80])
    }

    private static let aud: [UInt8] = [0x46, 0x01, 0x50]
    private static let slice: [UInt8] = [0x26, 0x01, 0xAF, 0x10, 0x22, 0x33, 0x44]          // IDR_W_RADL
    private static let rpu: [UInt8] = [0x7C, 0x01, 0x19, 0x08, 0x09, 0x0A, 0x55, 0x80]      // UNSPEC62

    private static func lp(_ nals: [[UInt8]], width: Int = 4) -> [UInt8] {
        nals.flatMap { nal in (0..<width).reversed().map { UInt8(truncatingIfNeeded: nal.count >> ($0 * 8)) } + nal }
    }
    private static func annexB(_ nals: [[UInt8]], fourBytes: Bool) -> [UInt8] {
        nals.flatMap { (fourBytes ? [0, 0, 0, 1] : [0, 0, 1]) + $0 }
    }

    /// An AVPacket holding `bytes`; freed by the caller.
    private static func packet(_ bytes: [UInt8]) -> UnsafeMutablePointer<AVPacket> {
        let p = av_packet_alloc()!
        _ = av_new_packet(p, Int32(bytes.count))
        bytes.withUnsafeBytes { _ = memcpy(p.pointee.data, $0.baseAddress, bytes.count) }
        return p
    }

    @Test("The Dolby Vision RPU unit is extracted with its NAL header")
    func extractRPU() {
        for framing in [VideoNALFraming.lengthPrefixed(size: 4), .annexB] {
            let nals = [Self.aud, Self.sei(Self.t35()), Self.slice, Self.rpu]
            let bytes = framing == .annexB ? Self.annexB(nals, fourBytes: true) : Self.lp(nals)
            let p = Self.packet(bytes); defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
            #expect(VideoPacketMetadataExtract.doviRPU(p, codecID: AV_CODEC_ID_HEVC, framing: framing) == Data(Self.rpu))
            #expect(VideoPacketMetadataExtract.doviRPU(p, codecID: AV_CODEC_ID_H264, framing: framing) == nil)
            let payload = HDR10PlusMetadataScan.coreMediaPayload(p, codecID: AV_CODEC_ID_HEVC, framing: framing)
            #expect(payload == Data(Self.t35()))
        }
        let none = Self.packet(Self.lp([Self.aud, Self.slice])); defer { var q: UnsafeMutablePointer<AVPacket>? = none; av_packet_free(&q) }
        #expect(VideoPacketMetadataExtract.doviRPU(none, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: 4)) == nil)
    }

}
