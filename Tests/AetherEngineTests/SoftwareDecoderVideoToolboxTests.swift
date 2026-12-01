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
