#if DolbyVisionFelCurves
import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
import AetherLibavformat
@testable import AetherEngine

/// AE#1233: the fold's base-layer decoder opens from the keyframe's in-band VPS, SPS and PPS when the
/// stream's configuration record cannot open a session, as a Profile 7 `hev1` MP4 whose `hvcC` lists no
/// parameter sets does (`sessionCreationFailed(-4)`, and no scene fitted).
@Suite("FEL fold base-layer parameter sets", .timeLimit(.minutes(3)))
struct FelFoldBaseLayerParameterSetsTests {

    typealias B = HEVCSyntheticBitstream

    private static func packet(_ bytes: [UInt8]) throws -> UnsafeMutablePointer<AVPacket> {
        let packet = try #require(trackedPacketAlloc())
        try #require(av_new_packet(packet, Int32(bytes.count)) >= 0)
        bytes.withUnsafeBytes { _ = memcpy(packet.pointee.data, $0.baseAddress, bytes.count) }
        return packet
    }

    private static let vps = B.nal(type: 32, rbsp: [0x0C, 0x01, 0xFF, 0xFF])

    @Test("AE#1233: a Profile 7 keyframe's base-layer sets are found past the enhancement layer's own")
    func baseLayerSetsInKeyframe() throws {
        let baseSPS = B.sps(pocLsbBits: 8)
        let basePPS = B.pps()
        let unit = B.accessUnit([
            Self.vps, baseSPS, basePPS,
            B.slice(type: B.T.idrWRADL, pocLsb: 0, pocLsbBits: 8),
            B.wrappedEL(Self.vps), B.wrappedEL(B.sps(id: 1, pocLsbBits: 6)), B.wrappedEL(B.pps(id: 1, spsID: 1)),
            B.wrappedEL(B.slice(type: B.T.idrWRADL, pocLsb: 0, pocLsbBits: 6)),
        ])
        var keyframe: UnsafeMutablePointer<AVPacket>? = try Self.packet(unit)
        defer { trackedPacketFree(&keyframe) }
        let sets = FelCurveLookahead.inBandBaseParameterSets(in: try #require(keyframe), framing: .lengthPrefixed(size: 4))
        #expect(sets == [Self.vps, baseSPS, basePPS])
        #expect(FelCurveLookahead.inBandBaseParameterSets(in: try #require(keyframe), framing: .annexB) == nil,
                "open(parameterSets:) decodes 4-byte length-prefixed NALs only")
    }

    @Test("AE#1233: a picture without all three base-layer sets gives none")
    func incompleteSets() throws {
        let unit = B.accessUnit([
            Self.vps, B.sps(pocLsbBits: 8),
            B.slice(type: B.T.trailR, pocLsb: 1, pocLsbBits: 8),
            B.wrappedEL(B.pps()),
        ])
        var picture: UnsafeMutablePointer<AVPacket>? = try Self.packet(unit)
        defer { trackedPacketFree(&picture) }
        #expect(FelCurveLookahead.inBandBaseParameterSets(in: try #require(picture), framing: .lengthPrefixed(size: 4)) == nil)
    }

    @Test("AE#1233: every distinct PPS of the base layer is kept, a repeated one once")
    func severalPictureParameterSets() throws {
        let sps = B.sps(pocLsbBits: 8)
        let pps0 = B.pps()
        let pps1 = B.pps(id: 1)
        let unit = B.accessUnit([
            Self.vps, sps, pps0, pps1, pps0,
            B.slice(type: B.T.idrWRADL, pocLsb: 0, pocLsbBits: 8),
        ])
        var keyframe: UnsafeMutablePointer<AVPacket>? = try Self.packet(unit)
        defer { trackedPacketFree(&keyframe) }
        let sets = FelCurveLookahead.inBandBaseParameterSets(in: try #require(keyframe), framing: .lengthPrefixed(size: 4))
        #expect(sets == [Self.vps, sps, pps0, pps1])
    }

    @Test("AE#1233: when both routes fail, the open-failure text names both errors")
    func bothRoutesNameBothErrors() {
        let failure = FelCurveLookahead.BaseOpenFailure.bothRoutes(
            record: VideoDecoderError.sessionCreationFailed(status: -4),
            inBand: VideoDecoderError.sessionCreationFailed(status: -12911))
        let text = "\(failure)"
        #expect(text.contains("configuration record: sessionCreationFailed(status: -4)"))
        #expect(text.contains("in-band parameter sets: sessionCreationFailed(status: -12911)"))
    }

    /// The real-clip case: a FEL Matroska clip turned into the failing shape in memory. Its `hvcC` keeps the
    /// 22-byte header with `numOfArrays = 0`, and its VPS, SPS and PPS move in-band to every keyframe, which is
    /// how the failing MP4s carry them.
    @Test("AE#1233: scenes fit when the hvcC has no parameter sets and the keyframes carry them",
          .enabled(if: HeavyDualLayerSuites.DoviFelRealFileTests.available("fel-clip-a.mkv"),
                   HeavyDualLayerSuites.DoviFelRealFileTests.needsClips))
    func foldsWithEmptyConfigurationRecord() throws {
        let demuxer = Demuxer()
        try demuxer.open(url: HeavyDualLayerSuites.DoviFelRealFileTests.url("fel-clip-a.mkv"))
        defer { demuxer.close() }
        let index = Int32(demuxer.videoStreamIndex)
        let stream = try #require(demuxer.stream(at: index))
        let inBand = try Self.moveParameterSetsInBand(stream)
        let lookahead = FelCurveLookahead(videoStreamIndex: index, stream: stream, framing: .lengthPrefixed(size: 4))
        var videoRead = 0
        while videoRead < 600, let packet = try lookahead.next(read: {
            guard let p = try demuxer.readPacket() else { return nil }
            guard p.pointee.stream_index == index else { return p }
            videoRead += 1
            guard p.pointee.flags & AV_PKT_FLAG_KEY != 0 else { return p }
            return try Self.prepending(inBand, to: p)
        }) {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&p)
        }
        lookahead.reset()
        #expect(lookahead.isFolding == true)
        #expect(lookahead.scenesFitted >= 2, "fits after the first reopen through the latched in-band sets")
        #expect(lookahead.scenesFailed == 0)
        #expect(lookahead.state == .active)
    }

    /// Replaces the stream's `hvcC` with its header and no arrays; returns the parameter-set NALs it listed.
    private static func moveParameterSetsInBand(_ stream: UnsafeMutablePointer<AVStream>) throws -> [[UInt8]] {
        let parameters = try #require(stream.pointee.codecpar)
        let size = Int(parameters.pointee.extradata_size)
        let old = try #require(parameters.pointee.extradata)
        let record = [UInt8](UnsafeBufferPointer(start: old, count: size))
        try #require(record.count > 23 && record[0] == 1)
        var nals: [[UInt8]] = []
        var at = 23
        for _ in 0..<Int(record[22]) {
            try #require(at + 3 <= record.count)
            let count = Int(record[at + 1]) << 8 | Int(record[at + 2])
            at += 3
            for _ in 0..<count {
                try #require(at + 2 <= record.count)
                let length = Int(record[at]) << 8 | Int(record[at + 1])
                at += 2
                try #require(at + length <= record.count)
                nals.append(Array(record[at..<(at + length)]))
                at += length
            }
        }
        try #require(nals.count >= 3)
        let empty = Array(record[..<22]) + [0]
        let extradata = try #require(av_mallocz(empty.count + Int(AV_INPUT_BUFFER_PADDING_SIZE))?
            .assumingMemoryBound(to: UInt8.self))
        extradata.update(from: empty, count: empty.count)
        av_free(old)
        parameters.pointee.extradata = extradata
        parameters.pointee.extradata_size = Int32(empty.count)
        return nals
    }

    /// A copy of `packet` with `nals` in front, 4-byte length-prefixed; `packet` is freed.
    private static func prepending(_ nals: [[UInt8]],
                                   to packet: UnsafeMutablePointer<AVPacket>) throws -> UnsafeMutablePointer<AVPacket> {
        var original: UnsafeMutablePointer<AVPacket>? = packet
        defer { trackedPacketFree(&original) }
        var bytes = B.accessUnit(nals)
        bytes += UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size))
        let copy = try Self.packet(bytes)
        try #require(av_packet_copy_props(copy, packet) >= 0)
        return copy
    }
}
#endif
