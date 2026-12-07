import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// `AetherEngine.dynamicRangeState`: the dynamic range the mounted route puts on the display, so a host
/// can pick SDR, HDR or Dolby Vision subtitle brightness without re-deriving the engine's route.
///
/// The Dolby Vision cases run the real chain a load runs: the format clamp against the session's display
/// table (with `.baseLayerOnly` taking Dolby Vision out of it when the base layer is presentable), the
/// route `CodecRoutePolicy` resolves for the same source, and the route format the two compose into.
@Suite("Route-driven dynamic range state")
struct RouteDrivenDynamicRangeStateTests {

    // MARK: - Harness

    /// An `AVCodecParameters` carrying a DOVI configuration record, freed with the test.
    private final class DVCodecpar {
        let ptr: UnsafeMutablePointer<AVCodecParameters>
        let profile: Int
        let compat: Int

        init(profile: UInt8, blCompatibilityID: UInt8,
             trc: AVColorTransferCharacteristic = AVCOL_TRC_SMPTE2084,
             matrix: AVColorSpace = AVCOL_SPC_BT2020_NCL,
             primaries: AVColorPrimaries = AVCOL_PRI_BT2020) {
            self.profile = Int(profile)
            self.compat = Int(blCompatibilityID)
            ptr = avcodec_parameters_alloc()
            ptr.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            ptr.pointee.codec_id = AV_CODEC_ID_HEVC
            ptr.pointee.width = 3840
            ptr.pointee.height = 2160
            ptr.pointee.level = 153
            ptr.pointee.color_primaries = primaries
            ptr.pointee.color_trc = trc
            ptr.pointee.color_space = matrix
            let size = MemoryLayout<AVDOVIDecoderConfigurationRecord>.size
            guard let sd = av_packet_side_data_new(
                &ptr.pointee.coded_side_data, &ptr.pointee.nb_coded_side_data,
                AV_PKT_DATA_DOVI_CONF, size, 0
            ) else {
                fatalError("could not attach a DOVI configuration record")
            }
            memset(sd.pointee.data, 0, size)
            sd.pointee.data.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { rec in
                rec.pointee.dv_version_major = 1
                rec.pointee.dv_profile = profile
                rec.pointee.dv_level = 6
                rec.pointee.rpu_present_flag = 1
                rec.pointee.el_present_flag = profile == 7 ? 1 : 0
                rec.pointee.bl_present_flag = 1
                rec.pointee.dv_bl_signal_compatibility_id = blCompatibilityID
            }
        }

        deinit {
            var p: UnsafeMutablePointer<AVCodecParameters>? = ptr
            avcodec_parameters_free(&p)
        }
    }

    private static let dvDisplay = DisplayCapabilities(
        supportsHDR: true, supportsDolbyVision: true, supportsHDR10: true, supportsHLG: true)
    private static let hdr10Display = DisplayCapabilities(
        supportsHDR: true, supportsDolbyVision: false, supportsHDR10: true, supportsHLG: true)

    /// The loopback route format a load composes for `par`, the way `loadSession` and `loadNative` do.
    private static func loopbackFormat(
        _ par: DVCodecpar,
        display: DisplayCapabilities = dvDisplay,
        handling: DolbyVisionHandling
    ) throws -> VideoFormat {
        let codecpar = par.ptr.pointee
        let presentsBaseLayer = handling == .baseLayerOnly
            && VideoRoutingPolicy.dolbyVisionBaseLayerIsPresentable(
                codecID: codecpar.codec_id,
                dvProfile: par.profile,
                dvBlCompatID: par.compat,
                colorTransfer: codecpar.color_trc,
                colorMatrix: codecpar.color_space)
        let clamped = AetherEngine.effectiveVideoFormat(
            detected: .dolbyVision, baseTransfer: codecpar.color_trc,
            capabilities: presentsBaseLayer ? display.withoutDolbyVision() : display)
        let route = try HLSVideoEngine(
            url: URL(fileURLWithPath: "/dev/null"),
            dvModeAvailable: display.supportsDolbyVision,
            dolbyVisionHandling: handling
        ).resolveCodecRoute(codecpar: UnsafePointer(par.ptr))
        return AetherEngine.loopbackRouteVideoFormat(
            clampedFormat: clamped, servedRange: route.videoRange, sourceCarriesHDR10Plus: false)
    }

    private static func genuineProfile5() -> DVCodecpar {
        DVCodecpar(profile: 5, blCompatibilityID: 0,
                   trc: AVCOL_TRC_UNSPECIFIED, matrix: AVCOL_SPC_UNSPECIFIED, primaries: AVCOL_PRI_UNSPECIFIED)
    }

    /// The state an iOS / macOS loopback session publishes for a route format.
    private static func edrState(_ routeFormat: VideoFormat) -> VideoDynamicRangeState? {
        AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: routeFormat, presentedFormat: routeFormat,
            panelNeedsConfirmation: false, hdrSentToPanel: true, hdrRefusedByDisplay: false)
    }

    // MARK: - Loopback route format

    @Test("A genuine Profile 5 stays Dolby Vision under .baseLayerOnly: it has no base layer to present")
    func genuineProfile5StaysDolbyVision() throws {
        let format = try Self.loopbackFormat(Self.genuineProfile5(), handling: .baseLayerOnly)
        #expect(format == .dolbyVision)
        #expect(Self.edrState(format) == .confirmed(.dolbyVision))
    }

    @Test("Profile 7 and 8.1 under .baseLayerOnly report their HDR10 base layer",
          arguments: [(UInt8(7), UInt8(6)), (UInt8(8), UInt8(1))])
    func hdr10BaseLayer(profile: UInt8, compat: UInt8) throws {
        let format = try Self.loopbackFormat(DVCodecpar(profile: profile, blCompatibilityID: compat),
                                             handling: .baseLayerOnly)
        #expect(format == .hdr10)
        #expect(Self.edrState(format) == .confirmed(.hdr10))
    }

    @Test("Profile 8.1 on a display without Dolby Vision reports its HDR10 base layer")
    func profile81OnHDR10Display() throws {
        let format = try Self.loopbackFormat(DVCodecpar(profile: 8, blCompatibilityID: 1),
                                             display: Self.hdr10Display, handling: .automatic)
        #expect(format == .hdr10)
    }

    @Test("Profile 8.4 under .baseLayerOnly reports its HLG base layer")
    func profile84BaseLayer() throws {
        let format = try Self.loopbackFormat(
            DVCodecpar(profile: 8, blCompatibilityID: 4, trc: AVCOL_TRC_ARIB_STD_B67),
            handling: .baseLayerOnly)
        #expect(format == .hlg)
    }

    @Test("Profile 8.2 is SDR: the route strips its record and serves the Rec.709 base, on every display",
          arguments: [DolbyVisionHandling.automatic, .baseLayerOnly])
    func profile82IsSDR(handling: DolbyVisionHandling) throws {
        for display in [Self.dvDisplay, Self.hdr10Display] {
            let par = DVCodecpar(profile: 8, blCompatibilityID: 2, trc: AVCOL_TRC_BT709,
                                 matrix: AVCOL_SPC_BT709, primaries: AVCOL_PRI_BT709)
            // The clamp alone gets this wrong (it has no Profile 8.2 term): the route is what says SDR.
            #expect(AetherEngine.effectiveVideoFormat(
                detected: .dolbyVision, baseTransfer: AVCOL_TRC_BT709, capabilities: display) != .sdr)
            let format = try Self.loopbackFormat(par, display: display, handling: handling)
            #expect(format == .sdr)
            #expect(Self.edrState(format) == .confirmed(.sdr))
            #expect(AetherEngine.dynamicRangeState(
                route: .loopback, routeFormat: format, presentedFormat: .sdr,
                panelNeedsConfirmation: true, hdrSentToPanel: true, hdrRefusedByDisplay: false)
                == .confirmed(.sdr))
        }
    }

    @Test("Profile 8.1 on a Dolby Vision display stays Dolby Vision")
    func profile81OnDVDisplay() throws {
        let format = try Self.loopbackFormat(DVCodecpar(profile: 8, blCompatibilityID: 1), handling: .automatic)
        #expect(format == .dolbyVision)
    }

    // MARK: - HDR10+

    @Test("HDR10+ upgrades an HDR10 route format, confirmed and unconfirmed alike")
    func hdr10PlusUpgrade() {
        let route = AetherEngine.loopbackRouteVideoFormat(
            clampedFormat: .hdr10, servedRange: .pq, sourceCarriesHDR10Plus: true)
        #expect(route == .hdr10Plus)
        #expect(Self.edrState(route) == .confirmed(.hdr10Plus))
        // tvOS, panel still unproven while the HDR10+ master plays.
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: route, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: true, hdrRefusedByDisplay: false)
            == .unconfirmedSent(.hdr10Plus))
        // tvOS, panel proven: `videoFormat` carries the same upgrade.
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: route, presentedFormat: .hdr10Plus,
            panelNeedsConfirmation: true, hdrSentToPanel: true, hdrRefusedByDisplay: false)
            == .confirmed(.hdr10Plus))
        // Dolby Vision and HLG have no HDR10 base for the payload to describe.
        #expect(AetherEngine.loopbackRouteVideoFormat(
            clampedFormat: .dolbyVision, servedRange: .pq, sourceCarriesHDR10Plus: true) == .dolbyVision)
        #expect(AetherEngine.loopbackRouteVideoFormat(
            clampedFormat: .hlg, servedRange: .hlg, sourceCarriesHDR10Plus: true) == .hlg)
    }

    @Test("A late T.35 detection moves the published state of a mounted HDR10 route")
    @MainActor
    func lateHDR10PlusDetectionMovesState() throws {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        engine.routeVideoFormat = .hdr10
        engine.videoFormat = .hdr10
        let before = engine.dynamicRangeState
        engine.handleHDR10PlusDetected()
        #expect(engine.routeVideoFormat == .hdr10Plus)
        #expect(engine.dynamicRangeState.videoFormat == .hdr10Plus)
        #expect(before.videoFormat == .hdr10)
        engine.stop()
    }

    // MARK: - Remote bypass

    @Test("A remote bypass session publishes the item's own range, confirmed, as it updates")
    func remoteBypassFollowsItem() {
        for presented in [VideoFormat.sdr, .hdr10, .hlg, .dolbyVision] {
            for panelNeedsConfirmation in [false, true] {
                #expect(AetherEngine.dynamicRangeState(
                    route: .remoteBypass, routeFormat: .sdr, presentedFormat: presented,
                    panelNeedsConfirmation: panelNeedsConfirmation, hdrSentToPanel: false,
                    hdrRefusedByDisplay: false) == .confirmed(presented))
            }
        }
    }

    // MARK: - tvOS panel confirmation

    @Test("tvOS: an HDR master on an unproven panel is unconfirmed, then confirmed when the panel answers",
          arguments: [VideoFormat.hdr10, .dolbyVision])
    func unprovenPanelThenConfirmed(format: VideoFormat) {
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: true, hdrRefusedByDisplay: false)
            == .unconfirmedSent(format))
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: format,
            panelNeedsConfirmation: true, hdrSentToPanel: true, hdrRefusedByDisplay: false)
            == .confirmed(format))
    }

    @Test("tvOS: a display refusal of the HDR master turns an unconfirmed state into confirmed SDR",
          arguments: [VideoFormat.hdr10, .dolbyVision])
    func displayRefusalConfirmsSDR(format: VideoFormat) {
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: true, hdrRefusedByDisplay: false)
            == .unconfirmedSent(format))
        // After the fallback: media playlist, refusal latched, the route still `.loopback`.
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: false, hdrRefusedByDisplay: true)
            == .confirmed(.sdr))
        // The refusal wins on every platform.
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: format,
            panelNeedsConfirmation: false, hdrSentToPanel: false, hdrRefusedByDisplay: true)
            == .confirmed(.sdr))
    }

    @Test("tvOS: an HDR source routed media-direct to an unproven panel sends no HDR and is SDR")
    func mediaDirectOnUnprovenPanelIsSDR() {
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: .hdr10, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: false, hdrRefusedByDisplay: false)
            == .confirmed(.sdr))
    }

    @Test("A display refusal on a mounted loopback session republishes confirmed SDR")
    @MainActor
    func engineRefusalRepublishes() throws {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        engine.routeVideoFormat = .dolbyVision
        engine.videoFormat = .dolbyVision
        #expect(engine.dynamicRangeState == .confirmed(.dolbyVision))
        engine.masterRefusedByDisplay = true
        engine.recomputeDynamicRangeState()
        #expect(engine.dynamicRangeState == .confirmed(.sdr))
        #expect(engine.videoRoute == .loopback)
        engine.stop()
    }

    // MARK: - Software

    @Test("The software route reports the decoded transfer, and Dolby Vision only with an RPU attached")
    func softwareRouteFormat() {
        #expect(AetherEngine.softwareRouteVideoFormat(
            transfer: AVCOL_TRC_SMPTE2084, attachesDolbyVisionRPU: false) == .hdr10)
        #expect(AetherEngine.softwareRouteVideoFormat(
            transfer: AVCOL_TRC_SMPTE2084, attachesDolbyVisionRPU: true) == .dolbyVision)
        #expect(AetherEngine.softwareRouteVideoFormat(
            transfer: AVCOL_TRC_ARIB_STD_B67, attachesDolbyVisionRPU: false) == .hlg)
        #expect(AetherEngine.softwareRouteVideoFormat(
            transfer: AVCOL_TRC_BT709, attachesDolbyVisionRPU: false) == .sdr)
        #expect(AetherEngine.hdr10PlusUpgradedFormat(AetherEngine.softwareRouteVideoFormat(
            transfer: AVCOL_TRC_SMPTE2084, attachesDolbyVisionRPU: false)) == .hdr10Plus)
        #expect(AetherEngine.dynamicRangeState(
            route: .software, routeFormat: .hdr10, presentedFormat: .hdr10,
            panelNeedsConfirmation: false, hdrSentToPanel: false, hdrRefusedByDisplay: false) == .confirmed(.hdr10))
        // tvOS: a panel in SDR tone-maps the layer.
        #expect(AetherEngine.dynamicRangeState(
            route: .software, routeFormat: .hdr10, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: false, hdrRefusedByDisplay: false) == .confirmed(.sdr))
    }

    // MARK: - Reset

    @Test("A rebuild in progress (no route) leaves the state alone; an audio session is SDR")
    func noneAndAudio() {
        #expect(AetherEngine.dynamicRangeState(
            route: .none, routeFormat: .hdr10, presentedFormat: .hdr10,
            panelNeedsConfirmation: false, hdrSentToPanel: true, hdrRefusedByDisplay: false) == nil)
        #expect(AetherEngine.dynamicRangeState(
            route: .audio, routeFormat: .hdr10, presentedFormat: .hdr10,
            panelNeedsConfirmation: false, hdrSentToPanel: true, hdrRefusedByDisplay: false) == .confirmed(.sdr))
    }

    @Test("stop() resets the state to confirmed SDR")
    @MainActor
    func stopResets() throws {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        engine.routeVideoFormat = .hlg
        engine.videoFormat = .hlg
        #expect(engine.dynamicRangeState.videoFormat == .hlg)
        engine.stop()
        #expect(engine.dynamicRangeState == .confirmed(.sdr))
        #expect(engine.routeVideoFormat == .sdr)
    }

    @Test("A new load starts from confirmed SDR, not the previous session's state")
    @MainActor
    func newLoadResets() async throws {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        engine.routeVideoFormat = .dolbyVision
        engine.videoFormat = .dolbyVision
        #expect(engine.dynamicRangeState.videoFormat == .dolbyVision)
        _ = try? await engine.load(url: URL(fileURLWithPath: "/nonexistent/dynamic-range-reset.mkv"),
                                   options: LoadOptions(autoplay: false))
        #expect(engine.dynamicRangeState == .confirmed(.sdr))
        #expect(engine.routeVideoFormat == .sdr)
        engine.stop()
    }
}
