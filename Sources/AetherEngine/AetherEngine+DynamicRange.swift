import Foundation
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
    /// SDR; iOS and macOS composite EDR on demand, so what the route emits is what is shown. Mirrors the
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
    /// genuine Profile 5 kept as Dolby Vision) and a display without Dolby Vision. What it cannot see is a
    /// route that strips the record outright: Profile 8.2 (and AVC or AV1 10.2 with an SDR base) is
    /// served as plain SDR on every display, and the served range is the one place that says so.
    nonisolated static func loopbackRouteVideoFormat(
        clampedFormat: VideoFormat,
        servedRange: HLSVideoRange,
        sourceCarriesHDR10Plus: Bool
    ) -> VideoFormat {
        let format: VideoFormat = servedRange == .sdr ? .sdr : clampedFormat
        return sourceCarriesHDR10Plus ? hdr10PlusUpgradedFormat(format) : format
    }

    /// The format the software host presents: the decoded transfer (the same test that turns the display
    /// layer's HDR output on), and Dolby Vision when the host attaches an RPU to a PQ frame (AV1 10.1 on
    /// the hardware decoder, the dual-layer Profile 7 route). The HDR10+ upgrade is the engine's to
    /// apply, since the T.35 evidence arrives after the host has opened.
    nonisolated static func softwareRouteVideoFormat(
        transfer: AVColorTransferCharacteristic,
        attachesDolbyVisionRPU: Bool
    ) -> VideoFormat {
        switch transfer {
        case AVCOL_TRC_SMPTE2084: return attachesDolbyVisionRPU ? .dolbyVision : .hdr10
        case AVCOL_TRC_ARIB_STD_B67: return .hlg
        default: return .sdr
        }
    }

    /// The state to publish for a session on `route`, or nil to leave it alone (`.none` is a rebuild in
    /// progress or a teardown, and teardown resets the state itself).
    ///
    /// - `routeFormat`: what the mounted route emits (`loopbackRouteVideoFormat` /
    ///   `softwareRouteVideoFormat`), with the late HDR10+ and Dolby Vision label upgrades applied.
    /// - `presentedFormat`: `videoFormat`, the panel's answer on tvOS and the item's on `.remoteBypass`.
    /// - `hdrSentToPanel`: the loopback session serves its HDR master. Without it an unproven tvOS panel
    ///   gets the media playlist, stays in SDR and AVPlayer tone-maps, so nothing HDR was sent.
    /// - `hdrRefusedByDisplay`: the display refused this session's HDR master (`masterRefusedByDisplay`).
    nonisolated static func dynamicRangeState(
        route: VideoRoute,
        routeFormat: VideoFormat,
        presentedFormat: VideoFormat,
        panelNeedsConfirmation: Bool,
        hdrSentToPanel: Bool,
        hdrRefusedByDisplay: Bool
    ) -> VideoDynamicRangeState? {
        switch route {
        case .none:
            return nil
        case .audio:
            return .confirmed(.sdr)
        case .remoteBypass:
            // AVFoundation plays the origin and reports the item's own range; `videoFormat` mirrors it.
            return .confirmed(presentedFormat)
        case .software:
            // Nothing is offered to the panel here that it can refuse: on a panel in SDR the system
            // tone-maps the layer, and the panel probe republishes `videoFormat` if it turns out HDR.
            guard panelNeedsConfirmation else { return .confirmed(routeFormat) }
            return .confirmed(presentedFormat == .sdr ? .sdr : routeFormat)
        case .loopback:
            if routeFormat == .sdr || hdrRefusedByDisplay { return .confirmed(.sdr) }
            guard panelNeedsConfirmation else { return .confirmed(routeFormat) }
            if presentedFormat != .sdr { return .confirmed(presentedFormat) }
            return hdrSentToPanel ? .unconfirmedSent(routeFormat) : .confirmed(.sdr)
        }
    }

    /// Single funnel for `dynamicRangeState`, called whenever one of its inputs moves (`videoRoute`,
    /// `videoFormat`, `routeVideoFormat`, the master fallback). Assigns only on a real change.
    func recomputeDynamicRangeState() {
        guard let next = Self.dynamicRangeState(
            route: videoRoute,
            routeFormat: routeVideoFormat,
            presentedFormat: videoFormat,
            panelNeedsConfirmation: Self.dynamicRangeNeedsPanelConfirmation,
            hdrSentToPanel: nativeVideoSession?.servingMasterPlaylist == true,
            hdrRefusedByDisplay: masterRefusedByDisplay
        ), next != dynamicRangeState else { return }
        EngineLog.emit(
            "[AetherEngine] dynamicRangeState \(dynamicRangeState) -> \(next) (route=\(videoRoute.rawValue) "
            + "routeFormat=\(routeVideoFormat) videoFormat=\(videoFormat) refused=\(masterRefusedByDisplay))",
            category: .engine)
        dynamicRangeState = next
    }

    /// Back to the idle value, on stop and at the start of a new load. The route's own format goes first,
    /// so the `videoFormat` reset that follows cannot recompute a stale route into the published state.
    func resetDynamicRangeState() {
        sessionClampedVideoFormat = .sdr
        routeVideoFormat = .sdr
        dynamicRangeState = .confirmed(.sdr)
    }
}
