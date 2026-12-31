import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

@Suite("Software decoder hands H.264 and HEVC to VideoToolbox only when the host asks")
struct SoftwareDecoderVideoToolboxTests {

    @Test("only H.264 and HEVC, only when preferred, never for a single-threaded still decode")
    func whoGoesToVideoToolbox() {
        #expect(SoftwareVideoDecoder.usesVideoToolbox(preferred: true, codecID: AV_CODEC_ID_H264, singleThreaded: false))
        #expect(SoftwareVideoDecoder.usesVideoToolbox(preferred: true, codecID: AV_CODEC_ID_HEVC, singleThreaded: false))
        #expect(!SoftwareVideoDecoder.usesVideoToolbox(preferred: false, codecID: AV_CODEC_ID_H264, singleThreaded: false))
        #expect(!SoftwareVideoDecoder.usesVideoToolbox(preferred: true, codecID: AV_CODEC_ID_MPEG2VIDEO, singleThreaded: false))
        #expect(!SoftwareVideoDecoder.usesVideoToolbox(preferred: true, codecID: AV_CODEC_ID_AV1, singleThreaded: false))
        #expect(!SoftwareVideoDecoder.usesVideoToolbox(preferred: true, codecID: AV_CODEC_ID_HEVC, singleThreaded: true))
    }

    /// The routing sends H.264 4:4:4 to this path on tvOS because the hardware decoder took 33.5 s to show
    /// it; the hwaccel must not hand it back to that decoder there.
    @Test("H.264 4:2:2 and 4:4:4 stay on the CPU where the native path cannot show them", arguments: [122, 244, 44, 244 | 0x800])
    func nonStandardChromaStaysOnTheCPU(_ profile: Int32) {
        #expect(!SoftwareVideoDecoder.usesVideoToolbox(
            preferred: true, codecID: AV_CODEC_ID_H264, singleThreaded: false, h264Profile: profile,
            nativeRendersNon420H264: false))
        #expect(SoftwareVideoDecoder.usesVideoToolbox(
            preferred: true, codecID: AV_CODEC_ID_H264, singleThreaded: false, h264Profile: profile,
            nativeRendersNon420H264: true, nativeRenders444H264: true))
        #expect(SoftwareVideoDecoder.usesVideoToolbox(
            preferred: true, codecID: AV_CODEC_ID_H264, singleThreaded: false, h264Profile: 100,
            nativeRendersNon420H264: false))
        #expect(SoftwareVideoDecoder.usesVideoToolbox(
            preferred: true, codecID: AV_CODEC_ID_HEVC, singleThreaded: false, h264Profile: profile,
            nativeRendersNon420H264: false))
    }

    /// libavcodec only enables hardware for HEVC, so a refused config record would open Apple's software
    /// HEVC decoder through the hwaccel, which is slower than libavcodec and never trips the fallback.
    @Test("HEVC VideoToolbox refused a hardware session for stays on the CPU")
    func refusedHEVCStaysOnTheCPU() {
        #expect(!SoftwareVideoDecoder.usesVideoToolbox(
            preferred: true, codecID: AV_CODEC_ID_HEVC, singleThreaded: false, hevcHardwareRefused: true))
        #expect(SoftwareVideoDecoder.usesVideoToolbox(
            preferred: true, codecID: AV_CODEC_ID_H264, singleThreaded: false, hevcHardwareRefused: true))
    }

    /// x264 writes High 4:4:4 Predictive for lossless 4:2:0, so the pixel format decides over the profile.
    @Test("a 4:2:0 picture under a 4:4:4 profile number still goes to VideoToolbox")
    func pixelFormatOverridesTheProfile() {
        #expect(SoftwareVideoDecoder.usesVideoToolbox(
            preferred: true, codecID: AV_CODEC_ID_H264, singleThreaded: false, h264Profile: 244,
            pixelFormat: AV_PIX_FMT_YUV420P.rawValue, nativeRendersNon420H264: false))
        #expect(!SoftwareVideoDecoder.usesVideoToolbox(
            preferred: true, codecID: AV_CODEC_ID_H264, singleThreaded: false, h264Profile: 100,
            pixelFormat: AV_PIX_FMT_YUV422P10LE.rawValue, nativeRendersNon420H264: false))
    }

    @Test("the decoder leaves VideoToolbox only after repeated failures and before any hardware frame")
    func whenItLeaves() {
        let limit = SoftwareVideoDecoder.videoToolboxFailuresBeforeSoftware
        #expect(SoftwareVideoDecoder.leavesVideoToolbox(chosen: true, framesFromIt: 0, failures: limit))
        #expect(!SoftwareVideoDecoder.leavesVideoToolbox(chosen: true, framesFromIt: 0, failures: limit - 1))
        #expect(!SoftwareVideoDecoder.leavesVideoToolbox(chosen: true, framesFromIt: 1, failures: limit))
        #expect(!SoftwareVideoDecoder.leavesVideoToolbox(chosen: false, framesFromIt: 0, failures: limit))
    }

    @Test("the option is off by default")
    func offByDefault() {
        #expect(LoadOptions().softwarePathHardwareDecode == false)
    }
}
