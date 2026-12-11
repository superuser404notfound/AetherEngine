import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

@Suite("HDR10+ strip: only the ST 2094-40 messages go", .timeLimit(.minutes(3)))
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

    // MARK: - Several messages in one SEI unit

    /// One SEI unit holding `messages` in order, with 0xFF-extended type and size bytes where needed.
    private static func seiUnit(_ messages: [(type: Int, payload: [UInt8])], hevc: Bool = true) -> [UInt8] {
        func extended(_ value: Int) -> [UInt8] { Array(repeating: 0xFF, count: value / 255) + [UInt8(value % 255)] }
        let body: [UInt8] = messages.flatMap { extended($0.type) + extended($0.payload.count) + $0.payload }
        let header: [UInt8] = hevc ? [0x4E, 0x01] : [0x06]
        return header + escaped(body + [0x80])
    }

    /// Mastering display colour volume: zero runs force emulation prevention bytes.
    private static let masteringDisplay = (type: 137, payload: [UInt8](
        [0x00, 0x00, 0x01, 0x33, 0xC3, 0x50, 0x00, 0x00, 0x02, 0x9A, 0x3D, 0x13,
         0x00, 0x00, 0x03, 0x84, 0x3D, 0x13, 0x40, 0x42, 0x00, 0x98, 0x96, 0x80]))
    private static let contentLightLevel = (type: 144, payload: [UInt8]([0x03, 0xE8, 0x01, 0x90]))
    /// A53 closed captions: a registered T.35 payload too (provider 0x0031, "GA94"), which is not HDR10+.
    private static let captions = (type: 4, payload: [UInt8]([0xB5, 0x00, 0x31, 0x47, 0x41, 0x39, 0x34, 0x03, 0xC1, 0xFF, 0xFC, 0x94, 0x2C, 0xFF]))
    /// Over 255 bytes, so its size takes an 0xFF extension byte.
    private static let longUnregistered = (type: 5, payload: [UInt8](repeating: 0x22, count: 300))

    @Test("Strip keeps the other messages of a mixed SEI unit, length-prefixed", arguments: [1, 2, 4])
    func stripMixedUnit(width: Int) {
        let plus = (type: 4, payload: Self.t35())
        let mixed = Self.seiUnit([Self.masteringDisplay, plus, Self.captions, Self.contentLightLevel, Self.longUnregistered])
        let kept = Self.seiUnit([Self.masteringDisplay, Self.captions, Self.contentLightLevel, Self.longUnregistered])
        guard width > 1 || mixed.count < 256 else { return }
        let withPlus = Self.lp([Self.aud, mixed, Self.rpu, Self.slice], width: width)
        let expected = Self.lp([Self.aud, kept, Self.rpu, Self.slice], width: width)
        #expect(Self.carries(withPlus, framing: .lengthPrefixed(size: width)))
        let p = Self.packet(withPlus); defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
        let removed = HDR10PlusMetadataScan.stripHDR10Plus(p, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: width))
        #expect(Self.contents(p) == expected)
        #expect(removed == withPlus.count - expected.count)
        #expect(!Self.carries(Self.contents(p), framing: .lengthPrefixed(size: width)))
    }

    @Test("Strip keeps the other messages of a mixed SEI unit, H.264 Annex B")
    func stripMixedUnitH264() {
        let plus = (type: 4, payload: Self.t35())
        let plusOnly = Self.seiUnit([plus], hevc: false)
        let mixed = Self.seiUnit([Self.captions, plus, Self.contentLightLevel], hevc: false)
        let kept = Self.seiUnit([Self.captions, Self.contentLightLevel], hevc: false)
        let idr: [UInt8] = [0x65, 0x88, 0x84, 0x21]
        for four in [false, true] {
            let withPlus = Self.annexB([plusOnly, mixed, idr], fourBytes: four)
            let p = Self.packet(withPlus); defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
            HDR10PlusMetadataScan.stripHDR10Plus(p, codecID: AV_CODEC_ID_H264, framing: .annexB)
            #expect(Self.contents(p) == Self.annexB([kept, idr], fourBytes: four))
            #expect(!Self.carries(Self.contents(p), framing: .annexB, codec: AV_CODEC_ID_H264))
        }
    }

    @Test("A unit with only non-HDR10+ T.35 messages is left byte-for-byte")
    func stripLeavesCaptions() {
        let bytes = Self.lp([Self.aud, Self.seiUnit([Self.masteringDisplay, Self.captions]), Self.slice])
        let p = Self.packet(bytes); defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
        #expect(HDR10PlusMetadataScan.stripHDR10Plus(p, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: 4)) == 0)
        #expect(Self.contents(p) == bytes)
    }

    @Test("A malformed packet passes unchanged")
    func stripLeavesMalformed() {
        // A message whose declared size runs past the unit.
        let overrun: [UInt8] = [0x4E, 0x01] + Self.escaped([4, 200] + Self.t35() + [0x80])
        // A valid HDR10+ unit followed by a length prefix that runs past the packet.
        let truncated = Self.lp([Self.sei(Self.t35()), Self.slice]) + [0x00, 0x00, 0x00, 0x40, 0x26]
        for bytes in [Self.lp([overrun, Self.slice]), truncated] {
            let p = Self.packet(bytes); defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
            #expect(HDR10PlusMetadataScan.stripHDR10Plus(p, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: 4)) == 0)
            #expect(Self.contents(p) == bytes)
        }
    }

    @Test("Escaping round-trips through the rewrite")
    func escapeRoundTrip() {
        let rbsp: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x02, 0x00, 0x00, 0x03, 0x00, 0x00, 0x04, 0x80]
        let escaped = HDR10PlusMetadataScan.escapeRBSP(rbsp)
        #expect(escaped == Self.escaped(rbsp))
        #expect(escaped.withUnsafeBufferPointer { HDR10PlusMetadataScan.unescapeRBSP($0[...]) } == rbsp)
    }

    @Test("Trailing zero bytes inside a length-prefixed SEI unit are not read as messages")
    func trailingZerosInsideTheLength() {
        let plus = (type: 4, payload: Self.t35())
        let mixed = Self.seiUnit([Self.masteringDisplay, plus]) + [0x00, 0x00]
        let kept = Self.seiUnit([Self.masteringDisplay])
        let p = Self.packet(Self.lp([Self.aud, mixed, Self.slice]))
        defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
        HDR10PlusMetadataScan.stripHDR10Plus(p, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: 4))
        #expect(Self.contents(p) == Self.lp([Self.aud, kept, Self.slice]))
    }

    @Test("A hdr10PlusHandling correction forgets the HDR10+ the outgoing session saw")
    @MainActor
    func correctionForgetsEvidence() throws {
        let engine = try AetherEngine()
        engine.sourceCarriesHDR10PlusMetadata = true
        engine.sourceVideoFormat = .hdr10Plus
        engine.routeVideoFormat = .hdr10Plus
        engine.videoFormat = .hdr10Plus
        engine.forgetHDR10PlusEvidence()
        #expect(!engine.sourceCarriesHDR10PlusMetadata)
        #expect(engine.sourceVideoFormat == .hdr10)
        #expect(engine.routeVideoFormat == .hdr10)
        #expect(engine.videoFormat == .hdr10)
        engine.routeVideoFormat = .dolbyVision
        engine.forgetHDR10PlusEvidence()
        #expect(engine.routeVideoFormat == .dolbyVision)
    }

    @Test("LoadOptions defaults to keeping HDR10+")
    func optionDefault() {
        #expect(LoadOptions().hdr10PlusHandling == .keep)
        #expect(LoadOptions(hdr10PlusHandling: .strip).hdr10PlusHandling == .strip)
    }
}
