import Foundation

/// AE#561: the rung under every native recovery, taken when AVPlayer refuses the media itself.
///
/// The recoveries above this one all answer the same bytes again: the #93 revive reloads the item at
/// the position that died, and the stage-2 chain refills the same segment. Against a transient that
/// is exactly right. Against a segment Apple's parser refuses on its merits it is a loop, and the
/// reporter's capture shows it ending the session with the replacement item dying 62 ms after the
/// first. `SoftwarePlaybackHost` decodes with libavcodec, which skips such a frame and plays on, and
/// it reads the demuxer directly rather than the loopback HLS, so it steps around a local-server
/// wedge too.
///
/// The rebuild is `reloadAtCurrentPosition(applying:)`, which keeps the session: same playhead, same
/// subtitle carryover, same external-track registry. Its own `decodePathRefusal` is what decides
/// whether the software path can serve this source at all, so a source it cannot serve costs a
/// refusal here rather than a second dead session.
extension AetherEngine {
    /// What the session can offer right now. Every site that asks reads it here, so a term added to
    /// `Availability` reaches the host's failure probe, the AE#627 offer and the escalation itself
    /// (audit LOAD-R203).
    @MainActor
    var currentEscalationAvailability: SoftwarePathEscalation.Availability {
        SoftwarePathEscalation.Availability(
            alreadyEscalated: softwarePathEscalationBudget.isSpent,
            preferredDecodePath: loadedOptions.preferredDecodePath,
            nativeRemoteHLS: loadedOptions.nativeRemoteHLS,
            hostAllowsEscalation: loadedOptions.escalatesToSoftwarePath,
            finitePlaylist: !loadedOptions.isLive,
            rebuildPossible: sessionReloadRefusal == nil)
    }

    @MainActor
    func handleVODVideoConfigurationChange(session: HLSVideoEngine, epoch: UInt64,
                                           summary: String, generation: UInt64,
                                           reportRefusal: Bool = true) async {
        guard loadGeneration == generation, nativeVideoSession === session,
              session.pendingVODVideoConfigurationMismatch?.epoch == epoch else { return }
        let request = SoftwarePathEscalation.Request(
            domain: SoftwarePathEscalation.videoConfigurationErrorDomain, code: 0,
            message: summary, positionSeconds: positionForSessionRebuild)
        let allowed = SoftwarePathEscalation.shouldEscalate(
            errorDomain: request.domain, availability: currentEscalationAvailability)
        guard allowed else {
            if reportRefusal, !softwarePathEscalationBudget.isSpent { publishError(Self.absorbedFailure(request)) }
            return
        }
        await escalateToSoftwarePath(request, expectedGeneration: generation)
    }


    /// The route the native session is serving now, nil without one.
    @MainActor
    var currentMediaPlaylistRoute: SoftwarePathEscalation.MediaPlaylistRoute? {
        guard let session = nativeVideoSession else { return nil }
        return SoftwarePathEscalation.MediaPlaylistRoute(
            isH264: session.servedVideoIsH264,
            sourceIsHDR: session.servedSourceIsHDR,
            servingMasterPlaylist: session.servingMasterPlaylist,
            panelKnownInSDR: SoftwarePathEscalation.panelKnownInSDR(
                refusalLatched: Self.panelRefusedHDRMaster,
                displayEligibleForHDR: sessionObservedDisplayCaps?.supportsHDR))
    }

    /// Move an H.264 HDR session that plays the media playlist to a panel in SDR onto the software path,
    /// where AVPlayer would show it in wrong colours (`SoftwarePathEscalation.h264HDRMediaPlaylistGoesToSoftware`).
    /// Asked once the route has settled at load and again after a master fallback. The media item is
    /// already mounted when this runs, and the rebuild replaces it straight away, as the one escalation per
    /// session a CoreMedia refusal takes. `route` and `mediaPlaylistMisconverts` are parameters so a test
    /// on any platform can drive the decision. Returns whether a rebuild was scheduled.
    @MainActor @discardableResult
    func escalateH264HDRMediaPlaylistIfDue(
        code: Int, expectedGeneration: UInt64,
        route: SoftwarePathEscalation.MediaPlaylistRoute? = nil,
        mediaPlaylistMisconverts: Bool = SoftwarePathEscalation.mediaPlaylistMisconvertsH264HDR
    ) -> Bool {
        guard let route = route ?? currentMediaPlaylistRoute,
              SoftwarePathEscalation.h264HDRMediaPlaylistGoesToSoftware(
                route, mediaPlaylistMisconverts: mediaPlaylistMisconverts) else { return false }
        let request = SoftwarePathEscalation.Request(
            domain: SoftwarePathEscalation.h264HDRMediaPlaylistErrorDomain, code: code,
            message: "an H.264 HDR source plays the media playlist to a panel in SDR, which AVPlayer shows "
                + "in wrong colours on this platform",
            positionSeconds: positionForSessionRebuild)
        guard SoftwarePathEscalation.shouldEscalate(
            errorDomain: request.domain, availability: currentEscalationAvailability) else {
            EngineLog.emit(
                "[AetherEngine] H.264 HDR on the media playlist (code=\(code)); the software path is not "
                + "on offer for this session, so it stays on the media playlist", category: .engine)
            return false
        }
        Task { @MainActor in
            await self.escalateToSoftwarePath(request, expectedGeneration: expectedGeneration)
        }
        return true
    }

    /// Rebuild this session on the software path, once, because the native one refused the media.
    /// `expectedGeneration` is the session the failure was raised under (audit LIF-103).
    @MainActor
    func escalateToSoftwarePath(_ request: SoftwarePathEscalation.Request, expectedGeneration: UInt64) async {
        // Audit LIF-103: a stop() or a new load() between the failure and this job ended that session;
        // its options and budget now belong to whatever replaced it.
        guard loadGeneration == expectedGeneration else {
            EngineLog.emit(
                "[AetherEngine] #561 escalation dropped: the session it was raised for has ended",
                category: .engine)
            return
        }
        // The callers decided whether the rung is on offer, rebuild refusal included (audit LOAD-204). A
        // rebuild the session cannot take is refused further down, and that failure is published there.
        var availability = currentEscalationAvailability
        availability.rebuildPossible = true
        guard SoftwarePathEscalation.shouldEscalate(errorDomain: request.domain, availability: availability)
        else { return }
        // The host's probe read mount-time options and the #93 rung does not consult it at all, so
        // the decision is made again here, against what the session is actually running on.
        guard softwarePathEscalationBudget.take() else { return }

        let absorbed = Self.absorbedFailure(request)
        let duringStartup = waitingLoadGenerations.contains(loadGeneration)
        // AE#629 round 3: the position the rebuild resumes at, not the host's reading at the refusal.
        // Under a mount a load() of the host's own raised, AVPlayer's clock reads the start of the
        // segment it decodes up from until the mount seek lands (12.00 s under 15.90 s on the
        // reporter's box), so the event and the rebuild disagreed by that gap.
        let resumesAt = positionForSessionRebuild

        let verdict: String
        switch request.domain {
        case SoftwarePathEscalation.liveJoinErrorDomain:
            verdict = "the native route cannot open this live bitstream"
        case SoftwarePathEscalation.h264HDRMediaPlaylistErrorDomain:
            verdict = "an H.264 HDR source plays the media playlist to a panel in SDR (code=\(request.code)), which shows it in wrong colours here"
        default:
            verdict = "AVPlayer refused the media (\(request.domain)/\(request.code))"
        }
        EngineLog.emit(
            "[AetherEngine] #561 \(verdict) at "
            + "\(String(format: "%.2f", resumesAt))s; rebuilding this session on the "
            + "software path, which decodes it with libavcodec instead"
            + (duringStartup ? " (the waiting load follows it)" : "") + ": \(request.message)",
            category: .engine
        )
        softwarePathEscalations.send(SoftwarePathEscalationEvent(
            absorbedFailure: absorbed,
            positionSeconds: resumesAt,
            duringStartup: duringStartup))

        let rebuild = startTakeoverRebuild { $0.preferredDecodePath = .software }

        do {
            try await rebuild.value
            EngineLog.emit(
                "[AetherEngine] #561 rebuilt on the software path", category: .engine)
        } catch is CancellationError {
            // Audit CORE-1: a stop() or a new load() superseded the rebuild. The session this
            // failure belonged to is gone, and `.error` would land on whatever replaced it.
            EngineLog.emit(
                "[AetherEngine] #561 software rebuild superseded; nothing to surface",
                category: .engine)
        } catch {
            // AE#629: a rebuild that failed after its teardown has already surfaced its own failure,
            // and a load() that followed it threw that same error. Publishing the absorbed one on top
            // would hand the host two `.error`s for one failure, the second contradicting the throw.
            // The absorbed failure is not lost: `softwarePathEscalations` carried it. Audit LIF-103:
            // asked of the generation, not of `state`, which does not say whose failure it holds.
            guard loadGeneration == expectedGeneration else {
                EngineLog.emit(
                    "[AetherEngine] #561 the software rebuild failed after its teardown (\(error)); "
                    + "its own failure is the one surfaced",
                    category: .engine)
                return
            }
            // The H.264 HDR media playlist move is not a failure: the native item still plays, only in
            // the wrong colours, so a refused rebuild leaves it playing instead of closing the player.
            if request.domain == SoftwarePathEscalation.h264HDRMediaPlaylistErrorDomain {
                EngineLog.emit(
                    "[AetherEngine] #561 the software path cannot serve this session (\(error)); "
                    + "it stays on the media playlist",
                    category: .engine)
                return
            }
            // The rung is gone and the failure was never surfaced, so it has to be surfaced here or
            // the session would sit on a picture that stopped with nothing said.
            EngineLog.emit(
                "[AetherEngine] #561 the software path cannot serve this session (\(error)); "
                + "surfacing the original failure",
                category: .engine
            )
            publishError(absorbed)
        }
    }

    /// Start a rebuild of this session that the engine decided on itself (AE#561 software path, AE#641
    /// video-only), in a shape a `load()` still waiting on the session's startup can follow.
    ///
    /// AE#629: that load is about to be superseded by the rebuild's own. It follows the rebuild instead
    /// of unwinding, and the rebuild continues its #361 startup sequence rather than dropping the
    /// host's bar back to zero.
    @MainActor
    func startTakeoverRebuild(applying change: @escaping @Sendable (inout LoadOptions) -> Void) -> Task<Void, Error> {
        let supersededGeneration = loadGeneration
        let duringStartup = waitingLoadGenerations.contains(supersededGeneration)
        let rebuild = Task { @MainActor in
            // Both are armed where nothing can run before the rebuild's teardown consumes them, and
            // withdrawn after, for the paths that never reach one (a correction refused up front).
            // The takeover is only CLAIMED by that teardown, and only if the session it ends is still
            // the one that failed: a rebuild refused before it tore anything down, or a host stop()
            // that got in first, must leave the waiting load to unwind as the host's own.
            // The failure's session is already gone: rebuilding now would tear down its successor.
            guard self.loadGeneration == supersededGeneration else { throw CancellationError() }
            if duringStartup { self.continueStartupAcrossReroute() }
            self.softwarePathTakeoverArm = supersededGeneration
            defer {
                self.abandonStartupContinuation()
                self.softwarePathTakeoverArm = nil
            }
            _ = try await self.reloadAtCurrentPosition(applying: change)
        }
        softwarePathRebuild = rebuild
        return rebuild
    }

    /// Called by a teardown about to end `loadGeneration`: when that teardown is the engine's own
    /// rebuild, a `load()` still waiting on the ended generation follows the rebuild (AE#629).
    @MainActor
    func claimSoftwarePathTakeover() {
        guard let armed = softwarePathTakeoverArm else { return }
        softwarePathTakeoverArm = nil
        guard armed == loadGeneration, let rebuild = softwarePathRebuild else { return }
        softwarePathTakeover = SoftwarePathEscalation.Takeover(
            supersededGeneration: armed, rebuild: rebuild)
    }

    /// The failure an escalation takes instead of surfacing, in the shape it would have surfaced in.
    nonisolated static func absorbedFailure(_ request: SoftwarePathEscalation.Request) -> PlaybackErrorInfo {
        PlaybackErrorInfo(
            kind: .nativeItemFailed,
            message: request.message,
            underlyingDomain: request.domain.isEmpty ? nil : request.domain,
            underlyingCode: request.code == 0 ? nil : request.code
        )
    }
}
