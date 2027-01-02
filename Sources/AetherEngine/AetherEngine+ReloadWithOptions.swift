import Foundation
import AetherLibavcodec

/// AE#460: a session-preserving reload that changes a `LoadOption`.
///
/// Every in-place rebuild a host could ask for was tied to a selection (an audio-track switch, a
/// subtitle-track switch, a disc-title switch) or replayed the session's own options verbatim
/// (`reloadAtCurrentPosition()`). An option a host needed to CORRECT mid-session could therefore
/// only be changed by a fresh `load()`, and a fresh load is not the same rebuild: `load` cannot
/// reach `subtitleSessionCarryover` or `isLiveRejoin`, both settable only from inside the engine,
/// so the id-exact external-subtitle registry, mid-session `addExternalSubtitleTrack`
/// registrations, the host's explicit subtitle authority (subtitles explicitly OFF included) and
/// the live rejoin contract are all wiped and re-derived by auto-selection. The correction bought
/// the viewer a visible restart and lost session state on the way.
///
/// This is that same reload with the options it replays taken from the host. Three rules make it
/// safe to hand a host the whole struct:
///
/// 1. **A field that NAMES the session is not correctable.** `isLive`, `audioOnly`,
///    `nativeRemoteHLS` and `sequentialOrigin` decide which pipeline the source is opened on, and
///    the engine writes the last two itself (the #154 / #168 remote-HLS reroute, the probe's
///    no-video fallback). Changing one is a different item, not a correction of this one.
/// 2. **A refusal costs nothing.** Both the identity check and the reloadability check run before
///    any teardown, so a refused correction leaves the session exactly as it was, playing.
/// 3. **The engine states what it took.** A reload that silently applied three quarters of a
///    correction would be worse than one that refused it, so the changed fields are named in the
///    log, the refused ones in the thrown error, and all of them in the returned
///    `SessionOptionCorrectionOutcome`. The third answer, a field the session owns, is neither
///    refused nor applied, so for a while it existed only in the log; a host had to parse a
///    diagnostic to learn what its own call had done (AE#464 round 4).
extension AetherEngine {

    /// Rebuild the session at the current playhead with one or more `LoadOptions` changed (#460).
    ///
    /// The closure is handed the options the session is CURRENTLY running on, which is not always
    /// what the host passed to `load`: the engine rewrites its own routing fields on a reroute.
    /// Change what needs correcting and leave the rest alone.
    ///
    /// ```swift
    /// try await engine.reloadAtCurrentPosition { $0.httpHeaders["Authorization"] = "Bearer \(fresh)" }
    /// ```
    ///
    /// Same contract as `reloadAtCurrentPosition()`: same teardown, same native-host preservation
    /// where the load allows it, same subtitle carryover and live rejoin, and the audio pick rides
    /// the load's own override. The changed options are installed into the session before the
    /// rebuild, so the internal reopens that follow (audio switch, background reload) replay the
    /// correction rather than reverting to the load-time value.
    ///
    /// Unlike `reloadAtCurrentPosition()`, which returns silently when a URL source has no session
    /// to rebuild (it throws only for a custom source, AE#526), this one always throws
    /// `AetherEngineError.sessionNotReloadable`: a host correcting a session needs to tell
    /// "corrected" from "did nothing" to decide whether to fall through to a fresh load.
    ///
    /// A correction whose every changed field is the session's own (`autoplay`) is answered without
    /// a rebuild: there is nothing for one to carry, and the teardown it used to spend was a visible
    /// restart bought for a field the rebuild decides for itself. The session is left exactly as it
    /// was, which is where a rebuild would have left it too.
    ///
    /// - Returns: what the correction did, as the same partition the log names. `applied` empty with
    ///   `sessionOwned` filled is the third answer, and `rebuilt` is false exactly there.
    /// - Throws: `AetherEngineError.loadIdentityNotCorrectable` when the closure changed a field
    ///   that names the session, `AetherEngineError.sessionNotReloadable` when this session cannot
    ///   be rebuilt in place, or whatever the underlying load throws. The first two leave the
    ///   session untouched.
    @discardableResult
    public func reloadAtCurrentPosition(
        applying change: (inout LoadOptions) -> Void
    ) async throws -> SessionOptionCorrectionOutcome {
        var proposed = loadedOptions
        change(&proposed)

        let refused = SessionOptionCorrection.refusedFields(from: loadedOptions, to: proposed)
        guard refused.isEmpty else {
            EngineLog.emit(
                "[AetherEngine] #460: correction refused, load identity is not correctable: "
                + refused.joined(separator: ", "),
                category: .engine
            )
            throw AetherEngineError.loadIdentityNotCorrectable(fields: refused)
        }

        if let refusal = sessionReloadRefusal {
            EngineLog.emit(
                "[AetherEngine] #460: correction refused, session cannot be rebuilt in place: \(refusal.rawValue)",
                category: .engine
            )
            throw AetherEngineError.sessionNotReloadable(refusal)
        }

        // AE#461: the decode-path escape is the one correction that can move the session to a host
        // that cannot serve this source. `load` catches both such sources, but only after the
        // routing decision, which on a correction is after the teardown; decide it here instead so
        // a refused correction still costs nothing (rule 2 above).
        if let refusal = SessionOptionCorrection.decodePathRefusal(
            routedSoftware: playbackBackend == .software,
            preferred: proposed.preferredDecodePath,
            codecID: lastDetectedVideoCodec,
            // AE#532: what the source is, not what its record claimed. A Profile 5 record the RPU
            // corrected is representable in software, so a flip to it is not refused.
            dvProfile: routedDVProfile,
            dvBLCompatID: sourceDVBLCompatID,
            opensProfile5: sourceOpensProfile5InSoftware,
            // The proposal's handling against the loaded source's base layer: a correction that turns
            // the base layer on and moves to software in one step is honoured, one that keeps the
            // Dolby Vision on a Profile 5 record is refused as before.
            presentsDolbyVisionBaseLayer: DolbyVisionRecordAudit.sessionHandling(
                option: proposed.dolbyVisionHandling, routedProfile: routedDVProfile,
                rpuMissing: sourceDolbyVisionRPUMissing) == .baseLayerOnly
                && sourceDolbyVisionBaseLayerPresentable,
            isLive: loadedOptions.isLive,
            hasCompanionAudioReader: (customReader as? LiveIngestSourceInfo)?.companionAudioReader != nil
        ) {
            EngineLog.emit(
                "[AetherEngine] #461: decode-path correction refused, the software path cannot serve "
                + "this session: \(refusal.rawValue)",
                category: .engine
            )
            throw AetherEngineError.sessionNotReloadable(refusal)
        }

        // The dual-layer route is chosen by `load`'s probe (el_type, geometry, budget, handling) and a custom
        // source's rebuild never re-runs it: it keeps the backend and the el_type the session came
        // up with. Decided here for the same reason as the decode-path escape above, before any
        // teardown, so the flip is refused instead of being logged as applied and ignored.
        if let refusal = SessionOptionCorrection.dualLayerRouteRefusal(
            isCustomSource: isCustomSource,
            current: loadedOptions,
            proposed: proposed,
            dvProfile: routedDVProfile,
            rpuMissing: sourceDolbyVisionRPUMissing
        ) {
            EngineLog.emit(
                "[AetherEngine] DV P7 dual-layer: preferDualLayerDolbyVision / dualLayerRoute / dolbyVisionHandling correction refused, "
                + "\(refusal.rawValue): a custom source keeps the route it was loaded with; load() it "
                + "again with the new option",
                category: .engine
            )
            throw AetherEngineError.sessionNotReloadable(refusal)
        }

        // #846: same shape as the dual-layer route above. Only the on flip is refused; the rebuild honours off.
        if let refusal = SessionOptionCorrection.upscaleRouteRefusal(
            isCustomSource: isCustomSource, current: loadedOptions, proposed: proposed
        ) {
            EngineLog.emit(
                "[AetherEngine] upscalesLowResolutionVideo / upscaleScaler / lineArt / upscalesFullHDVideo / ewaLanczos / upscaleYieldsToAtmos correction refused, \(refusal.rawValue): a custom "
                + "source keeps the route it was loaded with; load() it again with the new option",
                category: .engine
            )
            throw AetherEngineError.sessionNotReloadable(refusal)
        }

        // #957: the same shape for the picture processing.
        if let refusal = SessionOptionCorrection.videoProcessingRouteRefusal(
            isCustomSource: isCustomSource, current: loadedOptions, proposed: proposed
        ) {
            EngineLog.emit(
                "[AetherEngine] videoProcessing correction refused, \(refusal.rawValue): a custom source keeps "
                + "the route it was loaded with; load() it again with the new option",
                category: .engine
            )
            throw AetherEngineError.sessionNotReloadable(refusal)
        }

        // AE#1103: the same shape for the untagged colour reading.
        if let refusal = SessionOptionCorrection.untaggedVideoColorRefusal(
            isCustomSource: isCustomSource, current: loadedOptions, proposed: proposed
        ) {
            EngineLog.emit(
                "[AetherEngine] untaggedVideoColor correction refused, \(refusal.rawValue): a custom source keeps "
                + "the route it was loaded with; load() it again with the new option",
                category: .engine
            )
            throw AetherEngineError.sessionNotReloadable(refusal)
        }

        // A viewer who turns the stage on again asks for it to be tried again: an overrun or a disable the
        // process remembered (often a GPU still clocked down after a pause) would otherwise pick the
        // fallback for every later load, this one included, until the app restarts. After every refusal
        // above, so a correction that is turned down forgets nothing.
        if SessionOptionCorrection.turnsUpscaleOn(current: loadedOptions, proposed: proposed) {
            UpscaleCostMemories.forget()
            EngineLog.emit("[Upscale] turned on again: remembered overruns forgotten, the stage is tried as asked",
                           category: .engine)
        }

        // Stating the no-op matters for the same reason #364's teletext switch states it: a host
        // that corrected an option and saw a plain reload cannot otherwise tell "the correction was
        // already in force" from "the correction did not arrive".
        let changed = SessionOptionCorrection.changedFields(from: loadedOptions, to: proposed)
        // Round 3: a field the rebuild decides for itself is not a field this reload applies, and
        // naming it in the applied line was the last way left for a correction to read as done when
        // it was not. The transport is the session's own unless a background teardown left it none
        // to read, which is the condition `reloadAtCurrentPosition` makes the same call on.
        let resumesTornDownSession = backgroundTeardownSelection != nil
        let (applied, sessionOwned, loadDecided) = SessionOptionCorrection.partitionChanges(
            changed, sessionOwnsTransport: !resumesTornDownSession)
        if !applied.isEmpty || (sessionOwned.isEmpty && (loadDecided.isEmpty || resumesTornDownSession)) {
            EngineLog.emit(
                applied.isEmpty
                    ? "[AetherEngine] #460: reload applying no option change (session already on these options)"
                    : "[AetherEngine] #460: reload applying \(applied.joined(separator: ", "))",
                category: .engine
            )
        }
        if !sessionOwned.isEmpty {
            EngineLog.emit(
                "[AetherEngine] #460: \(sessionOwned.joined(separator: ", ")) not applied, the session "
                + "owns it: the rebuild comes back in the transport state the session is in, not the one "
                + "a mount was given (AE#464 round 2). Call play() / pause() to change it",
                category: .engine
            )
        }
        if !loadDecided.isEmpty {
            EngineLog.emit(
                "[AetherEngine] #460: \(loadDecided.joined(separator: ", ")) not applied to this session: "
                + "only a fresh load decides it (a rebuild keeps the session's display rate and position, "
                + "#853). It takes effect at the next load",
                category: .engine
            )
        }

        // Round 4: a correction the session decides for itself does not cost a teardown. Rule 2 says
        // a refusal costs nothing, and this third answer sat outside that rule: it paid a full
        // visible rebuild (measured by the reporter at 202 ms and a second native host) to arrive
        // where the session already was.
        //
        // Nothing is installed here on purpose, and that is the same answer the rebuild gives: the
        // reload writes the session's own transport over the mount flag before it replays the
        // options (`setLoadedAutoplay(sessionRebuildResumesPlaying)`), so a correction to `autoplay`
        // has never outlived the call. Writing the host's value on this path alone would make the
        // same field mean one thing when it travels by itself and another when a header rides along.
        // The one rebuild that DOES read the mount flag is the resume after a background teardown
        // (#357), and there the field is `applied` rather than session-owned, so it never arrives
        // here. `changed.isEmpty` is NOT this case and keeps rebuilding: a correction that changed
        // nothing is a documented way to ask for the rebuild itself.
        // #853: a load-decided field skips the rebuild only while a session is up. After a background
        // teardown this call IS the restore, and returning here left the host with no picture.
        if applied.isEmpty, !sessionOwned.isEmpty || (!loadDecided.isEmpty && !resumesTornDownSession) {
            EngineLog.emit(
                "[AetherEngine] #460: correction complete without a rebuild, every field it changed "
                + "is the session's own (AE#464 round 4)",
                category: .engine
            )
            // #853: a load-decided field is not applied to this session, but the loads the engine makes
            // from `loadedOptions` later (a title switch, the ingest reroute) must see the correction.
            if loadDecided.contains("inverseTelecine") { setLoadedInverseTelecine(proposed.inverseTelecine) }
            if loadDecided.contains("resumeSnapBackSeconds") {
                setLoadedResumeSnapBackSeconds(proposed.resumeSnapBackSeconds)
            }
            return SessionOptionCorrectionOutcome(
                applied: applied, sessionOwned: sessionOwned + loadDecided, rebuilt: false)
        }

        // AE#1157: a `dolbyVisionHandling` change that resolves to the handling this source already
        // plays under (`.baseLayerOnly` to `.baseLayerOnlyForProfile7` on a Profile 7, `.automatic` to it
        // on an 8.1) would rebuild into the route the session is on. Install it and keep the session.
        if !resumesTornDownSession, sessionOwned.isEmpty, loadDecided.isEmpty,
           SessionOptionCorrection.handlingChangeKeepsRoute(
               applied: applied, current: loadedOptions, proposed: proposed, routedProfile: routedDVProfile,
               rpuMissing: sourceDolbyVisionRPUMissing) {
            setLoadedDolbyVisionHandling(proposed.dolbyVisionHandling)
            EngineLog.emit(
                "[AetherEngine] #460: correction complete without a rebuild, dolbyVisionHandling="
                + "\(proposed.dolbyVisionHandling.rawValue) resolves to the handling this DV Profile "
                + "\(routedDVProfile ?? 0) source already plays under (AE#1157)",
                category: .engine
            )
            return SessionOptionCorrectionOutcome(applied: applied, sessionOwned: [], rebuilt: false)
        }

        // Install BEFORE the rebuild, not through it: the URL branch carries these options into
        // `load`, but the custom-source branch reaches `reloadWithAudioOverride`, which reads
        // `loadedOptions` field by field at reload time and never takes a struct. One write covers
        // both, and the didSet's route recompute cannot move (`nativeRemoteHLS` is refused above).
        let hdr10PlusHandlingChanged = proposed.hdr10PlusHandling != loadedOptions.hdr10PlusHandling
        applySessionOptionCorrection(proposed)
        if hdr10PlusHandlingChanged { forgetHDR10PlusEvidence() }
        // AE#560: a reload re-opens the source, which can come back with different codecs or a
        // different program, so the recording ends as a source reset rather than as a session end.
        // stopInternal's own call further down is then a no-op.
        //
        // It has to sit HERE rather than at the top of the call, which is where it landed first.
        // Four exits above this line never reach the rebuild - three refusals and the field the
        // session owns - and rule 2 says none of them may cost the session anything. From the top,
        // all four finished the recording and wrote `recordingState = .ended` while the session
        // played on, saying nothing. Nothing between this line and the rebuild can refuse.
        endRecordingIfRunning(reason: .sourceReset)
        try await reloadAtCurrentPosition()
        return SessionOptionCorrectionOutcome(
            applied: applied, sessionOwned: sessionOwned + loadDecided, rebuilt: true)
    }

    /// Why `reloadAtCurrentPosition` would rebuild nothing for this session, or nil when it can
    /// rebuild it (#460).
    ///
    /// `reloadAtCurrentPosition()` returns silently for `.noActiveSession` on a URL source and throws
    /// `sessionNotReloadable` on a custom source (AE#526). Read this to know beforehand, without
    /// having to time a rebuild out.
    public var sessionReloadRefusal: SessionReloadRefusal? {
        guard loadedURL != nil else { return .noActiveSession }
        if isCustomSource, !customSourceIsSeekable { return .customSourceNotSeekable }
        return nil
    }
}

/// What a session-preserving correction did (#460, AE#464 round 4).
///
/// A correction has three answers, not two. Refused throws, applied rebuilds, and a field the
/// SESSION owns is neither: `reloadAtCurrentPosition(applying:)` neither refuses it nor carries it,
/// so the call returned normally and a host had no way to tell that answer from a correction that
/// landed. It read `Void` and reported its own optimism. This is that partition, handed back in the
/// same words the log uses, so a wrapper can say what happened instead of parsing a diagnostic.
public struct SessionOptionCorrectionOutcome: Sendable, Equatable {

    /// The fields the correction changed and the rebuild carried, in `LoadOptions` order. Empty
    /// alongside an empty `sessionOwned` means the session was already on these options, which is
    /// still a rebuild.
    public let applied: [String]

    /// The fields the correction named that the session decides for itself, today `autoplay`. They
    /// are not installed: the rebuild writes the session's own transport over the mount flag anyway,
    /// so this answer means the session kept its value, and `play()` / `pause()` is what moves the
    /// transport.
    public let sessionOwned: [String]

    /// Whether the session was torn down and rebuilt at the playhead. False when every changed field
    /// was the session's own, where the rebuild would have carried nothing, and when the only change
    /// is a `dolbyVisionHandling` that resolves to the handling the source already plays under (AE#1157).
    public let rebuilt: Bool

    public init(applied: [String], sessionOwned: [String], rebuilt: Bool) {
        self.applied = applied
        self.sessionOwned = sessionOwned
        self.rebuilt = rebuilt
    }
}

/// Why a session cannot be rebuilt in place (#460).
public enum SessionReloadRefusal: String, Sendable, Equatable, CustomStringConvertible {
    /// No session: nothing has been loaded, or `stop()` cleared the source.
    case noActiveSession
    /// A custom `IOReader` source that reported itself non-seekable. The rebuild reopens the
    /// retained reader at the current position, which a forward-only origin cannot serve.
    case customSourceNotSeekable
    /// AE#461: the correction would move the session onto the software path, and this source is
    /// Dolby Vision without a base layer that it cannot show there: Profile 20, or a Profile 5 VideoToolbox
    /// does not open on the software host. The picture would render green and purple.
    /// Reached only from `reloadAtCurrentPosition(applying:)`, and only when the proposal moves a
    /// native session across; a session already on the software path is not moved by it.
    case softwarePathCannotRepresentSource
    /// AE#461: the correction would move a demuxed-audio live session onto the software path. The
    /// side-audio merge lives in the native path's segment producer, so the session would play
    /// silent. Same reachability as `softwarePathCannotRepresentSource`.
    case demuxedAudioLiveIsNativeOnly
    /// A correction of `preferDualLayerDolbyVision`, of `dualLayerRoute` while the preference is on, or of `dolbyVisionHandling` while the preference is on, on a Profile 7 session that plays from a custom
    /// `IOReader` source. The route is decided by `load()`'s probe, which a custom source's in-place
    /// rebuild does not re-run, so the change could not take effect. Call `load()` again with the
    /// new option. URL sources are not affected: their correction re-runs `load()`.
    case dualLayerRouteNeedsFreshLoad
    /// #846: a correction that turns `upscalesLowResolutionVideo` or `upscalesFullHDVideo` on, or changes
    /// `upscaleScaler` while the former is on (AE#1039), or `lineArt` while the line-art scaler is chosen (AE#1317), or `ewaLanczos` while a Lanczos plan can run,
    /// or `upscaleYieldsToAtmos` while upscaling is on, for a session that plays from a custom `IOReader` source. The route is decided by
    /// `load()`, which a custom source's in-place rebuild does not re-run, so the change could not take
    /// effect. Call `load()` again with the new option. Turning it off is honoured in place, and URL
    /// sources are not affected: their correction re-runs `load()`.
    case upscaleRouteNeedsFreshLoad
    /// #957: a correction that turns `videoProcessing` on, or changes its target while it is on, for a
    /// session that plays from a custom `IOReader` source. The route and the curve are decided by
    /// `load()`, which a custom source's in-place rebuild does not re-run. Call `load()` again with the new
    /// option. Turning it off is honoured in place, and URL sources are not affected: their correction
    /// re-runs `load()`.
    case videoProcessingRouteNeedsFreshLoad
    /// AE#1103: a correction that changes `untaggedVideoColor` for a session that plays from a custom
    /// `IOReader` source. The new description reaches the reopened stream, but the route and the display
    /// criteria are decided by `load()`, which a custom source's in-place rebuild does not re-run, so the
    /// panel would not follow. Call `load()` again with the new option. URL sources are not affected:
    /// their correction re-runs `load()`.
    case untaggedVideoColorNeedsFreshLoad

    public var description: String {
        switch self {
        case .noActiveSession: return "no active session"
        case .customSourceNotSeekable: return "the custom source is not seekable"
        case .softwarePathCannotRepresentSource:
            return "the software path cannot represent this source's Dolby Vision signal"
        case .demuxedAudioLiveIsNativeOnly:
            return "this live source's audio is delivered separately and merged on the native path only"
        case .dualLayerRouteNeedsFreshLoad:
            return "the dual-layer Dolby Vision route of a custom source is decided by load(), not by a rebuild"
        case .upscaleRouteNeedsFreshLoad:
            return "the low-resolution upscale route of a custom source is decided by load(), not by a rebuild"
        case .videoProcessingRouteNeedsFreshLoad:
            return "the picture processing route of a custom source is decided by load(), not by a rebuild"
        case .untaggedVideoColorNeedsFreshLoad:
            return "the colour route of a custom source's untagged stream is decided by load(), not by a rebuild"
        }
    }
}

/// The rules that decide which `LoadOptions` a running session can be corrected on (#460).
///
/// Split out of the engine so both halves are testable without one: the identity list is the
/// correctness-critical half and is compared field by field rather than by reflection, and
/// `LoadOptionsFieldInventoryTests` fails when a field is added to the struct without someone
/// deciding which half it belongs in.
enum SessionOptionCorrection {

    /// The fields that NAME the session rather than tune it: source pipeline and diagnostic identity.
    static let loadIdentityFields: [String] = [
        "sourceDiagnosticsContext",
        "isLive",
        "audioOnly",
        "nativeRemoteHLS",
        "prefersHLSIngest",
        "hlsIngestTimestampOrigin",
        "sequentialOrigin",
        "heldSourceConnection",
        "sharesSourceBytes",
        "sourceByteStoreMemoryBytes",
        "sharedOutputRole",
        "timelineOrigin",
        "decryption",
        "convertsHDR10PlusToDolbyVision",
    ]

    /// The fields a running SESSION owns, which a correction may name and the rebuild then decides
    /// for itself. Neither refused nor applied, which is the one shape a log line could not say.
    ///
    /// `autoplay` describes the first MOUNT, and a rebuild is not a mount: it comes back in the
    /// transport state the session is in (AE#464 round 2), so a correction that sets it was
    /// accepted, named inside `#460: reload applying ...` and then overwritten. The reporter read
    /// that off the code and asked for a doc word; the docs already said it, and the log did not,
    /// which is the half that a host actually reads while its correction is happening.
    static let sessionOwnedFields: [String] = ["autoplay"]

    /// #853: fields only a fresh load decides. Every rebuild keeps the session's decision (display rate
    /// for `inverseTelecine`, exact position for `resumeSnapBackSeconds`), so a correction is reported
    /// and stored for later loads without tearing down the session.
    static let loadDecidedFields: [String] = ["inverseTelecine", "resumeSnapBackSeconds"]

    /// Split what the correction changed into what the reload applies, what the session decides, and
    /// what only the next load decides.
    ///
    /// The transport is the session's own only where the rebuild has one to read. A resume after a
    /// background teardown (#357) has none, so there the mount flag still decides and the field is
    /// applied like any other, which is the same condition `reloadAtCurrentPosition` replays on.
    static func partitionChanges(
        _ changed: [String], sessionOwnsTransport: Bool
    ) -> (applied: [String], sessionOwned: [String], loadDecided: [String]) {
        let loadDecided = changed.filter { loadDecidedFields.contains($0) }
        let rest = changed.filter { !loadDecidedFields.contains($0) }
        guard sessionOwnsTransport else { return (rest, [], loadDecided) }
        return (rest.filter { !sessionOwnedFields.contains($0) },
                rest.filter { sessionOwnedFields.contains($0) },
                loadDecided)
    }

    /// Identity fields the proposal changed, in `loadIdentityFields` order. Empty means the
    /// correction is honourable. Typed comparison on purpose: this decides whether a session is
    /// torn down, so it does not ride on reflection.
    static func refusedFields(from current: LoadOptions, to proposed: LoadOptions) -> [String] {
        var refused: [String] = []
        // Internal reopens retain the load's request identity; a new identity needs a new load.
        if proposed.sourceDiagnosticsContext != current.sourceDiagnosticsContext {
            refused.append("sourceDiagnosticsContext")
        }
        if proposed.isLive != current.isLive { refused.append("isLive") }
        if proposed.audioOnly != current.audioOnly { refused.append("audioOnly") }
        if proposed.nativeRemoteHLS != current.nativeRemoteHLS { refused.append("nativeRemoteHLS") }
        if proposed.prefersHLSIngest != current.prefersHLSIngest { refused.append("prefersHLSIngest") }
        if proposed.hlsIngestTimestampOrigin != current.hlsIngestTimestampOrigin { refused.append("hlsIngestTimestampOrigin") }
        if proposed.sequentialOrigin != current.sequentialOrigin { refused.append("sequentialOrigin") }
        // #377: the transport is chosen when the source is opened, so a correction here would be
        // accepted and then not happen until something else reopened the source.
        if proposed.heldSourceConnection != current.heldSourceConnection {
            refused.append("heldSourceConnection")
        }
        // The byte store is created at load with its budget and kept for the session.
        if proposed.sharesSourceBytes != current.sharesSourceBytes { refused.append("sharesSourceBytes") }
        if proposed.sourceByteStoreMemoryBytes != current.sourceByteStoreMemoryBytes {
            refused.append("sourceByteStoreMemoryBytes")
        }
        // The role decides which process-wide outputs the session claimed at load (panel, Now
        // Playing); a rebuild cannot hand them over or give them back.
        if proposed.sharedOutputRole != current.sharedOutputRole {
            refused.append("sharedOutputRole")
        }
        // The gap prefix is written into the playlists the session was opened on.
        if proposed.effectiveTimelineOrigin != current.effectiveTimelineOrigin {
            refused.append("timelineOrigin")
        }
        // AE#1180: the keys belong to the source, and a session opened without them has already failed.
        if proposed.decryption != current.decryption { refused.append("decryption") }
        // HDR10+ -> Dolby Vision decides what the display was asked for at load (Dolby Vision instead of
        // HDR10), and an in-place rebuild runs no criteria handshake, so the next load takes the change.
        if proposed.convertsHDR10PlusToDolbyVision != current.convertsHDR10PlusToDolbyVision {
            refused.append("convertsHDR10PlusToDolbyVision")
        }
        return refused
    }

    /// AE#461: why a decode-path correction cannot be honoured for this session, or nil when it can.
    ///
    /// The escape moves a session onto `SoftwarePlaybackHost`, and two sources cannot be served
    /// there. `load` fails both of them, but it fails them AFTER the routing decision, which on a
    /// correction means after `stopInternal` has already taken the session down. #460's second rule
    /// is that a refusal costs nothing, so the same two facts are decided here, before any teardown,
    /// off state the session already carries (its codec and Dolby Vision configuration from the
    /// load-time probe, its live flag, its reader's companion audio reader).
    ///
    /// Only a FLIP is refusable. A session already on the software path is not moved by a software
    /// preference, so it is not asked to represent anything new, and an `.automatic` preference
    /// moves nothing at all: refusing on the source facts alone would start throwing on every
    /// ordinary audio-track switch of a Dolby Vision source.
    static func decodePathRefusal(
        routedSoftware: Bool,
        preferred: DecodePath,
        codecID: AVCodecID,
        dvProfile: Int?,
        dvBLCompatID: Int?,
        opensProfile5: Bool,
        presentsDolbyVisionBaseLayer: Bool = false,
        isLive: Bool,
        hasCompanionAudioReader: Bool
    ) -> SessionReloadRefusal? {
        let flipsToSoftware = !routedSoftware
            && VideoRoutingPolicy.usesSoftwarePath(routedSoftware: routedSoftware, preferred: preferred)
        guard flipsToSoftware else { return nil }

        if VideoRoutingPolicy.softwarePathCannotRepresent(
            codecID: codecID, dvProfile: dvProfile, dvBlCompatID: dvBLCompatID,
            presentsDolbyVisionBaseLayer: presentsDolbyVisionBaseLayer,
            opensProfile5: opensProfile5) {
            return .softwarePathCannotRepresentSource
        }
        // The companion reader exists only for a video-only live variant (the resolver spins one up
        // for exactly that shape), so this is the demuxed-audio population rather than a superset of
        // it. `load`'s own guard re-checks that the main container carries no audio; erring towards
        // the refusal here is the safe direction, because the session it leaves alone is playing.
        if isDemuxedAudioLive(isLive: isLive, hasCompanionAudioReader: hasCompanionAudioReader) {
            return .demuxedAudioLiveIsNativeOnly
        }
        return nil
    }

    /// A live source whose audio arrives through a companion reader, which only the native path merges.
    static func isDemuxedAudioLive(isLive: Bool, hasCompanionAudioReader: Bool) -> Bool {
        isLive && hasCompanionAudioReader
    }

    /// AE#1157: true when a correction changes nothing but `dolbyVisionHandling`, and both values resolve
    /// to the same handling for the profile the session routes as. The rebuild would land on the route
    /// the session already plays, so the correction is installed without one.
    /// A source whose stream carries no RPU plays its base layer under every handling (AE#1310), so
    /// no handling change moves its route.
    static func handlingChangeKeepsRoute(
        applied: [String], current: LoadOptions, proposed: LoadOptions, routedProfile: Int?,
        rpuMissing: Bool = false
    ) -> Bool {
        applied == ["dolbyVisionHandling"]
            && DolbyVisionRecordAudit.sessionHandling(
                option: current.dolbyVisionHandling, routedProfile: routedProfile, rpuMissing: rpuMissing)
                == DolbyVisionRecordAudit.sessionHandling(
                    option: proposed.dolbyVisionHandling, routedProfile: routedProfile, rpuMissing: rpuMissing)
    }

    /// Why a `preferDualLayerDolbyVision` or `dolbyVisionHandling` correction cannot be honoured, or nil
    /// when it can.
    ///
    /// A URL source re-runs `load()` on a correction, which re-probes and re-decides the route. A
    /// custom `IOReader` source rebuilds through `reloadWithAudioOverride`, which keeps the backend
    /// and the el_type the session was loaded with, so the change would be logged as applied and move
    /// nothing. The route needs the preference on and `dolbyVisionHandling` `.automatic`
    /// (`DualLayerRouteDecision`), so a change of the preference always refuses, and a change of the
    /// handling refuses when the preference is on, where it can turn the route on or off. With the
    /// preference off the handling cannot move the route. Only a Profile 7 source can route
    /// differently, so any other source is not refused: the change there moves nothing, which is also
    /// what the rebuild does. A build without the `DualLayerDolbyVision` trait has no such route, so
    /// nothing is refused there.
    static func dualLayerRouteRefusal(
        isCustomSource: Bool,
        current: LoadOptions,
        proposed: LoadOptions,
        dvProfile: Int?,
        rpuMissing: Bool = false
    ) -> SessionReloadRefusal? {
        guard DualLayerRouteDecision.isBuiltIn, isCustomSource, dvProfile == 7 else { return nil }
        let preferenceChanged = proposed.preferDualLayerDolbyVision != current.preferDualLayerDolbyVision
        // AE#1157: compared as this Profile 7 source resolves them, so `.baseLayerOnly` and
        // `.baseLayerOnlyForProfile7` are the same route here.
        // AE#1310: a stream without an RPU plays its base layer under every handling.
        let handlingMovesRoute = DolbyVisionRecordAudit.sessionHandling(
            option: proposed.dolbyVisionHandling, routedProfile: 7, rpuMissing: rpuMissing)
            != DolbyVisionRecordAudit.sessionHandling(
                option: current.dolbyVisionHandling, routedProfile: 7, rpuMissing: rpuMissing)
            && proposed.preferDualLayerDolbyVision
        let routeMoves = proposed.dualLayerRoute != current.dualLayerRoute && proposed.preferDualLayerDolbyVision
        guard preferenceChanged || handlingMovesRoute || routeMoves else { return nil }
        return .dualLayerRouteNeedsFreshLoad
    }

    /// Why a correction of `upscalesLowResolutionVideo`, `upscaleScaler`, `lineArt`, `upscalesFullHDVideo`,
    /// `ewaLanczos` or `upscaleYieldsToAtmos` cannot be honored, or nil when it can (#846, AE#1039, AE#1317). A custom source's rebuild
    /// keeps the session's route and plan, so turning either option ON, switching the scaler while the
    /// low-resolution one stays on, changing `lineArt` while line art runs, changing `ewaLanczos` while a
    /// Lanczos plan can run, or changing `upscaleYieldsToAtmos` while upscaling is on, is refused there;
    /// turning one off is honored, because the next host simply gets no plan.
    static func upscaleRouteRefusal(
        isCustomSource: Bool, current: LoadOptions, proposed: LoadOptions
    ) -> SessionReloadRefusal? {
        guard isCustomSource else { return nil }
        let turnsOn = (proposed.upscalesLowResolutionVideo && !current.upscalesLowResolutionVideo)
            || (proposed.upscalesFullHDVideo && !current.upscalesFullHDVideo)
        let switchesScaler = current.upscalesLowResolutionVideo && proposed.upscalesLowResolutionVideo
            && current.upscaleScaler != proposed.upscaleScaler
        // The plan carries the EWA settings, and the rebuild keeps the plan. `.automatic` runs Lanczos above SD.
        let runsLanczos = proposed.upscalesFullHDVideo
            || (proposed.upscalesLowResolutionVideo && proposed.upscaleScaler != .lineArt)
        let switchesEWA = runsLanczos && current.ewaLanczos != proposed.ewaLanczos
        // The plan carries the line-art rung too (AE#1317).
        let switchesLineArt = proposed.upscalesLowResolutionVideo && proposed.upscaleScaler == .lineArt
            && current.lineArt != proposed.lineArt
        let switchesAtmosRule = (proposed.upscalesLowResolutionVideo || proposed.upscalesFullHDVideo)
            && current.upscaleYieldsToAtmos != proposed.upscaleYieldsToAtmos
        guard turnsOn || switchesScaler || switchesEWA || switchesLineArt || switchesAtmosRule else { return nil }
        return .upscaleRouteNeedsFreshLoad
    }

    /// Whether a correction turns upscaling on: neither `upscalesLowResolutionVideo` nor
    /// `upscalesFullHDVideo` was on, and one of them is now (either one alone takes the stage).
    static func turnsUpscaleOn(current: LoadOptions, proposed: LoadOptions) -> Bool {
        (proposed.upscalesLowResolutionVideo || proposed.upscalesFullHDVideo)
            && !(current.upscalesLowResolutionVideo || current.upscalesFullHDVideo)
    }

    /// Why a correction of `videoProcessing` cannot be honoured, or nil when it can (#957). Same rule as
    /// `upscaleRouteRefusal`: on a custom source turning it on, or changing the target while it stays on,
    /// is refused; turning it off is honoured, because the next host simply gets no plan.
    static func videoProcessingRouteRefusal(
        isCustomSource: Bool, current: LoadOptions, proposed: LoadOptions
    ) -> SessionReloadRefusal? {
        guard isCustomSource, let next = proposed.videoProcessing, next != current.videoProcessing else { return nil }
        return .videoProcessingRouteNeedsFreshLoad
    }

    /// Why a correction of `untaggedVideoColor` cannot be honoured, or nil when it can (AE#1103). Any
    /// change on a custom source is refused, off included: the route and the display criteria the
    /// session keeps were chosen for the old description, in either direction.
    static func untaggedVideoColorRefusal(
        isCustomSource: Bool, current: LoadOptions, proposed: LoadOptions
    ) -> SessionReloadRefusal? {
        guard isCustomSource, proposed.untaggedVideoColor != current.untaggedVideoColor else { return nil }
        return .untaggedVideoColorNeedsFreshLoad
    }

    /// Every field the proposal changed, for the log line. Reflection is right here and wrong
    /// above: a diagnostic that names a new field the day it is added is worth more than one that
    /// cannot be wrong, and being wrong here costs a log line.
    static func changedFields(from current: LoadOptions, to proposed: LoadOptions) -> [String] {
        guard current != proposed else { return [] }
        var changed: [String] = []
        for (lhs, rhs) in zip(Mirror(reflecting: current).children,
                              Mirror(reflecting: proposed).children) {
            guard let label = lhs.label else { continue }
            if describe(lhs.value) != describe(rhs.value) { changed.append(label) }
        }
        return changed
    }

    /// `String(describing:)` on a Dictionary is order-unstable, so two equal `httpHeaders` can
    /// describe differently and report a change nobody made. Sort those; everything else in
    /// `LoadOptions` describes deterministically.
    private static func describe(_ value: Any) -> String {
        if let headers = value as? [String: String] {
            return headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{1}")
        }
        return String(describing: value)
    }

    /// Every field `LoadOptions` carries, pinned so that adding one is a decision rather than an
    /// omission. A new field is correctable by default (it falls through `refusedFields`), which is
    /// right for a tuning lever and wrong for an identity one, so the choice has to be made
    /// deliberately. Update this list and, if the field names the session, `loadIdentityFields`.
    static let knownFields: [String] = [
        "sourceDiagnosticsContext",
        "omitCriteriaColorExtensions", "suppressDisplayCriteria", "displayCriteriaOwner", "httpHeaders", "decryption", "nativeVideoFrameDiagnostics", "nativeVideoFrameRecovery", "hostRetriesExhaustedLiveReplay",
        "keepDvh1TagWithoutDV", "forceDolbyVisionOnNonDVDisplay", "preferHDR10PlusOverForcedDolbyVision", "dolbyVisionHandling", "hdr10PlusHandling", "untaggedVideoColor", "preferDualLayerDolbyVision", "dualLayerRoute", "foldsDolbyVisionFEL", "upscalesLowResolutionVideo", "upscaleScaler", "lineArt", "upscalesFullHDVideo", "ewaLanczos", "upscaleYieldsToAtmos", "videoProcessing", "convertsHDR10PlusToDolbyVision", "matchContentEnabled",
        "panelIsInHDRMode", "attemptsHDRMasterOnUnprovenPanel", "panelPresentsDolbyVision",
        "audioBridgeMode", "objectAudioRendering", "rendersDTSXObjectAudio", "audioBitstreamPassthroughCodecs", "audioBitstreamDTSHDHighBitRate", "audioBitstreamDecodesDTSX", "audioBitstreamIgnoresDialnorm", "audioBitstreamMediaClock", "legacyBitstreamLossless",
        "stereoPresentation", "declaredPictureArea", "declaresDetectedPictureArea",
        "pictureAreaDetectionBudgetSeconds", "isLive", "audioOnly",
        "dvrWindowSeconds",
        "softwareDVRRetention", "liveDVRByteBudget",
        "liveBlockingReload", "liveJoinProfile", "sourceOpenPolicy", "detourBlockBudgetSeconds", "sourceTailPrefetchBytes", "boundsResumedHeadFetch", "liveStartupGraceSeconds", "liveStartupSingleSegmentMinimumSeconds", "liveEdgeCushionSeconds", "recordingLookbackSeconds", "liveJoinStartsImmediately", "liveRebufferResumeSeconds", "rejoinsLiveEdgeAfterStall", "liveJoinsAtPlaylistStart", "liveStartAudioLeadSeconds",
        "clampsLiveResumeToWindow", "nativeRemoteHLS", "nativeRemoteHLSIngestFallback", "prefersHLSIngest", "hlsIngestTimestampOrigin", "nativeRemoteHLSReadinessBudgetSeconds", "timelineOrigin",
        "preserveASSMarkup", "prepareNativeSubtitles", "recognizesBitmapSubtitleText", "eagerNativeSubtitleReaders", "nativeAudioTrackMenu", "serveIFramePlaylist", "generatesBackgroundScrubPreviews", "confirmAtmos",
        "nativeSubtitlePreferredLanguages", "sequentialOrigin", "maxConcurrentSourceRequests", "heldSourceConnection",
        "sharesSourceBytes", "sourceByteStoreMemoryBytes",
        "declaredDurationSeconds", "probesize", "maxAnalyzeDuration", "skipsContainerAttachments", "readsContainerAttachmentsAtOpen", "readsContainerAttachmentsAtFirstFrame", "preferredAudioLanguages",
        "preferredSubtitleLanguages", "externalSubtitles", "initialSubtitleTrackID", "forwardBufferSegments", "vodSegmentDuration", "vodStartsPromptly", "resumeSnapBackSeconds", "sessionCacheByteBudget", "sessionCacheHardLimitBytes", "sessionCacheFreeReserveBytes", "softwarePacketCacheStorage", "retainsSessionCacheAfterStop", "progressiveSegmentDelivery", "autoplay",
        "audioDelaySeconds", "audioShaping", "normalizationGainDB", "teletextPage", "embeddedClosedCaptionPreference", "deinterlaceMode", "deinterlaceFieldRate", "deinterlaceDecomb", "inverseTelecine", "softwarePathHardwareDecode", "preferredDecodePath", "transcodesVideoForAirPlayReceiver",
        "escalatesToSoftwarePath", "sharedOutputRole", "isLiveRejoin", "subtitleSessionCarryover", "hlsPlaylistProvenByBody",
        "inverseTelecineCarryover",
    ]
}
