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


    // MARK: - Why the producer reads the packet before the pump changes it

    private static func free(_ p: UnsafeMutablePointer<AVPacket>) { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
    private static let trail: [UInt8] = [0x02, 0x01, 0xAA, 0xBB, 0xCC]                     // TRAIL_R, no RPU

    @Test("A frame without an RPU reads nil before the gap fill, which would give it the previous one")
    func gapReadsNil() throws {
        var filler = DoviRpuGapFiller(framing: .lengthPrefixed(size: 4))
        let first = Self.packet(Self.lp([Self.slice, Self.rpu])); defer { Self.free(first) }
        #expect(filler.process(first, isKeyframe: true) == .hasRPU)

        let gap = Self.packet(Self.lp([Self.trail])); defer { Self.free(gap) }
        let asRead = VideoPacketMetadataExtract.doviRPU(gap, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: 4))
        #expect(asRead == nil)
        #expect(filler.process(gap, isKeyframe: false) == .filled)
        let afterFill = VideoPacketMetadataExtract.doviRPU(gap, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: 4))
        #expect(afterFill == Data(Self.rpu))
    }

    @Test("A Profile 7 RPU reads as the file carries it before the 8.1 conversion rewrites it")
    func profile7ReadsUnconverted() throws {
        let p7 = DoviRpuGuardTests.craft(pieces: [[.polynomial], [.mmr], [.mmr]], residual: .fel)
        let el: [UInt8] = [0x7E, 0x01, 0xCC]                                                    // UNSPEC63, the EL
        let pkt = Self.packet(Self.lp([Self.trail, p7, el])); defer { Self.free(pkt) }
        let asRead = VideoPacketMetadataExtract.doviRPU(pkt, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: 4))
        #expect(asRead == Data(p7))
        #expect(DoviRpuConverter.convertPacketToProfile81(pkt, framing: .lengthPrefixed(size: 4)))
        let converted = try #require(VideoPacketMetadataExtract.doviRPU(pkt, codecID: AV_CODEC_ID_HEVC, framing: .lengthPrefixed(size: 4)))
        #expect(converted != Data(p7))
    }

    @Test("Under the FEL fold the RPU kept at read time survives the conversion, and a frame without one reads nil")
    func keptRPUSurvivesFold() throws {
        let fel = DoviRpuGuardTests.craft(pieces: [[.polynomial], [.mmr], [.mmr]], residual: .fel)
        let el: [UInt8] = [0x7E, 0x01, 0xCC]
        let framing = VideoNALFraming.lengthPrefixed(size: 4)
        let pkt = Self.packet(Self.lp([Self.trail, fel, el])); defer { Self.free(pkt) }
        #expect(VideoPacketMetadataExtract.takeSourceRPU(pkt) == .untouched)                    // never tagged
        VideoPacketMetadataExtract.tagSourceRPU(pkt, codecID: AV_CODEC_ID_HEVC, framing: framing)
        #expect(DoviRpuConverter.convertPacketToProfile81KeepingMapping(pkt, framing: framing, rewrite: nil))
        #expect(VideoPacketMetadataExtract.doviRPU(pkt, codecID: AV_CODEC_ID_HEVC, framing: framing) != Data(fel))
        #expect(VideoPacketMetadataExtract.takeSourceRPU(pkt) == .kept(Data(fel)))
        #expect(VideoPacketMetadataExtract.takeSourceRPU(pkt) == .untouched)                    // taken once
        #expect(pkt.pointee.opaque_ref == nil)

        let gap = Self.packet(Self.lp([Self.trail])); defer { Self.free(gap) }
        VideoPacketMetadataExtract.tagSourceRPU(gap, codecID: AV_CODEC_ID_HEVC, framing: framing)
        #expect(VideoPacketMetadataExtract.takeSourceRPU(gap) == .kept(nil))
    }

    @Test("A packet the fold read before the observer was installed is marked, so its converted RPU is never reported")
    func foldedUnreadIsSkipped() throws {
        let fel = DoviRpuGuardTests.craft(pieces: [[.polynomial], [.mmr], [.mmr]], residual: .fel)
        let el: [UInt8] = [0x7E, 0x01, 0xCC]
        let framing = VideoNALFraming.lengthPrefixed(size: 4)
        let pkt = Self.packet(Self.lp([Self.trail, fel, el])); defer { Self.free(pkt) }
        VideoPacketMetadataExtract.markFoldedUnread(pkt)
        #expect(DoviRpuConverter.convertPacketToProfile81KeepingMapping(pkt, framing: framing, rewrite: nil))
        #expect(VideoPacketMetadataExtract.takeSourceRPU(pkt) == .foldedUnread)
        #expect(VideoPacketMetadataExtract.takeSourceRPU(pkt) == .untouched)                   // taken once
        #expect(pkt.pointee.opaque == nil)
    }
}
