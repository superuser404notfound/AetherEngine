import AetherLibavcodec
import Foundation

// AE#1070: a session the declared-interlace rule routed follows the AirPlay receiver mid-session. The
// viewer starts on the device (software deinterlacer), then picks an Apple TV: without a reload the
// receiver keeps playing the sound of a picture it never gets. The reload's load path decides the route
// again (`VideoRoutingPolicy.declaredInterlaceYieldsToAirPlayReceiver`), so this only has to notice that
// the answer would differ from the one the session loaded with. A title only the upscaler put on the
// software path follows the same way (Sodalite#286): with a receiver on the route the load takes no plan.
extension AetherEngine {

    /// Whether a session loaded under `receiverAtLoad` should reload now that a video receiver does (or
    /// does not) hold the route. nil `receiverAtLoad` means the receiver had no say in the route.
    nonisolated static func interlaceRouteNeedsReload(
        receiverAtLoad: Bool?,
        receiverNow: Bool,
        sessionSettled: Bool,
        reopensAtPosition: Bool
    ) -> Bool {
        guard let receiverAtLoad, sessionSettled, reopensAtPosition else { return false }
        return receiverAtLoad != receiverNow
    }

    /// Only a session the interlace rule, the transcode route or the upscaler left on the software host because no
    /// video receiver was reported moves; a FEL source stays where it is.
    nonisolated static func airPlayPictureCanMoveToReceiver(
        staysLocal: Bool, interlaceReceiverAtLoad: Bool?, reopensAtPosition: Bool
    ) -> Bool {
        staysLocal && interlaceReceiverAtLoad == false && reopensAtPosition
    }

    /// Whether a failed AE#1070 reload puts the old receiver answer back. Only when no load ran since
    /// the decision (audit LOAD-207): the reload's own teardown moves the generation, and so does a host
    /// load that superseded it, and either way that load wrote the answer the session now has.
    nonisolated static func interlaceReloadFailureRestoresReceiver(
        generationAtDecision: UInt64,
        generationNow: UInt64,
        receiverAtLoadNow: Bool?,
        receiverNow: Bool
    ) -> Bool {
        generationAtDecision == generationNow && receiverAtLoadNow == receiverNow
    }

    /// A URL source reopens at the playhead, a live one rejoins its edge. A forward-only VOD source would
    /// restart from byte 0, and a custom source keeps its route until the next load.
    var interlaceRouteReopensAtPosition: Bool {
        !isCustomSource && loadedURL != nil && (loadedOptions.isLive || isSourceSeekable == true)
    }

    /// The receiver answer this session's route was decided with, by the interlace rule, the transcode route
    /// or the upscaler; nil when the receiver had no say in it. They agree whenever more than one is set.
    var airPlayRouteReceiverAtLoad: Bool? {
        interlaceRouteReceiverAtLoad ?? transcodeRouteReceiverAtLoad ?? Self.upscaleReceiverAnswer(
            softwareOnlyForUpscale: sourceSoftwareOnlyForUpscale && loadedOptions.preferredDecodePath != .software,
            backend: playbackBackend,
            codecID: lastDetectedVideoCodec, answer: upscaleRouteReceiverAnswer)
    }

    /// The upscaler's part of `airPlayRouteReceiverAtLoad`: nil unless it alone keeps the session on the
    /// software path. Read from the source's state, so an audio switch's rebuild keeps it. Not for AV1: no
    /// Apple TV decodes it, so moving would trade the picture on this device for none. With
    /// `transcodesVideoForAirPlayReceiver` on, `transcodeRouteReceiverAtLoad` answers for AV1 first.
    nonisolated static func upscaleReceiverAnswer(
        softwareOnlyForUpscale: Bool, backend: PlaybackBackend, codecID: AVCodecID, answer: Bool
    ) -> Bool? {
        softwareOnlyForUpscale && backend == .software && codecID != AV_CODEC_ID_AV1 ? answer : nil
    }

    /// The recheck at the end of a load. A paused mount is still `.loading` there until its item is
    /// ready, and a rebuild is still marked as running, so the recheck would do nothing: it is owed
    /// then, and runs once the session has settled (AE#1542). A seek the host made meanwhile lands first,
    /// since the reload would end it and could lose its target. A receiver the host reports, or a route that
    /// changes, during a seek is owed the same way (AE#1545).
    ///
    /// A load passes through `.paused` or `.playing` before it returns. A reload there would end the host's own
    /// `load()` with a `CancellationError`, so the recheck waits for its exit (`endLoadInFlight`).
    func recheckAirPlayRouteWhenSettled() {
        airPlayRouteRecheckOwed = true
        settleOwedAirPlayRouteRecheck()
    }

    func settleOwedAirPlayRouteRecheck() {
        guard airPlayRouteRecheckOwed, !isSeeking, sessionSettledForAirPlayRecheck else { return }
        airPlayRouteRecheckOwed = false
        recheckInterlaceRouteForAirPlayReceiver()
    }

    /// AE#1547: a receiver took the video and the player's external-playback flag never came. Seen four
    /// times on iOS after a relaunch of the app, mostly while the receiver still held a stuck title, once
    /// after one that had played and stopped normally. The session stayed on 127.0.0.1, which the receiver cannot reach. What shows it is a player that waits
    /// with "no item" while it has a ready one. That also happens for a moment at an item change, so it has
    /// to last `unreportedReceiverConfirmSeconds`. Only with a receiver the host says shows video: a HomePod
    /// needs no other address.
    nonisolated static func receiverTookPictureUnreported(
        waitsForNoItem: Bool, itemIsReady: Bool, airPlayActive: Bool, videoReceiverHoldsRoute: Bool
    ) -> Bool {
        waitsForNoItem && itemIsReady && !airPlayActive && videoReceiverHoldsRoute
    }

    nonisolated static let unreportedReceiverConfirmSeconds: Double = 1

    /// Asked when the player's wait changes, the item becomes ready, the host reports the receiver or the
    /// route moves: any of them can come last.
    func watchForUnreportedReceiver() {
        #if os(iOS)
        guard playbackBackend == .native, videoRoute == .loopback, let host = nativeHost else { return }
        let tookPicture: @MainActor (AetherEngine, NativeAVPlayerHost) -> Bool = { engine, host in
            AetherEngine.receiverTookPictureUnreported(
                waitsForNoItem: host.avPlayer.reasonForWaitingToPlay == .noItemToPlay,
                itemIsReady: host.avPlayer.currentItem?.status == .readyToPlay,
                airPlayActive: engine.airPlayActive,
                videoReceiverHoldsRoute: AetherEngine.airPlayVideoReceiverHoldsRoute(
                    wirelessAirPlayRoute: AetherEngine.isWirelessAirPlayRoute(),
                    receiverShowsVideo: engine.airPlayReceiverShowsVideo))
        }
        guard tookPicture(self, host) else { return }
        let generation = loadGeneration
        unreportedReceiverWatch?.cancel()
        unreportedReceiverWatch = Task { @MainActor [weak self, weak host] in
            try? await Task.sleep(nanoseconds: UInt64(AetherEngine.unreportedReceiverConfirmSeconds * 1e9))
            guard !Task.isCancelled, let self, let host, self.nativeHost === host,
                  self.loadGeneration == generation, tookPicture(self, host) else { return }
            EngineLog.emit("[AirPlay] AE#1547 the player waits without an item while it has one: the receiver took "
                           + "the picture and external playback was not reported", category: .engine)
            self.airPlayReceiverWasUnreported = true
            self.handleExternalPlaybackChange(active: true)
        }
        #endif
    }

    /// The end of such a handover. The player never reported its start, so no edge reports its end either.
    func settleUnreportedReceiverLeaving() {
        #if os(iOS)
        guard airPlayReceiverWasUnreported, !Self.isWirelessAirPlayRoute(),
              nativeHost?.avPlayer.isExternalPlaybackActive != true else { return }
        airPlayReceiverWasUnreported = false
        handleExternalPlaybackChange(active: false)
        #endif
    }

    private var sessionSettledForAirPlayRecheck: Bool {
        switch state {
        case .playing, .paused: !sessionPreservingReloadInFlight && !loadInFlight
        default: false
        }
    }

    func recheckInterlaceRouteForAirPlayReceiver() {
        #if DEBUG
        airPlayRouteRecheckForTesting?()
        #endif
        #if os(iOS)
        let receiverNow = Self.airPlayVideoReceiverHoldsRoute(
            wirelessAirPlayRoute: Self.isWirelessAirPlayRoute(),
            receiverShowsVideo: airPlayReceiverShowsVideo)
        guard Self.interlaceRouteNeedsReload(
            receiverAtLoad: airPlayRouteReceiverAtLoad, receiverNow: receiverNow,
            sessionSettled: sessionSettledForAirPlayRecheck, reopensAtPosition: interlaceRouteReopensAtPosition) else { return }
        // Written now so a burst of route notifications reloads once.
        let interlaceBefore = interlaceRouteReceiverAtLoad
        let transcodeBefore = transcodeRouteReceiverAtLoad
        if interlaceBefore != nil { interlaceRouteReceiverAtLoad = receiverNow }
        if transcodeBefore != nil { transcodeRouteReceiverAtLoad = receiverNow }
        let upscaleBefore = upscaleRouteReceiverAnswer
        upscaleRouteReceiverAnswer = receiverNow
        EngineLog.emit(
            interlaceBefore == nil && transcodeBefore == nil
            ? "[AirPlay] upscaled title: a video receiver \(receiverNow ? "now holds" : "let go of") the route; "
              + "reloading \(receiverNow ? "without the upscaler so it gets the picture" : "with the upscaler")"
            : transcodeBefore != nil
            ? "[AirPlay] a video receiver \(receiverNow ? "now holds" : "let go of") the route; reloading "
              + (receiverNow ? "onto the transcode route so it gets the picture" : "off the transcode route")
            : "[AirPlay] AE#1070 interlaced H.264: a video receiver \(receiverNow ? "now holds" : "let go of") "
            + "the route; reloading onto the \(receiverNow ? "native route so it gets the picture" : "software deinterlacer")",
            category: .engine)
        let generation = loadGeneration
        Task {
            // A host load that ran first decided the route itself.
            guard loadGeneration == generation else { return }
            do {
                try await reloadAtCurrentPosition()
            } catch {
                // A reload that threw before its load decided the route again leaves the session where it
                // was, so the next route change has to see the old answer and try again.
                if Self.interlaceReloadFailureRestoresReceiver(
                    generationAtDecision: generation, generationNow: loadGeneration,
                    receiverAtLoadNow: airPlayRouteReceiverAtLoad, receiverNow: receiverNow) {
                    interlaceRouteReceiverAtLoad = interlaceBefore
                    transcodeRouteReceiverAtLoad = transcodeBefore
                    upscaleRouteReceiverAnswer = upscaleBefore
                }
                EngineLog.emit("[AirPlay] receiver route reload failed: \(error)", category: .engine)
            }
        }
        #endif
    }
}
