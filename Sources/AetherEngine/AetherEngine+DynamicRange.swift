import Foundation
import AetherLibavformat
import AetherLibavutil

/// `dynamicRangeState`: the dynamic range the mounted route puts on the display, for a host that has to
/// match an overlay to the picture (subtitle brightness) without re-deriving the engine's route.
///
/// `videoFormat` cannot answer that on its own. On tvOS it reads `.sdr` until the panel proves HDR, which
/// on a Match Dynamic Range panel can be never even while an HDR master is playing (AE#459), and it is the
/// format clamp, not the route: a Profile 8.2 source clamps to `.dolbyVision` or `.hdr10` while the route
/// strips its record and serves the SDR base layer. The state is composed from the route's own answer
/// (`HLSVideoEngine.servedVideoRange`, the software host's output) and the panel's (`videoFormat`), so the
/// rules live in the helpers below and nowhere in a host.
extension AetherEngine {

    /// Whether the panel has to confirm an HDR signal before it counts as presented. tvOS (and visionOS,
    /// which publishes `videoFormat` on the same branch) hand the signal to a display that may stay in
    /// SDR; iOS and macOS composite EDR on demand, so on a display eligible for HDR what the route emits is
    /// what is shown (`recomputeDynamicRangeState` reads SDR on one that is not). Mirrors the
    /// platform split `videoFormat` is published on.
    nonisolated static var dynamicRangeNeedsPanelConfirmation: Bool {
        #if os(iOS) || os(macOS)
        return false
        #else
        return true
        #endif
    }

    /// The format a loopback route emits. `clampedFormat` is the load's clamp against the session's
    /// display table, which already resolves `.baseLayerOnly` (Profile 7 / 8.1 to HDR10, 8.4 to HLG, a
    /// genuine Profile 5 kept as Dolby Vision on a display that presents it) and a display without Dolby
    /// Vision. What it cannot see is the route itself:
    ///
    /// - A route that strips the record outright: Profile 8.2 (and AVC or AV1 10.2 with an SDR base) is
    ///   served as plain SDR on every display, and the served range is the one place that says so.
    /// - A cross-compatible Dolby Vision (8.1, 8.4, a converted 7, AV1 10.1 / 10.4) is engaged by the
    ///   primary master's SUPPLEMENTAL-CODECS brand alone (`dolbyVisionNeedsMasterBrand`). Once the
    ///   session serves the reduced master or the media playlist (`masterBrandServed` false), AVPlayer
    ///   presents the base layer, which is what the startup gate's "DV upgrade dropped" means. A Profile 5
    ///   or AV1 10.0 carries Dolby Vision in its sample entry and keeps it on every playlist.
    nonisolated static func loopbackRouteVideoFormat(
        clampedFormat: VideoFormat,
        servedRange: HLSVideoRange,
        dolbyVisionNeedsMasterBrand: Bool = false,
        masterBrandServed: Bool = true,
        sourceCarriesHDR10Plus: Bool
    ) -> VideoFormat {
        var format: VideoFormat = servedRange == .sdr ? .sdr : clampedFormat
        if dolbyVisionNeedsMasterBrand, !masterBrandServed {
            format = baseLayerRouteVideoFormat(format, servedRange: servedRange)
        }
        return sourceCarriesHDR10Plus ? hdr10PlusUpgradedFormat(format) : format
    }

    /// The route format of the loopback session as the player mounts it. `primaryMasterMounted` comes from
    /// the playlist actually handed to the player (`airPlayAdjustedPlayback`), not from
    /// `servingMasterPlaylist`: an AirPlay receiver that refused an HDR master is handed `media.m3u8`
    /// while the session goes on serving the master locally.
    func mountedLoopbackRouteVideoFormat(session: HLSVideoEngine, primaryMasterMounted: Bool) -> VideoFormat {
        routeLeftPrimaryMaster = session.servedDolbyVisionNeedsMasterBrand && !primaryMasterMounted
        return Self.loopbackRouteVideoFormat(
            clampedFormat: sessionClampedVideoFormat,
            servedRange: session.servedVideoRange,
            dolbyVisionNeedsMasterBrand: session.servedDolbyVisionNeedsMasterBrand,
            masterBrandServed: primaryMasterMounted,
            sourceCarriesHDR10Plus: sourceCarriesHDR10PlusMetadata)
    }

    /// A Dolby Vision route format with the master brand gone: the HDR10 or HLG base layer it serves.
    /// Anything else is already what the base layer presents and passes through.
    nonisolated static func baseLayerRouteVideoFormat(_ format: VideoFormat, servedRange: HLSVideoRange) -> VideoFormat {
        guard format == .dolbyVision else { return format }
        switch servedRange {
        case .sdr: return .sdr
        case .pq: return .hdr10
        case .hlg: return .hlg
        }
    }

    /// The load's format clamp, computed again for a rebuild that reaches `loadNative` without a probe (a
    /// custom source's `reloadAtCurrentPosition`, an audio switch). The rebuild routes on the options it
    /// carries now, so a `dolbyVisionHandling` or `panelPresentsDolbyVision` correction moves the served
    /// route; the clamp the load cached would go on describing the old one. Same terms as the load's own
    /// clamp: `.baseLayerOnly` reads the table with Dolby Vision unclaimed when the base layer is
    /// presentable.
    nonisolated static func rebuildClampedVideoFormat(
        sourceFormat: VideoFormat,
        baseTransfer: AVColorTransferCharacteristic,
        dolbyVisionHandling: DolbyVisionHandling,
        baseLayerPresentable: Bool,
        capabilities: DisplayCapabilities
    ) -> VideoFormat {
        let presentsBaseLayer = dolbyVisionHandling == .baseLayerOnly && baseLayerPresentable
        return effectiveVideoFormat(
            detected: sourceFormat, baseTransfer: baseTransfer,
            capabilities: presentsBaseLayer ? capabilities.withoutDolbyVision() : capabilities)
    }

    /// `videoFormat` after an in-place rebuild of a session that converts HDR10+ to Dolby Vision. The rebuild
    /// may drop the conversion (software path, `.strip`, `.baseLayerOnly`) or take it up again, and asks the
    /// display nothing, so an SDR answer stands.
    nonisolated static func rebuiltConversionLabel(
        published: VideoFormat, clamped: VideoFormat, sourceCarriesHDR10Plus: Bool
    ) -> VideoFormat {
        presentedVideoFormat(effectiveFormat: clamped, panelPresentsHDR: published != .sdr,
                             sourceCarriesHDR10Plus: sourceCarriesHDR10Plus)
    }

    /// What the load's probe reads off the video stream for the format clamp and the source labels. A
    /// rebuild that stays on the same title keeps the probe's values; a disc title switch on a custom
    /// source reaches the rebuild without a probe, so it reads them again from the reopened title.
    struct DynamicRangeSourceInputs: Equatable {
        var format: VideoFormat = .sdr
        var baseTransfer: AVColorTransferCharacteristic = AVCOL_TRC_UNSPECIFIED
        var dvProfile: Int?
        var dvBLCompatID: Int?
        var baseLayerPresentable = false

        /// The probe's reading of `stream`, or the no-video defaults the probe keeps when there is none.
        nonisolated init(stream: UnsafeMutablePointer<AVStream>?) {
            guard let stream, let codecpar = stream.pointee.codecpar else { return }
            let dv = AetherEngine.dvConfig(stream: stream)
            format = AetherEngine.detectVideoFormat(stream: stream)
            baseTransfer = codecpar.pointee.color_trc
            dvProfile = dv?.profile
            dvBLCompatID = dv?.blCompatID
            baseLayerPresentable = VideoRoutingPolicy.dolbyVisionBaseLayerIsPresentable(
                codecID: codecpar.pointee.codec_id,
                dvProfile: dv?.profile,
                dvBlCompatID: dv?.blCompatID,
                colorTransfer: codecpar.pointee.color_trc,
                colorMatrix: codecpar.pointee.color_space)
        }
    }

    /// The clamp inputs a rebuild has to take again, or nil to keep the cached ones. Only a disc title
    /// switch changes the video stream; an audio switch or a same-title reload reopens the same one.
    nonisolated static func rebuildSourceInputs(
        titleChanged: Bool,
        reopenedVideoStream: UnsafeMutablePointer<AVStream>?
    ) -> DynamicRangeSourceInputs? {
        titleChanged ? DynamicRangeSourceInputs(stream: reopenedVideoStream) : nil
    }

    /// A `hdr10PlusHandling` correction. The HDR10+ the outgoing session saw says nothing about what the
    /// rebuilt one presents, and a rebuild keeps the evidence otherwise, so a switch to `.strip` went on
    /// reading `.hdr10Plus` and refusing video processing. The rebuilt session detects HDR10+ again where it
    /// keeps it (`.keep`, or an AV1 source the native path does not strip). `.hdr10Plus` only ever comes
    /// from that evidence, so `.hdr10` is the label without it.
    func forgetHDR10PlusEvidence() {
        sourceCarriesHDR10PlusMetadata = false
        if sourceVideoFormat == .hdr10Plus { sourceVideoFormat = .hdr10 }
        if routeVideoFormat == .hdr10Plus { routeVideoFormat = .hdr10 }
        if videoFormat == .hdr10Plus { videoFormat = .hdr10 }
    }

    /// Adopt a reopened title's source inputs. The HDR10+ evidence belonged to the outgoing title; the
    /// rebuilt session detects the new one's T.35 payload itself.
    func adoptRebuildSourceInputs(_ inputs: DynamicRangeSourceInputs) {
        // First: the `sourceDVProfile` sinks may read `sessionDolbyVisionHandling`, and the outgoing title's
        // RPU reading would correct the new title's record there (AE#532). The new title has not been read.
        sourceDolbyVisionRPUProfile = nil
        sourceDolbyVisionRPUMissing = false
        sourceConvertsHDR10PlusToDolbyVision = false
        sourceDVBLCompatID = inputs.dvBLCompatID
        sourceDolbyVisionBaseLayerPresentable = inputs.baseLayerPresentable
        sourceVideoFormat = inputs.format
        sessionVideoBaseTransfer = inputs.baseTransfer
        sourceDVProfile = inputs.dvProfile
        sourceCarriesHDR10PlusMetadata = false
    }

    /// The format the software host presents: the decoded transfer (the same test that turns the display
    /// layer's HDR output on), and Dolby Vision when the frame carries an RPU (AV1 10.1 on
    /// either decoder, HEVC 5, 7, 8.1 and 8.4 on VideoToolbox, the dual-layer Profile 7 route). The HDR10+ upgrade is the engine's to
    /// apply, since the T.35 evidence arrives after the host has opened.
    nonisolated static func softwareRouteVideoFormat(
        transfer: AVColorTransferCharacteristic,
        attachesDolbyVisionRPU: Bool
    ) -> VideoFormat {
        // Before the transfer: Profile 5 and AV1 10.0 declare none.
        if attachesDolbyVisionRPU { return .dolbyVision }
        switch transfer {
        case AVCOL_TRC_SMPTE2084: return .hdr10
        case AVCOL_TRC_ARIB_STD_B67: return .hlg
        default: return .sdr
        }
    }

    /// The software host's format against the display table, the way `effectiveVideoFormat` clamps the
    /// loopback route: a frame carrying a Dolby Vision RPU on a display without Dolby Vision presents its
    /// HDR10 base, or its HLG one (8.4, AV1 10.4). Only where a per-mode table can be read (`perModeDisplayCapabilitiesObservable`); a Mac's
    /// table never claims Dolby Vision, and the RPU still reaches its pixels (AE#515). `nil` capabilities
    /// (none observed for this session) leave the format alone.
    nonisolated static func softwareRouteDisplayFormat(
        _ hostFormat: VideoFormat,
        baseTransfer: AVColorTransferCharacteristic = AVCOL_TRC_SMPTE2084,
        displayCapabilities: DisplayCapabilities?,
        perModeCapabilitiesObservable: Bool
    ) -> VideoFormat {
        guard hostFormat == .dolbyVision, perModeCapabilitiesObservable,
              let displayCapabilities, !displayCapabilities.supportsDolbyVision else { return hostFormat }
        return baseTransfer == AVCOL_TRC_ARIB_STD_B67 ? .hlg : .hdr10
    }

    /// The state to publish for a session on `route`, or nil to leave it alone (`.none` is a rebuild in
    /// progress or a teardown, and teardown resets the state itself).
    ///
    /// - `routeFormat`: what the mounted route emits (`loopbackRouteVideoFormat` /
    ///   `softwareRouteVideoFormat`), with the late HDR10+ and Dolby Vision label upgrades applied.
    /// - `presentedFormat`: `videoFormat`, the panel's answer on tvOS and the item's on `.remoteBypass`.
    /// - `hdrSentToPanel`: the loopback session serves its HDR master. Without it (the media playlist, or the
    ///   media fallback after a display refused the master) an unproven tvOS panel stays in SDR and AVPlayer
    ///   tone-maps, so nothing HDR reaches it.
    ///
    /// A display refusal of the master is not an input of its own. On a panel that engages HDR on demand
    /// it was about the master (AE#849); under a host's `panelIsInHDRMode` assertion it was about the
    /// stream (AE#887); and a playback probe that reads HDR after the fallback withdraws it. In each case
    /// the panel's answer stands, and an unproven panel already reads SDR off the media playlist.
    nonisolated static func dynamicRangeState(
        route: VideoRoute,
        routeFormat: VideoFormat,
        presentedFormat: VideoFormat,
        panelNeedsConfirmation: Bool,
        hdrSentToPanel: Bool,
        displayShowsHDR: Bool = true,
        panelAssertedHDR: Bool = false
    ) -> VideoDynamicRangeState? {
        switch route {
        case .none:
            return nil
        case .audio:
            return .confirmed(.sdr)
        case .remoteBypass:
            // AVFoundation plays the origin and reports the item's own range; `videoFormat` mirrors it
            // unclamped. A display not eligible for HDR gets it tone-mapped, and on tvOS nothing proves the
            // panel took it unless the host asserts it.
            guard displayShowsHDR, presentedFormat != .sdr else { return .confirmed(.sdr) }
            guard panelNeedsConfirmation, !panelAssertedHDR else { return .confirmed(presentedFormat) }
            return .unconfirmedSent(presentedFormat)
        case .software:
            // Nothing is offered to the panel here that it can refuse: on a panel in SDR the system
            // tone-maps the layer, and the panel probe republishes `videoFormat` if it turns out HDR.
            guard panelNeedsConfirmation else { return .confirmed(routeFormat) }
            return .confirmed(presentedFormat == .sdr ? .sdr : routeFormat)
        case .loopback:
            if routeFormat == .sdr { return .confirmed(.sdr) }
            guard panelNeedsConfirmation else { return .confirmed(routeFormat) }
            // The panel's answer says whether HDR is presented; the route says which. `videoFormat` is the
            // load's clamp and does not follow a startup fallback that drops the Dolby Vision brand.
            if presentedFormat != .sdr { return .confirmed(routeFormat) }
            return hdrSentToPanel ? .unconfirmedSent(routeFormat) : .confirmed(.sdr)
        }
    }

    /// Single funnel for `dynamicRangeState`, called whenever one of its inputs moves (`videoRoute`,
    /// `videoFormat`, `routeVideoFormat`, a master fallback). Assigns only on a real change.
    func recomputeDynamicRangeState() {
        // iOS and macOS composite EDR only on a display eligible for HDR. On one that is not, the loopback
        // route serves the media playlist and AVPlayer tone-maps (`resolveUseMasterPlaylist`), as the system
        // does with the software layer's HDR output. The host's assertions count as they do for routing, and
        // no observed table (nil) is no evidence either way, unlike `sessionDisplayEligibleForHDR`.
        let displayShowsHDR = Self.dynamicRangeNeedsPanelConfirmation || loadedOptions.panelIsInHDRMode
            || sessionObservedDisplayCaps?.assertingDolbyVision(loadedOptions.panelPresentsDolbyVision).supportsHDR != false
        // Nothing plays after a failure, whatever a late mirror (the remote item's format) still writes.
        let failed: Bool = if case .error = state { true } else { false }
        guard let next = failed ? .confirmed(.sdr) : Self.dynamicRangeState(
            route: videoRoute,
            routeFormat: displayShowsHDR ? routeVideoFormat : .sdr,
            presentedFormat: videoFormat,
            panelNeedsConfirmation: Self.dynamicRangeNeedsPanelConfirmation,
            hdrSentToPanel: nativeVideoSession?.servingMasterPlaylist == true,
            displayShowsHDR: displayShowsHDR,
            panelAssertedHDR: loadedOptions.panelIsInHDRMode
        ), next != dynamicRangeState else { return }
        EngineLog.emit(
            "[AetherEngine] dynamicRangeState \(dynamicRangeState) -> \(next) (route=\(videoRoute.rawValue) "
            + "routeFormat=\(routeVideoFormat) videoFormat=\(videoFormat) master=\(nativeVideoSession?.servingMasterPlaylist == true))",
            category: .engine)
        dynamicRangeState = next
    }

    /// The session left its primary master (the startup gate's reduced master or media fallback, or a
    /// display refusal's media fallback). Neither carries the SUPPLEMENTAL-CODECS brand, so a
    /// cross-compatible Dolby Vision route now presents its base layer, and the macOS label upgrade may not
    /// raise it again. Recompute either way, since whether the master is served is an input too.
    func noteSessionLeftPrimaryMaster(_ session: HLSVideoEngine) {
        noteSessionLeftPrimaryMaster(
            servedRange: session.servedVideoRange,
            dolbyVisionNeedsMasterBrand: session.servedDolbyVisionNeedsMasterBrand)
    }

    func noteSessionLeftPrimaryMaster(servedRange: HLSVideoRange, dolbyVisionNeedsMasterBrand: Bool) {
        if dolbyVisionNeedsMasterBrand {
            routeLeftPrimaryMaster = true
            let base = Self.baseLayerRouteVideoFormat(routeVideoFormat, servedRange: servedRange)
            routeVideoFormat = sourceCarriesHDR10PlusMetadata ? Self.hdr10PlusUpgradedFormat(base) : base
        }
        recomputeDynamicRangeState()
    }

    /// Back to the idle value, on stop and at the start of a new load. The route's own format goes first,
    /// so the `videoFormat` reset that follows cannot recompute a stale route into the published state.
    /// `publishing` false keeps the published state for a session-preserving reload that passes through
    /// `load()` (a URL source's AirPlay swap or background return, `loadKeepsDynamicRange`), which,
    /// like the custom-source rebuild, keeps it until its route remounts; a failure publishes SDR in
    /// `publishError`.
    func resetDynamicRangeState(publishing: Bool) {
        sessionClampedVideoFormat = .sdr
        sessionVideoBaseTransfer = AVCOL_TRC_UNSPECIFIED
        routeVideoFormat = .sdr
        routeLeftPrimaryMaster = false
        if publishing { dynamicRangeState = .confirmed(.sdr) }
    }

    /// Nothing plays any more: a cancelled load, or any failure (`publishError`), including a rebuild that
    /// failed after `stopInternal` and a startup gate that gave up with the route still mounted. The
    /// funnel would leave those alone. The clamp inputs stay, since they describe the source and a retried
    /// reload computes its clamp from them.
    func publishNoDynamicRange() {
        routeVideoFormat = .sdr
        dynamicRangeState = .confirmed(.sdr)
    }
}
