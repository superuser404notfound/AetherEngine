import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

@Suite("HDR10+ strip: only the ST 2094-40 units go", .timeLimit(.minutes(3)))
struct HDR10PlusStripTests {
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
    private static let unregisteredSEI = sei(Array(repeating: 0x11, count: 20), type: 5)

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
    private static func contents(_ p: UnsafeMutablePointer<AVPacket>) -> [UInt8] {
        Array(UnsafeBufferPointer(start: p.pointee.data, count: Int(p.pointee.size)))
    }
    private static func carries(_ bytes: [UInt8], framing: VideoNALFraming, codec: AVCodecID = AV_CODEC_ID_HEVC) -> Bool {
        bytes.withUnsafeBufferPointer {
            HDR10PlusMetadataScan.bytesCarryHDR10Plus($0.baseAddress, size: $0.count, codecID: codec, framing: framing)
        }
    }

    @Test("Strip removes only the HDR10+ SEI unit, length-prefixed", arguments: [1, 2, 4])
    func stripLengthPrefixed(width: Int) {
        let withPlus = Self.lp([Self.aud, Self.sei(Self.t35()), Self.unregisteredSEI, Self.rpu, Self.slice], width: width)
        let expected = Self.lp([Self.aud, Self.unregisteredSEI, Self.rpu, Self.slice], width: width)
        #expect(Self.carries(withPlus, framing: .lengthPrefixed(size: width)))
        let p = Self.packet(withPlus); defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
        let removed = HDR10PlusMetadataScan.stripHDR10Plus(p, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: width))
        #expect(removed == withPlus.count - expected.count)
        #expect(Self.contents(p) == expected)
        #expect(!Self.carries(Self.contents(p), framing: .lengthPrefixed(size: width)))
    }

    @Test("Strip removes only the HDR10+ SEI unit, Annex B with 3- and 4-byte start codes")
    func stripAnnexB() {
        for four in [false, true] {
            for codec in [AV_CODEC_ID_HEVC, AV_CODEC_ID_H264] {
                let hevc = codec == AV_CODEC_ID_HEVC
                let plus = Self.sei(Self.t35(), hevc: hevc)
                let other = hevc ? Self.slice : [0x65, 0x88, 0x84, 0x21]
                let withPlus = Self.annexB([plus, other], fourBytes: four)
                let p = Self.packet(withPlus); defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
                HDR10PlusMetadataScan.stripHDR10Plus(p, codecID: codec, framing: .annexB)
                #expect(Self.contents(p) == Self.annexB([other], fourBytes: four))
                #expect(!Self.carries(Self.contents(p), framing: .annexB, codec: codec))
            }
        }
    }

    @Test("A packet without HDR10+ is left byte-for-byte")
    func stripLeavesOtherSEI() {
        let bytes = Self.lp([Self.aud, Self.unregisteredSEI, Self.slice])
        let p = Self.packet(bytes); defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
        #expect(HDR10PlusMetadataScan.stripHDR10Plus(p, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: 4)) == 0)
        #expect(Self.contents(p) == bytes)
    }

    @Test("Strip drops HDR10+ packet side data")
    func stripSideData() {
        let p = Self.packet(Self.lp([Self.slice])); defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
        _ = av_packet_new_side_data(p, AV_PKT_DATA_DYNAMIC_HDR10_PLUS, 16)
        var size = 0
        #expect(av_packet_get_side_data(p, AV_PKT_DATA_DYNAMIC_HDR10_PLUS, &size) != nil)
        HDR10PlusMetadataScan.stripHDR10Plus(p, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: 4))
        #expect(av_packet_get_side_data(p, AV_PKT_DATA_DYNAMIC_HDR10_PLUS, &size) == nil)
    }

    @Test("LoadOptions defaults to keeping HDR10+")
    func optionDefault() {
        #expect(LoadOptions().hdr10PlusHandling == .keep)
    }
}
