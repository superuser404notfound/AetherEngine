import Testing
import AetherLibavcodec
@testable import AetherEngine

// AE#1269: an IPTV feed switched from HEVC 1080p50 to H.264 720p25 on the same PID and connection. The
// producer kept writing the new slices into the hvc1 track, so the picture froze on the last HEVC frame
// while audio went on. The access units below are the real parameter sets of the reporter's two encodes
// (hevc_videotoolbox 1920x1080, libx264 1280x720), each followed by the head of its IDR slice.
@Suite("Live same-PID codec switch (AE#1269)", .timeLimit(.minutes(3)))
struct LiveCodecSwitchTests {

    static let hevcVPS: [UInt8] = hex("40010c01ffff016000000300b00000030000030078170240")
    static let hevcSPS: [UInt8] = hex("420101016000000300b00000030000030078a003c0801107cb8817b916452ffcb9fc4feb016a04040401")
    static let hevcPPS: [UInt8] = hex("4401c072f05324")
    static let hevcIDR: [UInt8] = hex("2801af30221a3cb1280b245f")
    static let hevcTrail: [UInt8] = hex("0201d001ac418088607607105087")

    static let h264SPS: [UInt8] = hex("6764001facd9405005bb016a04040a800000030080000019078c18cb")
    static let h264PPS: [UInt8] = hex("68efbcb0")
    static let h264IDR: [UInt8] = hex("6588840015ffe4ff05e0fef43b3d39ff")

    static func annexB(_ nals: [[UInt8]]) -> [UInt8] {
        nals.flatMap { [0, 0, 0, 1] + $0 }
    }

    static func hex(_ string: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            bytes.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return bytes
    }

    static func switchConfig(from codec: AVCodecID, _ nals: [[UInt8]])
        -> HLSSegmentProducer.ReconstructedVideoConfig? {
        let unit = annexB(nals)
        return unit.withUnsafeBufferPointer { HLSSegmentProducer.liveCodecSwitch(from: codec, accessUnit: $0) }
    }

    @Test("The HEVC SPS reads as 1920x1080 after its conformance window")
    func hevcDimensions() {
        let size = HEVCParameterSets.dimensions(fromSPS: Self.hevcSPS)
        #expect(size?.width == 1920)
        #expect(size?.height == 1080)
    }

    @Test("An H.264 IDR on an HEVC track is a switch to H.264 with its own size and parameter sets")
    func hevcToH264() throws {
        let config = try #require(Self.switchConfig(
            from: AV_CODEC_ID_HEVC, [[0x09, 0xF0], Self.h264SPS, Self.h264PPS, Self.h264IDR]))
        #expect(config.codec == AV_CODEC_ID_H264)
        #expect(config.width == 1280)
        #expect(config.height == 720)
        #expect(config.extradata == Self.annexB([Self.h264SPS, Self.h264PPS]))
    }

    @Test("An HEVC IRAP with VPS, SPS and PPS on an H.264 track is a switch to HEVC")
    func h264ToHEVC() throws {
        let config = try #require(Self.switchConfig(
            from: AV_CODEC_ID_H264,
            [[0x46, 0x01, 0x50], Self.hevcVPS, Self.hevcSPS, Self.hevcPPS, Self.hevcIDR]))
        #expect(config.codec == AV_CODEC_ID_HEVC)
        #expect(config.width == 1920)
        #expect(config.height == 1080)
        #expect(config.extradata == Self.annexB([Self.hevcVPS, Self.hevcSPS, Self.hevcPPS]))
    }

    @Test("The parameter sets every keyframe repeats in the track's own codec are no switch")
    func sameCodecIsNoSwitch() {
        #expect(Self.switchConfig(from: AV_CODEC_ID_HEVC,
                                  [Self.hevcVPS, Self.hevcSPS, Self.hevcPPS, Self.hevcIDR]) == nil)
        #expect(Self.switchConfig(from: AV_CODEC_ID_H264,
                                  [Self.h264SPS, Self.h264PPS, Self.h264IDR]) == nil)
    }

    @Test("A new codec's frame that is not a random access point waits for one")
    func nonRandomAccessIsNoSwitch() {
        // HEVC parameter sets over a trailing picture: a decoder cannot start there.
        #expect(Self.switchConfig(from: AV_CODEC_ID_H264,
                                  [Self.hevcVPS, Self.hevcSPS, Self.hevcPPS, Self.hevcTrail]) == nil)
        // An HEVC IRAP without its VPS cannot build an hvcC.
        #expect(Self.switchConfig(from: AV_CODEC_ID_H264,
                                  [Self.hevcSPS, Self.hevcPPS, Self.hevcIDR]) == nil)
    }

    @Test("Another codec is never asked: MPEG-2 start codes read as an H.264 SPS, PPS and IDR")
    func otherCodecsAreNeverAsked() {
        #expect(Self.switchConfig(from: AV_CODEC_ID_MPEG2VIDEO,
                                  [Self.h264SPS, Self.h264PPS, Self.h264IDR]) == nil)
        #expect(Self.switchConfig(from: AV_CODEC_ID_MPEG2VIDEO,
                                  [Self.hevcVPS, Self.hevcSPS, Self.hevcPPS, Self.hevcIDR]) == nil)
    }

    @Test("A track without the programme's signaling takes its codec's plain tag, one with it keeps the route's")
    func sampleEntryTag() {
        // HEVC programme to H.264, and an H.264 ad creative on an HEVC programme.
        #expect(HLSSegmentProducer.videoCodecTag(sourceOverride: "hvc1", reconstructedCodec: AV_CODEC_ID_H264,
                                                 dropsProgramSignaling: true) == "avc1")
        #expect(HLSSegmentProducer.videoCodecTag(sourceOverride: "avc1", reconstructedCodec: AV_CODEC_ID_HEVC,
                                                 dropsProgramSignaling: true) == "hvc1")
        // Back to HEVC on a Dolby Vision route: the rebuilt init carries no DV record, so no dvh1.
        #expect(HLSSegmentProducer.videoCodecTag(sourceOverride: "dvh1", reconstructedCodec: AV_CODEC_ID_HEVC,
                                                 dropsProgramSignaling: true) == "hvc1")
        // A same-PID SPS change in the source codec keeps the route's tag.
        #expect(HLSSegmentProducer.videoCodecTag(sourceOverride: "avc1", reconstructedCodec: AV_CODEC_ID_H264,
                                                 dropsProgramSignaling: false) == "avc1")
        #expect(HLSSegmentProducer.videoCodecTag(sourceOverride: "hvc1", reconstructedCodec: nil,
                                                 dropsProgramSignaling: false) == "hvc1")
    }

    @Test("A rebuilt live producer registers its own init when the session init no longer describes its segments")
    func rebuiltProducerInit() {
        // The session's first producer always writes init.mp4.
        #expect(!HLSSegmentProducer.firstInitIsVersioned(isLive: true, sessionHasInit: false,
                                                          versionInEffect: 0, joinedOnCodecChange: true))
        // Rebuilt on the session's codec with no rotation behind it: init.mp4 still holds.
        #expect(!HLSSegmentProducer.firstInitIsVersioned(isLive: true, sessionHasInit: true,
                                                          versionInEffect: 0, joinedOnCodecChange: false))
        // Rebuilt after the channel changed codec, or while a versioned init is in effect.
        #expect(HLSSegmentProducer.firstInitIsVersioned(isLive: true, sessionHasInit: true,
                                                         versionInEffect: 0, joinedOnCodecChange: true))
        #expect(HLSSegmentProducer.firstInitIsVersioned(isLive: true, sessionHasInit: true,
                                                         versionInEffect: 2, joinedOnCodecChange: false))
        // VOD restarts never rotate inits.
        #expect(!HLSSegmentProducer.firstInitIsVersioned(isLive: false, sessionHasInit: true,
                                                          versionInEffect: 2, joinedOnCodecChange: true))
    }
}
