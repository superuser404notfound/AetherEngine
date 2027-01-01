import Testing
import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// An HEVC source whose Dolby Vision profile no Apple decoder takes still carries an ordinary base layer
/// when its record says so. Measured on an Apple TV 4K with a 2160p50 Matroska file declaring profile 2,
/// compatibility 4: the engine refused it, and the base layer plays everywhere else.
@Suite("Dolby Vision profiles without a route play their compatible base layer")
struct UnroutedDolbyVisionProfileBaseLayerTests {

    private final class HEVCDVCodecpar {
        let ptr: UnsafeMutablePointer<AVCodecParameters>

        init(profile: UInt8, compatibility: UInt8, baseLayer: UInt8 = 1, trc: AVColorTransferCharacteristic) {
            ptr = avcodec_parameters_alloc()
            ptr.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            ptr.pointee.codec_id = AV_CODEC_ID_HEVC
            ptr.pointee.width = 3840
            ptr.pointee.height = 2160
            ptr.pointee.profile = 2
            ptr.pointee.level = 153
            ptr.pointee.color_primaries = AVCOL_PRI_BT2020
            ptr.pointee.color_trc = trc
            ptr.pointee.color_space = AVCOL_SPC_BT2020_NCL
            let size = MemoryLayout<AVDOVIDecoderConfigurationRecord>.size
            guard let sd = av_packet_side_data_new(
                &ptr.pointee.coded_side_data, &ptr.pointee.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF, size, 0
            ) else { fatalError("could not attach a DOVI configuration record") }
            memset(sd.pointee.data, 0, size)
            sd.pointee.data.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { rec in
                rec.pointee.dv_version_major = 1
                rec.pointee.dv_profile = profile
                rec.pointee.dv_level = 9
                rec.pointee.rpu_present_flag = 1
                rec.pointee.bl_present_flag = baseLayer
                rec.pointee.dv_bl_signal_compatibility_id = compatibility
            }
        }

        deinit {
            var p: UnsafeMutablePointer<AVCodecParameters>? = ptr
            avcodec_parameters_free(&p)
        }
    }

    private static func route(_ par: HEVCDVCodecpar, dvDisplay: Bool) throws -> HLSVideoEngine.CodecRoute {
        try HLSVideoEngine(url: URL(fileURLWithPath: "/dev/null"), dvModeAvailable: dvDisplay)
            .resolveCodecRoute(codecpar: UnsafePointer(par.ptr))
    }

    @Test("a compatible base layer is served as plain hvc1", arguments: [true, false])
    func baseLayerPlays(dvDisplay: Bool) throws {
        for (compatibility, trc, range) in [(UInt8(1), AVCOL_TRC_SMPTE2084, HLSVideoRange.pq),
                                            (2, AVCOL_TRC_BT709, .sdr),
                                            (4, AVCOL_TRC_ARIB_STD_B67, .hlg),
                                            (4, AVCOL_TRC_BT2020_10, .hlg),
                                            (1, AVCOL_TRC_UNSPECIFIED, .pq)] {
            let r = try Self.route(HEVCDVCodecpar(profile: 2, compatibility: compatibility, trc: trc), dvDisplay: dvDisplay)
            #expect(r.codecTagOverride == "hvc1")
            #expect(r.videoRange == range)
            #expect(r.supplementalCodecs == nil)
            #expect(r.doviConfig == .strip)
            #expect(!r.convertP7ToProfile81)
            #expect(r.dvVariant == .none)
            let named: AVColorTransferCharacteristic = range == .hlg ? AVCOL_TRC_ARIB_STD_B67 : AVCOL_TRC_SMPTE2084
            #expect(r.recordTransfer == (range == .sdr || trc == named ? nil : named))
        }
    }

    private static func isRefusal(_ error: any Error, compatibility: Int) -> Bool {
        guard case HLSVideoEngine.HLSVideoEngineError.unsupportedDVProfile(profile: 2, compatID: compatibility) = error
        else { return false }
        return true
    }

    @Test("without a compatible base layer the profile is still refused")
    func noBaseLayerIsRefused() {
        #expect {
            try Self.route(HEVCDVCodecpar(profile: 2, compatibility: 0, trc: AVCOL_TRC_SMPTE2084), dvDisplay: true)
        } throws: { Self.isRefusal($0, compatibility: 0) }
        #expect {
            try Self.route(HEVCDVCodecpar(profile: 2, compatibility: 4, baseLayer: 0, trc: AVCOL_TRC_ARIB_STD_B67), dvDisplay: true)
        } throws: { Self.isRefusal($0, compatibility: 4) }
    }

    /// The load reads the format the display is asked for off the stream. Dolby Vision there asked a
    /// Dolby Vision display for a mode the plain `hvc1` route never serves.
    @Test("the load reports and requests the base layer's format, not Dolby Vision")
    func formatIsTheBaseLayers() throws {
        func format(_ par: HEVCDVCodecpar) throws -> VideoFormat {
            let context = try #require(avformat_alloc_context())
            defer { avformat_free_context(context) }
            let stream = try #require(avformat_new_stream(context, nil))
            #expect(avcodec_parameters_copy(stream.pointee.codecpar, par.ptr) >= 0)
            return AetherEngine.detectVideoFormat(stream: stream)
        }
        #expect(try format(HEVCDVCodecpar(profile: 2, compatibility: 4, trc: AVCOL_TRC_BT2020_10)) == .hlg)
        #expect(try format(HEVCDVCodecpar(profile: 2, compatibility: 1, trc: AVCOL_TRC_UNSPECIFIED)) == .hdr10)
        #expect(try format(HEVCDVCodecpar(profile: 2, compatibility: 2, trc: AVCOL_TRC_BT709)) == .sdr)
        // Refused, and the routed profiles, still read as what they are.
        #expect(try format(HEVCDVCodecpar(profile: 2, compatibility: 0, trc: AVCOL_TRC_SMPTE2084)) == .dolbyVision)
        for profile in [UInt8(5), 7, 8, 20] {
            #expect(try format(HEVCDVCodecpar(profile: profile, compatibility: 1, trc: AVCOL_TRC_SMPTE2084)) == .dolbyVision)
        }
    }
}
