import Testing
import AetherLibavcodec
@testable import AetherEngine

/// AE#1070: interlaced H.264 sent to the software deinterlacer played sound only on an Apple TV picked
/// from the AirPlay button, because the software host's layer stays on the device.
@Suite("AE#1070 interlaced H.264 follows an AirPlay video receiver")
struct Issue1070AirPlayInterlaceTests {

    private func declaredInterlaceRoutes(_ codec: AVCodecID, _ order: AVFieldOrder, sps: Bool = false) -> Bool {
        VideoRoutingPolicy.requiresSoftwarePath(
            codecID: codec, fieldOrder: order, av1Available: true, spsIndicatesInterlaced: sps)
            && VideoRoutingPolicy.routesSoftwareForDeclaredInterlace(
                codecID: codec, fieldOrder: order, spsIndicatesInterlaced: sps)
    }

    @Test("1080i H.264 takes the native route while a video receiver holds the wireless route")
    func interlacedYieldsToVideoReceiver() {
        for (order, sps) in [(AV_FIELD_TT, false), (AV_FIELD_BB, false), (AV_FIELD_UNKNOWN, true)] {
            let routes = declaredInterlaceRoutes(AV_CODEC_ID_H264, order, sps: sps)
            #expect(routes)
            #expect(VideoRoutingPolicy.declaredInterlaceYieldsToAirPlayReceiver(
                declaredInterlaceRoutesSoftware: routes,
                airPlayVideoReceiver: AetherEngine.airPlayVideoReceiverHoldsRoute(
                    wirelessAirPlayRoute: true, receiverShowsVideo: true)))
        }
    }

    @Test("an audio-only or unknown receiver keeps the software deinterlacer")
    func audioOnlyReceiverKeepsDeinterlacer() {
        for (wireless, shows) in [(true, false), (false, true), (false, false)] {
            #expect(!VideoRoutingPolicy.declaredInterlaceYieldsToAirPlayReceiver(
                declaredInterlaceRoutesSoftware: true,
                airPlayVideoReceiver: AetherEngine.airPlayVideoReceiverHoldsRoute(
                    wirelessAirPlayRoute: wireless, receiverShowsVideo: shows)))
        }
    }

    @Test("MPEG-2 and VC-1 have no native route, so interlace is not what routes them")
    func softwareOnlyCodecsNeverYield() {
        for codec in [AV_CODEC_ID_MPEG2VIDEO, AV_CODEC_ID_VC1] {
            #expect(!declaredInterlaceRoutes(codec, AV_FIELD_TT))
        }
    }

    @Test("a title only the upscaler put on the software path moves to a video receiver")
    func upscaledTitleFollowsTheReceiver() {
        func answer(only: Bool = true, _ backend: PlaybackBackend = .software, _ stored: Bool = false,
                    codec: AVCodecID = AV_CODEC_ID_H264) -> Bool? {
            AetherEngine.upscaleReceiverAnswer(
                softwareOnlyForUpscale: only, backend: backend, codecID: codec, answer: stored)
        }
        #expect(AetherEngine.interlaceRouteNeedsReload(
            receiverAtLoad: answer(), receiverNow: true, sessionSettled: true, reopensAtPosition: true))
        #expect(AetherEngine.airPlayPictureCanMoveToReceiver(
            staysLocal: true, interlaceReceiverAtLoad: answer(), reopensAtPosition: true))
        // The second route notification of a burst finds the answer already moved.
        #expect(!AetherEngine.interlaceRouteNeedsReload(
            receiverAtLoad: answer(.software, true), receiverNow: true, sessionSettled: true, reopensAtPosition: true))
        #expect(answer(only: false) == nil, "a codec AVPlayer cannot play stays local")
        #expect(answer(.native) == nil)
        #expect(answer(codec: AV_CODEC_ID_AV1) == nil, "an Apple TV has no AV1 decoder")
    }

    @Test("with the transcode route on, an upscaled AV1 title moves too")
    func upscaledAV1TakesTheTranscodeRoute() {
        func decide(_ codec: AVCodecID, onlyForUpscale: Bool = true, receiver: Bool = false,
                    live: Bool = false) -> AirPlayTranscodeDecision {
            let routing = AirPlayTranscodeDecision.softwareRouting(
                routedSoftware: true, upscaled: true, onlyForUpscale: onlyForUpscale, receiverHoldsRoute: receiver)
            return AirPlayTranscodeDecision.decide(
                enabled: true,
                source: .init(codecID: codec, width: 1280, height: 720, isTenBit: false, isHDR: false,
                              routedSoftware: routing.routedSoftware, isLive: live,
                              softwareOnlyStage: routing.upscalerStage),
                refusals: .init(), hardwareEncoder: { _ in true })
        }
        #expect(decide(AV_CODEC_ID_AV1).codec == .hevc)
        #expect(decide(AV_CODEC_ID_VP9, onlyForUpscale: false).codec == .hevc)
        #expect(decide(AV_CODEC_ID_H264) == .notTaken(.receiverPlaysSource), "the native route hands it over")
        #expect(decide(AV_CODEC_ID_AV1, live: true) == .notTaken(.live))
        #expect(decide(AV_CODEC_ID_AV1, receiver: true) == .notTaken(.softwareOnlyStage))
    }

    @Test @MainActor func onlyTheUpscalerHoldingThePathSetsTheFlag() throws {
        #expect(!AetherEngine.upscalerHoldsSoftwarePath(
            softwareOnlyForUpscale: true, bitstreamsTrack: true, hostAskedForSoftware: false),
                "a bitstreamed track needs the software path itself")
        #expect(!AetherEngine.upscalerHoldsSoftwarePath(
            softwareOnlyForUpscale: true, bitstreamsTrack: false, hostAskedForSoftware: true))
        let engine = AetherEngine()
        engine.sourceSoftwareOnlyForUpscale = true
        engine.updateUpscalerHoldsSoftwarePath()
        #expect(engine.upscalerHoldsSoftwarePath)
        engine.sourceSoftwareOnlyForUpscale = false
        engine.updateUpscalerHoldsSoftwarePath()
        #expect(!engine.upscalerHoldsSoftwarePath)
    }

    @Test @MainActor func aSourceResetForgetsTheUpscalersReceiverAnswer() throws {
        let engine = AetherEngine()
        engine.upscaleRouteReceiverAnswer = true
        engine.upscalerHoldsSoftwarePath = true
        #expect(engine.airPlayRouteReceiverAtLoad == nil)
        engine.stop()
        #expect(!engine.upscaleRouteReceiverAnswer && !engine.upscalerHoldsSoftwarePath)
        #expect(engine.airPlayRouteReceiverAtLoad == nil)
    }

    @Test("AE#1545: a receiver reported during a seek is rechecked when the seek lands")
    @MainActor
    func receiverReportedDuringASeek() throws {
        let engine = try AetherEngine()
        var rechecks = 0
        engine.airPlayRouteRecheckForTesting = { rechecks += 1 }
        engine.state = .seeking
        engine.setAirPlayReceiverShowsVideo(true)
        #expect(rechecks == 0)
        engine.state = .playing
        #expect(rechecks == 1)
    }

    @Test("AE#1547: a ready item the player says it does not have means the receiver took the picture")
    func unreportedReceiver() {
        func took(noItem: Bool = true, ready: Bool = true, active: Bool = false, receiver: Bool = true) -> Bool {
            AetherEngine.receiverTookPictureUnreported(waitsForNoItem: noItem, itemIsReady: ready,
                                                       airPlayActive: active, videoReceiverHoldsRoute: receiver)
        }
        #expect(took())
        #expect(!took(noItem: false))
        #expect(!took(ready: false))
        #expect(!took(active: true), "already on the receiver's address")
        #expect(!took(receiver: false), "a HomePod, or a host that reports nothing")
    }

    /// AE#1542: `load` returned at `.loading` for a paused mount, its recheck did nothing there, and the
    /// receiver kept the raw AV1 until the host toggled its answer.
    @Test("a load that ends before its session settles rechecks the receiver once it does")
    @MainActor func owedRecheckRunsWhenTheSessionSettles() {
        let engine = AetherEngine()
        defer { engine.stop() }
        var rechecks = 0
        engine.airPlayRouteRecheckForTesting = { rechecks += 1 }
        engine.state = .loading
        engine.recheckAirPlayRouteWhenSettled()
        #expect(rechecks == 0)
        engine.state = .paused
        #expect(rechecks == 1)
        engine.state = .playing
        #expect(rechecks == 1, "owed once")
        // Autoplay: settled already at the end of the load.
        engine.recheckAirPlayRouteWhenSettled()
        #expect(rechecks == 2)
        // A rebuild's own load ends while the rebuild is still marked as running.
        engine.sessionPreservingReloadInFlight = true
        engine.recheckAirPlayRouteWhenSettled()
        #expect(rechecks == 2)
        engine.sessionPreservingReloadInFlight = false
        #expect(rechecks == 3)
        // A seek made while the load ran lands first.
        engine.state = .loading
        engine.recheckAirPlayRouteWhenSettled()
        engine.isSeeking = true
        engine.state = .paused
        #expect(rechecks == 3)
        engine.isSeeking = false
        #expect(rechecks == 4)
        // A load that failed or was stopped owes nothing to the next session.
        engine.state = .loading
        engine.recheckAirPlayRouteWhenSettled()
        engine.stop()
        engine.state = .playing
        #expect(rechecks == 4)
    }

    /// The software route publishes `.paused` inside `load`. The reload started there superseded the load, so
    /// the host's own `load()` threw `CancellationError` (AE#1542).
    @Test("a receiver reported while a load runs is rechecked when the load returns")
    @MainActor func owedRecheckWaitsForTheLoad() {
        let engine = AetherEngine()
        defer { engine.stop() }
        var rechecks = 0
        engine.airPlayRouteRecheckForTesting = { rechecks += 1 }
        let generation = engine.loadGeneration
        engine.beginLoadInFlight(generation)
        engine.state = .loading
        engine.recheckAirPlayRouteWhenSettled()
        engine.state = .paused
        #expect(rechecks == 0)
        engine.endLoadInFlight(generation)
        #expect(rechecks == 1)
        // A load that returns while still loading is rechecked once its item is ready.
        engine.beginLoadInFlight(generation)
        engine.state = .loading
        engine.recheckAirPlayRouteWhenSettled()
        engine.endLoadInFlight(generation)
        #expect(rechecks == 1)
        engine.state = .paused
        #expect(rechecks == 2)
    }

    @Test("the host's 'show it on the TV' action is offered only where it moves the picture")
    func canMoveToReceiver() {
        #expect(AetherEngine.airPlayPictureCanMoveToReceiver(
            staysLocal: true, interlaceReceiverAtLoad: false, reopensAtPosition: true))
        // VP9, MPEG-2, a host-forced software path: interlace did not decide the route.
        #expect(!AetherEngine.airPlayPictureCanMoveToReceiver(
            staysLocal: true, interlaceReceiverAtLoad: nil, reopensAtPosition: true))
        // Already on the native route for the receiver, or the picture is not local at all.
        #expect(!AetherEngine.airPlayPictureCanMoveToReceiver(
            staysLocal: true, interlaceReceiverAtLoad: true, reopensAtPosition: true))
        #expect(!AetherEngine.airPlayPictureCanMoveToReceiver(
            staysLocal: false, interlaceReceiverAtLoad: false, reopensAtPosition: true))
        // Forward-only VOD or a custom source.
        #expect(!AetherEngine.airPlayPictureCanMoveToReceiver(
            staysLocal: true, interlaceReceiverAtLoad: false, reopensAtPosition: false))
    }

    @Test("reload only on a real change of a settled, reopenable session the interlace rule routed")
    func reloadDecision() {
        // Viewer picks the Apple TV mid-session, then lets go again.
        #expect(AetherEngine.interlaceRouteNeedsReload(
            receiverAtLoad: false, receiverNow: true, sessionSettled: true, reopensAtPosition: true))
        #expect(AetherEngine.interlaceRouteNeedsReload(
            receiverAtLoad: true, receiverNow: false, sessionSettled: true, reopensAtPosition: true))
        // Route notifications that change nothing about the receiver.
        #expect(!AetherEngine.interlaceRouteNeedsReload(
            receiverAtLoad: true, receiverNow: true, sessionSettled: true, reopensAtPosition: true))
        // Interlace had no say (progressive, refuted by the #232 sample, other codec).
        #expect(!AetherEngine.interlaceRouteNeedsReload(
            receiverAtLoad: nil, receiverNow: true, sessionSettled: true, reopensAtPosition: true))
        // Loading or mid-reload: that load decides with the current receiver itself.
        #expect(!AetherEngine.interlaceRouteNeedsReload(
            receiverAtLoad: false, receiverNow: true, sessionSettled: false, reopensAtPosition: true))
        // Forward-only VOD or a custom source cannot reopen at the playhead.
        #expect(!AetherEngine.interlaceRouteNeedsReload(
            receiverAtLoad: false, receiverNow: true, sessionSettled: true, reopensAtPosition: false))
    }

    @Test("a custom source the interlace rule routed waits for the host's load when the receiver answer changes")
    func customSourceAwaitsHostLoad() {
        // Viewer picks the Apple TV on a software-deinterlaced file, then lets go of it on the native route.
        #expect(AetherEngine.airPlayRouteAwaitsLoad(
            receiverAtLoad: false, receiverNow: true, reopensAtPosition: false, customSourceIsSeekable: true))
        #expect(AetherEngine.airPlayRouteAwaitsLoad(
            receiverAtLoad: true, receiverNow: false, reopensAtPosition: false, customSourceIsSeekable: true))
        // The answer the route was decided with still holds.
        #expect(!AetherEngine.airPlayRouteAwaitsLoad(
            receiverAtLoad: true, receiverNow: true, reopensAtPosition: false, customSourceIsSeekable: true))
        // Interlace had no say in the route.
        #expect(!AetherEngine.airPlayRouteAwaitsLoad(
            receiverAtLoad: nil, receiverNow: true, reopensAtPosition: false, customSourceIsSeekable: true))
        // A URL source reloads by itself (`interlaceRouteNeedsReload`); the host has nothing to do.
        #expect(!AetherEngine.airPlayRouteAwaitsLoad(
            receiverAtLoad: false, receiverNow: true, reopensAtPosition: true, customSourceIsSeekable: false))
        // A forward-only custom source has no playhead to load again at.
        #expect(!AetherEngine.airPlayRouteAwaitsLoad(
            receiverAtLoad: false, receiverNow: true, reopensAtPosition: false, customSourceIsSeekable: false))
    }

    /// Audit LOAD-207: the catch restored the old answer whenever the field still read the new one.
    /// A host load that superseded the reload and routed with no receiver writes that same value, and
    /// the restore then told the new session it was loaded under a receiver, so picking an Apple TV
    /// later never moved its picture.
    @Test("a failed reload restores the old receiver answer only when no load ran since the decision")
    func failedReloadRestore() {
        // Threw before its teardown (a refused reload): the session is the one the decision saw.
        #expect(AetherEngine.interlaceReloadFailureRestoresReceiver(
            generationAtDecision: 7, generationNow: 7, receiverAtLoadNow: false, receiverNow: false))
        // A host load superseded it and decided the route itself, with the same answer.
        #expect(!AetherEngine.interlaceReloadFailureRestoresReceiver(
            generationAtDecision: 7, generationNow: 9, receiverAtLoadNow: false, receiverNow: false))
        // The reload's own load failed after its teardown.
        #expect(!AetherEngine.interlaceReloadFailureRestoresReceiver(
            generationAtDecision: 7, generationNow: 8, receiverAtLoadNow: nil, receiverNow: true))
        // Something else wrote another answer meanwhile.
        #expect(!AetherEngine.interlaceReloadFailureRestoresReceiver(
            generationAtDecision: 7, generationNow: 7, receiverAtLoadNow: true, receiverNow: false))
    }
}
