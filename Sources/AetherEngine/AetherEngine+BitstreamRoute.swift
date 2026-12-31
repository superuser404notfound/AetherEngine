import Foundation

/// A passthrough session whose conditions change mid-playback. Bursts only survive at speed 1, on an HDMI
/// route, at the transport's rate: a speed change, a move to AirPods or a session that comes back at
/// another rate would play them as noise. Each rebuilds at the playhead, where `bitstreamPolicy` decides
/// again, the way a shaping change does. Until the rebuild lands, `AudioOutput` keeps stretched bursts
/// silent.
extension AetherEngine {

    /// Whether the audio playing now leaves as IEC 61937 bursts.
    var sessionSendsBitstream: Bool {
        if let host = softwareHost, case .bitstream = host.audioRoute { return true }
        if let host = audioHost, case .bitstream = host.audioRoute { return true }
        return false
    }

    /// Stops the bursts whenever this session's policy no longer sends its track. Starts them again only
    /// after a speed change took them away and the speed is back at 1: any other decoded session
    /// (a picture that keeps the native route, a transport tvOS refused) would rebuild into the same
    /// decision on every call. A route that returns to HDMI keeps decoding until the next load; the MAT
    /// detour changes the route itself. A request that meets a load or a rebuild in flight is kept and
    /// runs when it ends.
    func reconcileBitstreamRoute(reason: String) {
        guard loadedOptions.sendsAnyBitstream else { return }
        guard state != .loading, !bitstreamReanchorInFlight, !bitstreamPrepareInFlight else {
            bitstreamReconcileOwed = true
            return
        }
        bitstreamReconcileOwed = false
        if playbackBackend == .software { updateUpscalerHoldsSoftwarePath() }
        let sends = sessionSendsBitstream
        let candidate = bitstreamPassthroughCandidate()
        let stop = sends && !candidate
        let start = !sends && bitstreamYieldedToSpeed && (desiredRate ?? 1) == 1
        let retransport = sends && candidate && bitstreamTransportChangedUnderHost
        guard stop || start || retransport else { return }
        guard Self.audioDelayRecutIsPossible(state: state, isLive: isLive, liveWindow: liveWindow),
              sessionReloadRefusal == nil else {
            EngineLog.emit("[Passthrough] \(reason): would \(stop ? "stop" : retransport ? "move" : "start") the bursts, but this "
                           + "session cannot rebuild at the playhead; the next load decides", category: .engine)
            return
        }
        bitstreamYieldedToSpeed = stop && (desiredRate ?? 1) != 1
        bitstreamTransportChangedUnderHost = false
        let refused = bitstreamStepDownRefusals
        bitstreamStepDownRefusals = []
        let generation = loadGeneration
        bitstreamReanchorInFlight = true
        let goal = stop ? "decode" : retransport ? "send bursts on another transport" : "send bursts"
        EngineLog.emit("[Passthrough] \(reason): rebuilding at the playhead to \(goal)", category: .engine)
        Task { @MainActor in
            // The audio server that crashed under eight channels takes seconds to come back, and an item
            // mounted before that failed with -11800/-19221 instead of decoding (AE#1302).
            // The session can end or fail during the wait, so its state is checked again.
            let goes = await self.waitForMediaServices(generation: generation)
                && Self.audioDelayRecutIsPossible(state: self.state, isLive: self.isLive, liveWindow: self.liveWindow)
                && self.sessionReloadRefusal == nil
            if goes {
                // The dying Remote IO may have asked for this same rebuild meanwhile.
                self.bitstreamTransportChangedUnderHost = false
                if self.loadGeneration == generation { self.bitstreamRefusedForRebuild = refused }
                do { try await self.reloadAtCurrentPosition() } catch {
                    EngineLog.emit("[Passthrough] rebuild for \(reason) did not finish: \(error)", category: .engine)
                }
            }
            self.bitstreamRefusedForRebuild = []
            self.bitstreamReanchorInFlight = false
            if self.bitstreamReconcileOwed { self.reconcileBitstreamRoute(reason: "after the rebuild") }
        }
    }

    /// Where an audio switch rebuilds: the software host when the host prefers it, when the new track goes
    /// as bursts (AE#1338), or when the AirPlay transcode no longer applies.
    nonisolated static func audioSwitchTargetsSoftwarePath(preferenceRoutesSoftware: Bool, switchSendsBitstream: Bool,
                                                           transcodeDropped: Bool) -> Bool {
        preferenceRoutesSoftware || switchSendsBitstream || transcodeDropped
    }

    /// Whether an audio switch on the native host should move to the software host because the new track
    /// goes to the receiver as bursts (AE#1338). Asks tvOS what `load` asks before it decides. Never for a
    /// picture only the native route shows (Dolby Vision the software path cannot represent), a live or
    /// transcoded session, or any session but a picture on the native host: the software host decides in
    /// its factory, and an audio-only session keeps its own host. The native item pauses before tvOS is
    /// asked, so the probe's session calls do not land under audio that is still playing.
    func audioSwitchTakesBitstream(to streamIndex: Int32?, onNativeVideoHost: Bool, transcodes: Bool) async -> Bool {
        guard onNativeVideoHost, !transcodes, loadedOptions.sendsAnyBitstream, !loadedOptions.isLive,
              let streamIndex, let track = audioTracks.first(where: { $0.id == Int(streamIndex) }) else { return false }
        let generation = loadGeneration
        await BitstreamOutput.refreshRoute()
        guard loadGeneration == generation,
              bitstreamPolicy.candidate(for: track) != nil else { return false }
        guard !VideoRoutingPolicy.softwarePathCannotRepresent(
            codecID: lastDetectedVideoCodec, dvProfile: routedDVProfile, dvBlCompatID: sourceDVBLCompatID,
            presentsDolbyVisionBaseLayer: false, opensProfile5: sourceOpensProfile5InSoftware) else {
            EngineLog.emit("[AetherEngine] bitstream passthrough: track \(streamIndex) stays decoded, the picture "
                           + "needs the native route", category: .engine)
            return false
        }
        nativeHost?.pause()
        // The load's answer stands: a paused AVPlayer can still hold its MAT link, which reads like the
        // setting, so asking again here would keep the AE#1302 case native.
        if bitstreamContinuousAudio == nil { await resolveBitstreamContinuousAudio() }
        await checkBitstreamTransport(for: bitstreamPolicy.candidate(for: track),
                                      sourceSampleRate: track.sampleRate > 0 ? track.sampleRate : 48_000)
        guard let codec = bitstreamPolicy.codec(for: track) else { return false }
        EngineLog.emit("[AetherEngine] bitstream passthrough: track \(streamIndex) goes as \(codec), the switch "
                       + "takes the software host (AE#1338)", category: .engine)
        return true
    }

    /// Remote IO did not start, went away or lost the HDMI clock, and the session is silent. The first time a source sees it, the session rebuilds at the playhead and the
    /// bursts get a fresh Remote IO. The second time, the source decodes. An interruption counts as
    /// neither: its end rebuilds (`bitstreamRemoteIORetryOwed`). A media services reset, or a
    /// failure while the services are down, rebuilds without counting. Reports from a host that is no longer
    /// the session's are dropped.
    func bitstreamOutputFailureReporter(for host: AnyObject) -> @Sendable (BurstOutputFailure) -> Void {
        let id = ObjectIdentifier(host)
        return { [weak self] failure in
            Task { @MainActor in self?.noteBitstreamOutputFailure(failure, from: id) }
        }
    }

    func noteBitstreamOutputFailure(_ failure: BurstOutputFailure, from host: ObjectIdentifier) {
        let current = softwareHost.map(ObjectIdentifier.init) ?? audioHost.map(ObjectIdentifier.init)
        guard current == host, sessionSendsBitstream, let source = trackLedgerSource else { return }
        if failure.kind == .interrupted {
            bitstreamRemoteIORetryOwed = true
            EngineLog.emit("[Passthrough] \(failure.reason); rebuilding when it ends", category: .engine)
            return
        }
        // A failure while media services are down says nothing about the source.
        guard failure.counts, !mediaServicesAreDown else {
            bitstreamTransportChangedUnderHost = true
            reconcileBitstreamRoute(reason: "\(failure.reason), rebuilding")
            return
        }
        let now = ContinuousClock.now
        let count = Self.bitstreamFailureCount(after: bitstreamOutputFailures, on: source,
                                               since: bitstreamOutputFailedAt.map { now - $0 })
        bitstreamOutputFailedAt = now
        bitstreamOutputFailures = (source, count)
        if count == 1 { bitstreamTransportChangedUnderHost = true }
        reconcileBitstreamRoute(reason: count == 1 ? "\(failure.reason), trying Remote IO again"
                                                   : "\(failure.reason) again, decoding this source")
    }

    /// A rebuild that then played this long worked. Without it, two sleeps during a long film, each of which
    /// takes the HDMI clock, would leave the rest of it decoded.
    nonisolated static let bitstreamFailureForgottenAfter: Duration = .seconds(300)

    /// The count after one more counted failure on `source`: up by one on the same source, 1 on another or
    /// when the last one is long past.
    nonisolated static func bitstreamFailureCount(
        after previous: (source: String, count: Int)?, on source: String, since: Duration? = nil
    ) -> Int {
        guard let previous, previous.source == source, (since ?? .zero) < bitstreamFailureForgottenAfter else { return 1 }
        return previous.count + 1
    }

    /// The interruption that took Remote IO ended: the bursts get a fresh one at the playhead.
    func settleBitstreamRetryAfterInterruption() {
        guard bitstreamRemoteIORetryOwed else { return }
        bitstreamRemoteIORetryOwed = false
        guard sessionSendsBitstream else { return }
        bitstreamTransportChangedUnderHost = true
        reconcileBitstreamRoute(reason: "the interruption that took Remote IO ended")
    }

    /// Whether Remote IO failed this source twice (`noteBitstreamOutputFailure`).
    var bitstreamOutputGaveUp: Bool {
        guard let failures = bitstreamOutputFailures else { return false }
        return failures.count >= 2 && failures.source == trackLedgerSource
    }
}
