import Testing
import Foundation
import Combine
import AetherLibavcodec
import AetherLibavformat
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
             codecID: AVCodecID = AV_CODEC_ID_HEVC,
             trc: AVColorTransferCharacteristic = AVCOL_TRC_SMPTE2084,
             matrix: AVColorSpace = AVCOL_SPC_BT2020_NCL,
             primaries: AVColorPrimaries = AVCOL_PRI_BT2020) {
            self.profile = Int(profile)
            self.compat = Int(blCompatibilityID)
            ptr = avcodec_parameters_alloc()
            ptr.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            ptr.pointee.codec_id = codecID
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
    /// `masterBrandServed` false is the session after a startup or display fallback left the primary master.
    private static func loopbackFormat(
        _ par: DVCodecpar,
        display: DisplayCapabilities = dvDisplay,
        handling: DolbyVisionHandling,
        masterBrandServed: Bool = true
    ) throws -> VideoFormat {
        let codecpar = par.ptr.pointee
        let baseLayerPresentable = VideoRoutingPolicy.dolbyVisionBaseLayerIsPresentable(
            codecID: codecpar.codec_id,
            dvProfile: par.profile,
            dvBlCompatID: par.compat,
            colorTransfer: codecpar.color_trc,
            colorMatrix: codecpar.color_space)
        let presentsBaseLayer = handling == .baseLayerOnly && baseLayerPresentable
        let clamped = AetherEngine.effectiveVideoFormat(
            detected: .dolbyVision, baseTransfer: codecpar.color_trc,
            capabilities: presentsBaseLayer ? display.withoutDolbyVision() : display)
        let route = try HLSVideoEngine(
            url: URL(fileURLWithPath: "/dev/null"),
            dvModeAvailable: display.supportsDolbyVision,
            dolbyVisionHandling: handling
        ).resolveCodecRoute(codecpar: UnsafePointer(par.ptr))
        // The same rebuild-time clamp a probe-less reload composes must match the load's own.
        #expect(AetherEngine.rebuildClampedVideoFormat(
            sourceFormat: .dolbyVision, baseTransfer: codecpar.color_trc, dolbyVisionHandling: handling,
            baseLayerPresentable: baseLayerPresentable, capabilities: display) == clamped)
        return AetherEngine.loopbackRouteVideoFormat(
            clampedFormat: clamped, servedRange: route.videoRange,
            dolbyVisionNeedsMasterBrand: route.supplementalCodecs != nil,
            masterBrandServed: masterBrandServed, sourceCarriesHDR10Plus: false)
    }

    private static func genuineProfile5() -> DVCodecpar {
        DVCodecpar(profile: 5, blCompatibilityID: 0,
                   trc: AVCOL_TRC_UNSPECIFIED, matrix: AVCOL_SPC_UNSPECIFIED, primaries: AVCOL_PRI_UNSPECIFIED)
    }

    /// The state an iOS / macOS loopback session publishes for a route format.
    private static func edrState(_ routeFormat: VideoFormat) -> VideoDynamicRangeState? {
        AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: routeFormat, presentedFormat: routeFormat,
            panelNeedsConfirmation: false, hdrSentToPanel: true)
    }

    // MARK: - Loopback route format

    @Test("A genuine Profile 5 stays Dolby Vision under .baseLayerOnly: it has no base layer to present")
    func genuineProfile5StaysDolbyVision() throws {
        let format = try Self.loopbackFormat(Self.genuineProfile5(), handling: .baseLayerOnly)
        #expect(format == .dolbyVision)
        #expect(Self.edrState(format) == .confirmed(.dolbyVision))
    }

    @Test("A genuine Profile 5 on a display without Dolby Vision reports the HDR10 AVPlayer tone-maps it to",
          arguments: [DolbyVisionHandling.automatic, .baseLayerOnly])
    func genuineProfile5OnHDR10Display(handling: DolbyVisionHandling) throws {
        let format = try Self.loopbackFormat(Self.genuineProfile5(), display: Self.hdr10Display, handling: handling)
        #expect(format == .hdr10)
        #expect(Self.edrState(format) == .confirmed(.hdr10))
    }

    // MARK: - Startup and display fallbacks

    @Test("A cross-compatible Dolby Vision off the primary master reports its base layer",
          arguments: [(UInt8(8), UInt8(1), VideoFormat.hdr10), (UInt8(7), UInt8(6), .hdr10),
                      (UInt8(8), UInt8(4), .hlg)])
    func crossCompatibleOffMasterIsBaseLayer(profile: UInt8, compat: UInt8, base: VideoFormat) throws {
        let par = DVCodecpar(profile: profile, blCompatibilityID: compat,
                             trc: base == .hlg ? AVCOL_TRC_ARIB_STD_B67 : AVCOL_TRC_SMPTE2084)
        #expect(try Self.loopbackFormat(par, handling: .automatic) == .dolbyVision)
        // The reduced master and the media playlist both drop SUPPLEMENTAL-CODECS, which is what engaged it.
        #expect(try Self.loopbackFormat(par, handling: .automatic, masterBrandServed: false) == base)
    }

    @Test("A Profile 5 carries Dolby Vision in its sample entry and keeps it off the primary master")
    func profile5KeepsDolbyVisionOffMaster() throws {
        #expect(try Self.loopbackFormat(Self.genuineProfile5(), handling: .automatic, masterBrandServed: false)
                == .dolbyVision)
    }

    @Test("A Profile 8.1 an AirPlay receiver mounts as the media playlist reports its HDR10 base")
    func airPlayMediaPlaylistDropsDolbyVisionBrand() throws {
        let par = DVCodecpar(profile: 8, blCompatibilityID: 1)
        // The receiver refused this HDR master before: it is handed `media.m3u8` while the session still
        // serves the primary master locally (`servingMasterPlaylist` stays true).
        let refused = AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: true, sourceIsHDR: true, receiverRefusedHDRMaster: true)
        #expect(refused == .media)
        #expect(!AirPlayPlaylistDecision.carriesSubtitleRenditions(refused))
        #expect(try Self.loopbackFormat(par, handling: .automatic,
                                        masterBrandServed: AirPlayPlaylistDecision.carriesSubtitleRenditions(refused))
                == .hdr10)
        // A receiver offered the primary master keeps the brand and the Dolby Vision it engages.
        let offered = AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: true, sourceIsHDR: true, receiverRefusedHDRMaster: false)
        #expect(try Self.loopbackFormat(par, handling: .automatic,
                                        masterBrandServed: AirPlayPlaylistDecision.carriesSubtitleRenditions(offered))
                == .dolbyVision)
    }

    @Test("tvOS: a proven panel after a startup fallback reports the route's base layer, not the load's clamp")
    func provenPanelAfterFallbackFollowsRoute() {
        // `videoFormat` is still the load's `.dolbyVision`; the mounted media playlist serves the HDR10 base.
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: .hdr10, presentedFormat: .dolbyVision,
            panelNeedsConfirmation: true, hdrSentToPanel: false)
            == .confirmed(.hdr10))
        // The reduced master is still a master: HDR10 sent, panel unproven.
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: .hdr10, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: true)
            == .unconfirmedSent(.hdr10))
    }

    @Test("Leaving the primary master republishes a cross-compatible Dolby Vision session as its base layer")
    @MainActor
    func leavingMasterRepublishesBaseLayer() throws {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        engine.routeVideoFormat = .dolbyVision
        engine.videoFormat = .dolbyVision
        #expect(engine.dynamicRangeState == .confirmed(.dolbyVision))
        engine.noteSessionLeftPrimaryMaster(servedRange: .pq, dolbyVisionNeedsMasterBrand: true)
        #expect(engine.routeVideoFormat == .hdr10)
        #expect(engine.dynamicRangeState == .confirmed(.hdr10))
        // An HDR10+ layer under the Dolby Vision is what the base then presents.
        engine.routeVideoFormat = .dolbyVision
        engine.sourceCarriesHDR10PlusMetadata = true
        engine.noteSessionLeftPrimaryMaster(servedRange: .pq, dolbyVisionNeedsMasterBrand: true)
        #expect(engine.dynamicRangeState == .confirmed(.hdr10Plus))
        // A Profile 5 needs no brand and stays.
        engine.sourceCarriesHDR10PlusMetadata = false
        engine.routeVideoFormat = .dolbyVision
        engine.noteSessionLeftPrimaryMaster(servedRange: .pq, dolbyVisionNeedsMasterBrand: false)
        #expect(engine.dynamicRangeState == .confirmed(.dolbyVision))
        engine.stop()
    }

    // MARK: - Rebuild

    @Test("A rebuild's clamp follows a dolbyVisionHandling correction instead of the load's cached one")
    func rebuildClampFollowsHandlingCorrection() {
        // Profile 8.1 on a Dolby Vision display: loaded `.automatic`, corrected to `.baseLayerOnly`.
        #expect(AetherEngine.rebuildClampedVideoFormat(
            sourceFormat: .dolbyVision, baseTransfer: AVCOL_TRC_SMPTE2084, dolbyVisionHandling: .automatic,
            baseLayerPresentable: true, capabilities: Self.dvDisplay) == .dolbyVision)
        let corrected = AetherEngine.rebuildClampedVideoFormat(
            sourceFormat: .dolbyVision, baseTransfer: AVCOL_TRC_SMPTE2084, dolbyVisionHandling: .baseLayerOnly,
            baseLayerPresentable: true, capabilities: Self.dvDisplay)
        #expect(corrected == .hdr10)
        #expect(Self.edrState(AetherEngine.loopbackRouteVideoFormat(
            clampedFormat: corrected, servedRange: .pq, sourceCarriesHDR10Plus: false)) == .confirmed(.hdr10))
        // The correction back restores Dolby Vision; a genuine Profile 5 ignores it.
        #expect(AetherEngine.rebuildClampedVideoFormat(
            sourceFormat: .dolbyVision, baseTransfer: AVCOL_TRC_UNSPECIFIED, dolbyVisionHandling: .baseLayerOnly,
            baseLayerPresentable: false, capabilities: Self.dvDisplay) == .dolbyVision)
        // Non-Dolby Vision sources pass through.
        #expect(AetherEngine.rebuildClampedVideoFormat(
            sourceFormat: .hdr10Plus, baseTransfer: AVCOL_TRC_SMPTE2084, dolbyVisionHandling: .baseLayerOnly,
            baseLayerPresentable: false, capabilities: Self.dvDisplay) == .hdr10Plus)
    }

    @Test("Remounting a route recomputes the state even when the route format is unchanged")
    @MainActor
    func remountRecomputesWithSameRouteFormat() throws {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        engine.routeVideoFormat = .dolbyVision
        engine.videoFormat = .dolbyVision
        #expect(engine.dynamicRangeState == .confirmed(.dolbyVision))
        // stopInternal's teardown drops the route; the state is left alone while it is rebuilt.
        engine.playbackBackend = .none
        #expect(engine.dynamicRangeState == .confirmed(.dolbyVision))
        // An input moves while the route is down (here the session's display table), with the same route
        // format; the remount reads it.
        engine.sessionObservedDisplayCaps = .onDemandEDRDisplay(hdrEligible: false)
        #expect(engine.dynamicRangeState == .confirmed(.dolbyVision))
        engine.playbackBackend = .native
        #expect(engine.routeVideoFormat == .dolbyVision)
        #expect(engine.dynamicRangeState == (AetherEngine.dynamicRangeNeedsPanelConfirmation
            ? .confirmed(.dolbyVision) : .confirmed(.sdr)))
        engine.stop()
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
                panelNeedsConfirmation: true, hdrSentToPanel: true)
                == .confirmed(.sdr))
        }
    }

    @Test("Profile 8.1 on a Dolby Vision display stays Dolby Vision")
    func profile81OnDVDisplay() throws {
        let format = try Self.loopbackFormat(DVCodecpar(profile: 8, blCompatibilityID: 1), handling: .automatic)
        #expect(format == .dolbyVision)
    }

    // MARK: - Disc title switch

    /// A video stream whose codec parameters are `par`'s, owned by `context`.
    private static func videoStream(
        in context: UnsafeMutablePointer<AVFormatContext>, copying par: UnsafePointer<AVCodecParameters>
    ) throws -> UnsafeMutablePointer<AVStream> {
        let stream = try #require(avformat_new_stream(context, nil))
        #expect(avcodec_parameters_copy(stream.pointee.codecpar, par) >= 0)
        return stream
    }

    @Test("A custom disc's title switch from an SDR title to an HDR10 one clamps on the new title")
    func titleSwitchTakesReopenedTitleInputs() throws {
        let context = try #require(avformat_alloc_context())
        defer { avformat_free_context(context) }
        let hdr10 = try #require(avcodec_parameters_alloc())
        defer { var p: UnsafeMutablePointer<AVCodecParameters>? = hdr10; avcodec_parameters_free(&p) }
        hdr10.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        hdr10.pointee.codec_id = AV_CODEC_ID_HEVC
        hdr10.pointee.color_trc = AVCOL_TRC_SMPTE2084
        hdr10.pointee.color_space = AVCOL_SPC_BT2020_NCL
        hdr10.pointee.color_primaries = AVCOL_PRI_BT2020
        let stream = try Self.videoStream(in: context, copying: hdr10)

        let inputs = try #require(AetherEngine.rebuildSourceInputs(titleChanged: true, reopenedVideoStream: stream))
        #expect(inputs.format == .hdr10)
        #expect(inputs.baseTransfer == AVCOL_TRC_SMPTE2084)
        #expect(inputs.dvProfile == nil)
        // The outgoing SDR title's cached clamp would keep the PQ route at `.confirmed(.sdr)`.
        let stale = AetherEngine.rebuildClampedVideoFormat(
            sourceFormat: .sdr, baseTransfer: AVCOL_TRC_BT709, dolbyVisionHandling: .automatic,
            baseLayerPresentable: false, capabilities: Self.dvDisplay)
        #expect(Self.edrState(AetherEngine.loopbackRouteVideoFormat(
            clampedFormat: stale, servedRange: .pq, sourceCarriesHDR10Plus: false)) == .confirmed(.sdr))
        let refreshed = AetherEngine.rebuildClampedVideoFormat(
            sourceFormat: inputs.format, baseTransfer: inputs.baseTransfer, dolbyVisionHandling: .automatic,
            baseLayerPresentable: inputs.baseLayerPresentable, capabilities: Self.dvDisplay)
        #expect(Self.edrState(AetherEngine.loopbackRouteVideoFormat(
            clampedFormat: refreshed, servedRange: .pq, sourceCarriesHDR10Plus: false)) == .confirmed(.hdr10))
    }

    @Test("A title switch reads a Dolby Vision title's record; a same-title rebuild keeps the cached inputs")
    func titleSwitchReadsDolbyVisionRecord() throws {
        let context = try #require(avformat_alloc_context())
        defer { avformat_free_context(context) }
        let par = DVCodecpar(profile: 8, blCompatibilityID: 1)
        let stream = try Self.videoStream(in: context, copying: par.ptr)

        let inputs = try #require(AetherEngine.rebuildSourceInputs(titleChanged: true, reopenedVideoStream: stream))
        #expect(inputs.format == .dolbyVision)
        #expect(inputs.dvProfile == 8)
        #expect(inputs.dvBLCompatID == 1)
        #expect(inputs.baseLayerPresentable)
        // An audio switch or a same-title reload reopens the same stream: nothing to take again.
        #expect(AetherEngine.rebuildSourceInputs(titleChanged: false, reopenedVideoStream: stream) == nil)
        // A title with no video stream reads the probe's no-video defaults, not the previous title's.
        #expect(AetherEngine.rebuildSourceInputs(titleChanged: true, reopenedVideoStream: nil)
                == AetherEngine.DynamicRangeSourceInputs(stream: nil))
        #expect(AetherEngine.DynamicRangeSourceInputs(stream: nil).format == .sdr)
    }

    @Test("Adopting a reopened title's inputs replaces the outgoing title's source state")
    @MainActor
    func adoptingTitleInputsReplacesSourceState() throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.sourceVideoFormat = .hdr10Plus
        engine.sourceCarriesHDR10PlusMetadata = true
        engine.sourceDVProfile = nil
        engine.sessionVideoBaseTransfer = AVCOL_TRC_SMPTE2084
        engine.sourceDolbyVisionRPUProfile = 7

        var inputs = AetherEngine.DynamicRangeSourceInputs(stream: nil)
        inputs.format = .dolbyVision
        inputs.baseTransfer = AVCOL_TRC_ARIB_STD_B67
        inputs.dvProfile = 8
        inputs.dvBLCompatID = 4
        inputs.baseLayerPresentable = true
        engine.adoptRebuildSourceInputs(inputs)

        #expect(engine.sourceVideoFormat == .dolbyVision)
        #expect(engine.sessionVideoBaseTransfer == AVCOL_TRC_ARIB_STD_B67)
        #expect(engine.sourceDVProfile == 8)
        #expect(engine.sourceDVBLCompatID == 4)
        #expect(engine.sourceDolbyVisionBaseLayerPresentable)
        // The HDR10+ evidence was the outgoing title's; the rebuilt session detects the new one's.
        #expect(!engine.sourceCarriesHDR10PlusMetadata)
        // Nor may the outgoing title's RPU reading correct the new title's record (AE#532).
        #expect(engine.sourceDolbyVisionRPUProfile == nil)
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
            panelNeedsConfirmation: true, hdrSentToPanel: true)
            == .unconfirmedSent(.hdr10Plus))
        // tvOS, panel proven: `videoFormat` carries the same upgrade.
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: route, presentedFormat: .hdr10Plus,
            panelNeedsConfirmation: true, hdrSentToPanel: true)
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

    @Test("A remote bypass session publishes the item's own range as it updates")
    func remoteBypassFollowsItem() {
        for presented in [VideoFormat.sdr, .hdr10, .hlg, .dolbyVision] {
            // iOS and macOS, or a tvOS panel the host asserts is in HDR: what the item carries.
            #expect(AetherEngine.dynamicRangeState(
                route: .remoteBypass, routeFormat: .sdr, presentedFormat: presented,
                panelNeedsConfirmation: false, hdrSentToPanel: false) == .confirmed(presented))
            #expect(AetherEngine.dynamicRangeState(
                route: .remoteBypass, routeFormat: .sdr, presentedFormat: presented,
                panelNeedsConfirmation: true, hdrSentToPanel: false, panelAssertedHDR: true) == .confirmed(presented))
            // tvOS: nothing on this route proves the panel took the HDR item.
            #expect(AetherEngine.dynamicRangeState(
                route: .remoteBypass, routeFormat: .sdr, presentedFormat: presented,
                panelNeedsConfirmation: true, hdrSentToPanel: false)
                == (presented == .sdr ? .confirmed(.sdr) : .unconfirmedSent(presented)))
            // A display not eligible for HDR gets the item tone-mapped.
            #expect(AetherEngine.dynamicRangeState(
                route: .remoteBypass, routeFormat: .sdr, presentedFormat: presented,
                panelNeedsConfirmation: false, hdrSentToPanel: false, displayShowsHDR: false) == .confirmed(.sdr))
        }
    }

    @Test("A late format write on a failed session keeps confirmed SDR")
    @MainActor
    func failedSessionIgnoresLateFormat() throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.playbackBackend = .native
        engine.routeVideoFormat = .hdr10
        engine.videoFormat = .hdr10
        #expect(engine.dynamicRangeState == .confirmed(.hdr10))
        engine.publishError(.sourceOpenFailed, "test")
        #expect(engine.dynamicRangeState == .confirmed(.sdr))
        engine.videoFormat = .dolbyVision
        engine.routeVideoFormat = .dolbyVision
        #expect(engine.dynamicRangeState == .confirmed(.sdr))
    }

    @Test("A route that left the primary master marks it, and a remount on the master clears it")
    @MainActor
    func leftPrimaryMasterFlag() throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.routeVideoFormat = .dolbyVision
        engine.noteSessionLeftPrimaryMaster(servedRange: .pq, dolbyVisionNeedsMasterBrand: true)
        #expect(engine.routeLeftPrimaryMaster)
        #expect(engine.routeVideoFormat == .hdr10)
        engine.stop()
        #expect(!engine.routeLeftPrimaryMaster)
    }

    // MARK: - tvOS panel confirmation

    @Test("tvOS: an HDR master on an unproven panel is unconfirmed, then confirmed when the panel answers",
          arguments: [VideoFormat.hdr10, .dolbyVision])
    func unprovenPanelThenConfirmed(format: VideoFormat) {
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: true)
            == .unconfirmedSent(format))
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: format,
            panelNeedsConfirmation: true, hdrSentToPanel: true)
            == .confirmed(format))
    }

    @Test("tvOS: a display refusal of the HDR master turns an unconfirmed state into confirmed SDR",
          arguments: [VideoFormat.hdr10, .dolbyVision])
    func displayRefusalConfirmsSDR(format: VideoFormat) {
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: true)
            == .unconfirmedSent(format))
        // After the fallback: media playlist on an unproven panel, the route still `.loopback`.
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: false)
            == .confirmed(.sdr))
        // A panel that proved HDR (a host assertion, AE#887, or the playback probe reading HDR after the
        // fallback) presents the media playlist's base layer.
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: format,
            panelNeedsConfirmation: true, hdrSentToPanel: false)
            == .confirmed(format))
        // A panel that engages HDR on demand took the master however it was presenting (AE#849): the
        // refusal was about the master, and the media fallback still reaches EDR.
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: format, presentedFormat: format,
            panelNeedsConfirmation: false, hdrSentToPanel: false)
            == .confirmed(format))
    }

    @Test("tvOS: an HDR source routed media-direct to an unproven panel sends no HDR and is SDR")
    func mediaDirectOnUnprovenPanelIsSDR() {
        #expect(AetherEngine.dynamicRangeState(
            route: .loopback, routeFormat: .hdr10, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: false)
            == .confirmed(.sdr))
    }

    @Test("A failure publishes confirmed SDR even while a route is still mounted")
    @MainActor
    func failurePublishesSDR() throws {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        engine.routeVideoFormat = .hdr10
        engine.videoFormat = .hdr10
        #expect(engine.dynamicRangeState == .confirmed(.hdr10))
        // The startup gate giving up, a failed rebuild: `publishError` is where every failure lands.
        engine.publishError(.reloadFailed, "Reload failed")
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
        // Profile 5 and AV1 10.0 declare no transfer.
        #expect(AetherEngine.softwareRouteVideoFormat(
            transfer: AVCOL_TRC_UNSPECIFIED, attachesDolbyVisionRPU: true) == .dolbyVision)
        #expect(AetherEngine.hdr10PlusUpgradedFormat(AetherEngine.softwareRouteVideoFormat(
            transfer: AVCOL_TRC_SMPTE2084, attachesDolbyVisionRPU: false)) == .hdr10Plus)
        #expect(AetherEngine.dynamicRangeState(
            route: .software, routeFormat: .hdr10, presentedFormat: .hdr10,
            panelNeedsConfirmation: false, hdrSentToPanel: false) == .confirmed(.hdr10))
        // tvOS: a panel in SDR tone-maps the layer.
        #expect(AetherEngine.dynamicRangeState(
            route: .software, routeFormat: .hdr10, presentedFormat: .sdr,
            panelNeedsConfirmation: true, hdrSentToPanel: false) == .confirmed(.sdr))
    }

    @Test("The software route's Dolby Vision follows the display table where one can be read")
    func softwareRouteDisplayClamp() {
        // tvOS / iOS table without Dolby Vision: the RPU frame presents its HDR10 base, like the loopback clamp.
        #expect(AetherEngine.softwareRouteDisplayFormat(
            .dolbyVision, displayCapabilities: Self.hdr10Display, perModeCapabilitiesObservable: true) == .hdr10)
        #expect(AetherEngine.softwareRouteDisplayFormat(
            .dolbyVision, displayCapabilities: Self.dvDisplay, perModeCapabilitiesObservable: true) == .dolbyVision)
        #expect(AetherEngine.softwareRouteDisplayFormat(
            .dolbyVision, baseTransfer: AVCOL_TRC_ARIB_STD_B67, displayCapabilities: Self.hdr10Display,
            perModeCapabilitiesObservable: true) == .hlg)
        // macOS has no per-mode table and its RPU still reaches the pixels (AE#515); no table is no evidence.
        #expect(AetherEngine.softwareRouteDisplayFormat(
            .dolbyVision, displayCapabilities: Self.hdr10Display, perModeCapabilitiesObservable: false) == .dolbyVision)
        #expect(AetherEngine.softwareRouteDisplayFormat(
            .dolbyVision, displayCapabilities: nil, perModeCapabilitiesObservable: true) == .dolbyVision)
        #expect(AetherEngine.softwareRouteDisplayFormat(
            .hlg, displayCapabilities: Self.hdr10Display, perModeCapabilitiesObservable: true) == .hlg)
    }

    @Test("Both AV1 decoders attach a Profile 10.1 RPU, so the software route presents Dolby Vision")
    func av1RPUOnEitherDecoder() throws {
        let context = try #require(avformat_alloc_context())
        defer { avformat_free_context(context) }
        let stream = try #require(avformat_new_stream(context, nil))
        let av1 = DVCodecpar(profile: 10, blCompatibilityID: 1, codecID: AV_CODEC_ID_AV1)
        #expect(avcodec_parameters_copy(stream.pointee.codecpar, av1.ptr) >= 0)
        let software = SoftwareVideoDecoder()
        defer { software.close() }
        #expect(SoftwarePlaybackHost.decoderAttachesAV1DolbyVisionRPU(software, stream: stream))
        #expect(AetherEngine.softwareRouteVideoFormat(
            transfer: AVCOL_TRC_SMPTE2084,
            attachesDolbyVisionRPU: SoftwarePlaybackHost.decoderAttachesAV1DolbyVisionRPU(software, stream: stream))
            == .dolbyVision)
        let hardware = HardwareVideoDecoder()
        defer { hardware.close() }
        #expect(SoftwarePlaybackHost.decoderAttachesAV1DolbyVisionRPU(hardware, stream: stream)
                == HardwareVideoDecoder.decodesAV1DolbyVision(stream: stream))

        // No 10.1 record, no RPU: an HEVC Profile 8.1 on the software decoder stays its PQ base.
        let hevc = DVCodecpar(profile: 8, blCompatibilityID: 1)
        #expect(avcodec_parameters_copy(stream.pointee.codecpar, hevc.ptr) >= 0)
        #expect(!SoftwarePlaybackHost.decoderAttachesAV1DolbyVisionRPU(software, stream: stream))
    }

    // MARK: - Reset

    @Test("A rebuild in progress (no route) leaves the state alone; an audio session is SDR")
    func noneAndAudio() {
        #expect(AetherEngine.dynamicRangeState(
            route: .none, routeFormat: .hdr10, presentedFormat: .hdr10,
            panelNeedsConfirmation: false, hdrSentToPanel: true) == nil)
        #expect(AetherEngine.dynamicRangeState(
            route: .audio, routeFormat: .hdr10, presentedFormat: .hdr10,
            panelNeedsConfirmation: false, hdrSentToPanel: true) == .confirmed(.sdr))
    }

    @Test("iOS and macOS: a display not eligible for HDR reads confirmed SDR, since AVPlayer tone-maps")
    @MainActor
    func ineligibleDisplayIsSDR() throws {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        engine.routeVideoFormat = .hdr10
        engine.videoFormat = .hdr10
        // No table observed for the session yet: no evidence either way.
        #expect(engine.dynamicRangeState == .confirmed(.hdr10))
        engine.sessionObservedDisplayCaps = .onDemandEDRDisplay(hdrEligible: false)
        engine.recomputeDynamicRangeState()
        #expect(engine.dynamicRangeState == (AetherEngine.dynamicRangeNeedsPanelConfirmation
            ? .confirmed(.hdr10) : .confirmed(.sdr)))
        engine.sessionObservedDisplayCaps = .onDemandEDRDisplay(hdrEligible: true)
        engine.recomputeDynamicRangeState()
        #expect(engine.dynamicRangeState == .confirmed(.hdr10))
        engine.stop()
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

    @Test("A URL reload's own load keeps the published range; the next load resets it at its start")
    @MainActor
    func reloadKeepsRangeOnlyForItsOwnLoad() async throws {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        engine.routeVideoFormat = .dolbyVision
        engine.videoFormat = .dolbyVision
        // SDR published before the load has failed is a reset at the prologue, not the failure's.
        var resetBeforeFailure = 0
        let sink = engine.$dynamicRangeState.sink { state in
            if state == .confirmed(.sdr), engine.errorInfo == nil { resetBeforeFailure += 1 }
        }
        defer { sink.cancel() }
        let missing = URL(fileURLWithPath: "/nonexistent/dynamic-range-reload.mkv")

        engine.nextLoadKeepsDynamicRange = true
        _ = try? await engine.load(url: missing, options: LoadOptions(autoplay: false))
        #expect(resetBeforeFailure == 0)
        #expect(engine.dynamicRangeState == .confirmed(.sdr))
        #expect(engine.nextLoadKeepsDynamicRange == false)

        // An engine reroute of the reload's load continues the same startup and keeps what it kept;
        // an abandoned continuation hands nothing to the host's next load.
        engine.loadKeepsDynamicRange = true
        engine.continueStartupAcrossReroute()
        #expect(engine.nextLoadKeepsDynamicRange)
        engine.abandonStartupContinuation()
        #expect(engine.nextLoadKeepsDynamicRange == false)

        // A load that isn't the reload's, such as a host's load superseding it, resets at its start.
        engine.playbackBackend = .native
        engine.routeVideoFormat = .dolbyVision
        engine.videoFormat = .dolbyVision
        engine.errorInfo = nil
        _ = try? await engine.load(url: missing, options: LoadOptions(autoplay: false))
        #expect(resetBeforeFailure == 1)
        engine.stop()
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
