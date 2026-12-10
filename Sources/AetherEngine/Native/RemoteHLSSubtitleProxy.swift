import Foundation

/// Stands a loopback origin in front of a remote HLS master, for one of three reasons.
///
/// #316: host-declared sidecars can only be declared as legible renditions through a playlist, so the
/// engine writes a master of its own, without moving a single media byte off the origin.
///
/// AE#495: a host has answered `EngineTLS.serverTrustEvaluator`, and AVPlayer asks no delegate about a
/// certificate inside its own networking, so the media has to move onto a session the engine owns. An
/// `HLSOriginRelay` mounted on the same server does that.
///
/// They compose. With both, the master carries the injected renditions AND its variants come back
/// through the relay, so a self-signed origin with sidecars gets both rather than choosing. With only
/// the relay there are no tracks and no provider, and the player is pointed straight at the relay.
///
/// The #316 sequence is deliberately cheap and entirely optional. Two playlist GETs (the master, then
/// one variant for the program duration and the VOD verdict), a rewrite, a socket. Anything that does
/// not line up, and the sidecars stay overlay-only exactly as before. A load is never failed over a
/// subtitle feature. A refusal with a relay wanted still stands the relay up on its own, because the
/// media has nowhere else to go.
///
/// AE#1122: the variant it fetched is served to AVPlayer from here too, so AVPlayer does not fetch it a
/// second time (0.8 to 1.8 s per fetch on a Jellyfin transcode). And on a resume, the first answer for
/// that variant waits until the origin has been asked for the resume segment (`RemoteHLSResumeWarm`).
/// That warm is the third reason: a resume with no sidecars and no relay mounts the stand-in for it
/// alone. The master then injects nothing, and the stand-in is only kept when the fetched variant
/// shows the warm applies. Otherwise AVPlayer opens the origin, as it would without the stand-in.
enum RemoteHLSSubtitleProxy {

    /// A standing stand-in: the caller plays `masterURL` and owns the teardown.
    struct Prepared {
        let server: HLSLocalServer
        let provider: RemoteHLSSubtitleProvider?
        let masterURL: URL
        /// The NAME the served master declares for each injected track, in track order (audit NAT-2).
        var renditionNames: [String] = []

        /// False when nothing was injected: the relay stands alone, or the stand-in is up only for the
        /// AE#1122 resume warm.
        var servesSubtitleRenditions: Bool { !(provider?.tracks.isEmpty ?? true) }

        func tearDown() {
            provider?.cancelFill()
            server.stop()
            server.relay?.stop()
        }
    }

    enum Refusal: Error, Equatable {
        case fetchFailed(String)
        /// No EXT-X-ENDLIST: a live or still-growing playlist. The whole-program WebVTT shape the
        /// renditions use describes a finished program, so live keeps the overlay.
        case notVOD
        case unusablePlaylist(String)
        case serverUnavailable(String)
        /// AE#1122: no sidecars, and the resume warm, the only other reason to stand in without a
        /// relay, does not apply to this playlist.
        case noResumeWarm
    }

    /// Whole-operation budget. A slow origin must not add itself to time-to-first-frame; the fetches
    /// here are playlist-sized and run against the same origin AVPlayer is about to open anyway.
    static let budgetSeconds: TimeInterval = 5

    static func prepare(originURL: URL,
                        tracks: [RemoteHLSSubtitleProvider.Track],
                        httpHeaders: [String: String],
                        needsRelay: Bool,
                        timelineOrigin: Double? = nil,
                        resumeAt startPosition: Double? = nil,
                        budgetSeconds: TimeInterval = budgetSeconds,
                        resumeWarmWaitSeconds: TimeInterval = RemoteHLSResumeWarm.waitSeconds,
                        proxied: Bool = false) async -> Prepared? {
        // AE#1122: the warm needs the served variant, which a relay never has.
        let warmsAlone = tracks.isEmpty && !needsRelay
            && RemoteHLSResumeWarm.mayApply(startPosition: startPosition)
        guard !tracks.isEmpty || needsRelay || warmsAlone else { return nil }
        if !tracks.isEmpty || warmsAlone {
            do {
                let prepared = try await build(
                    originURL: originURL, tracks: tracks, httpHeaders: httpHeaders,
                    needsRelay: needsRelay, timelineOrigin: timelineOrigin,
                    startPosition: startPosition, budgetSeconds: budgetSeconds,
                    resumeWarmWaitSeconds: resumeWarmWaitSeconds)
                EngineLog.emit(
                    warmsAlone
                        ? "[AetherEngine] AE#1122: no sidecars, serving the variant over a rewritten master at "
                            + "\(prepared.masterURL.absoluteString) for the resume warm, media stays at the origin"
                        : "[AetherEngine] #316: serving \(tracks.count) external subtitle rendition(s) over a "
                            + "rewritten master at \(prepared.masterURL.absoluteString), media "
                            + (needsRelay ? "comes back through the AE#495 relay" : "stays at the origin"),
                    category: .engine)
                return prepared
            } catch {
                EngineLog.emit(
                    warmsAlone
                        ? "[AetherEngine] AE#1122: no stand-in for this resume (\(reason(error))), AVPlayer "
                            + "opens the origin"
                        : "[AetherEngine] #316: no subtitle renditions on this remote-HLS source "
                            + "(\(reason(error))), the declared sidecars stay host-overlay only",
                    category: .engine)
            }
        }
        guard needsRelay else { return nil }
        return relayOnly(originURL: originURL, httpHeaders: httpHeaders, timelineOrigin: timelineOrigin,
                         proxied: proxied)
    }

    /// The AE#495 half with nothing to inject: no provider, no playlist reads, and the player is
    /// pointed at the relay's own address for the origin.
    /// `proxied` is the caller's one read of the list, so the log says what the load does.
    private static func relayOnly(originURL: URL, httpHeaders: [String: String],
                                  timelineOrigin: Double?, proxied: Bool) -> Prepared? {
        let relay = HLSOriginRelay(timelineOrigin: timelineOrigin)
        relay.grantCredentials(to: originURL, httpHeaders: httpHeaders)
        let server = HLSLocalServer(relay: relay)
        do {
            try server.start()
        } catch {
            EngineLog.emit(
                proxied
                    ? "[AetherEngine] AE#1196: relay did not start (\(error)). The load fails rather "
                        + "than hand AVPlayer an origin the host wants behind its proxy"
                    : "[AetherEngine] AE#495: relay did not start (\(error)). AVPlayer goes to the origin, "
                        + "which needs a certificate the system trusts", category: .engine)
            relay.stop()
            return nil
        }
        guard let entry = server.relayURL(for: originURL) else {
            server.stop()
            relay.stop()
            return nil
        }
        EngineLog.emit(
            proxied
                ? "[AetherEngine] AE#1196: routing \(originURL.host ?? "the origin") through the relay so "
                    + "the requests carry the host's proxy configurations"
                : "[AetherEngine] AE#495: routing \(originURL.host ?? "the origin") through the relay so the "
                    + "handshake runs where the evaluator is asked", category: .engine)
        return Prepared(server: server, provider: nil, masterURL: entry)
    }

    private static func reason(_ error: Error) -> String {
        switch error {
        case Refusal.fetchFailed(let detail): return "playlist fetch failed: \(detail)"
        case Refusal.notVOD: return "no EXT-X-ENDLIST, so not a finished program"
        case Refusal.unusablePlaylist(let detail): return "unusable playlist: \(detail)"
        case Refusal.serverUnavailable(let detail): return "loopback origin unavailable: \(detail)"
        case Refusal.noResumeWarm:
            return "the resume warm does not apply (it needs one variant with EXT-X-MAP served from here, "
                + "a start past the first segment and no byte ranges)"
        case RemoteHLSMasterRewrite.Refusal.notAPlaylist: return "origin did not answer with a playlist"
        case RemoteHLSMasterRewrite.Refusal.masterWithoutVariants: return "master declares no variant URI"
        case RemoteHLSMasterRewrite.Refusal.noRenditions: return "nothing declared to inject"
        default: return "\(error)"
        }
    }

    private static func build(originURL: URL,
                              tracks: [RemoteHLSSubtitleProvider.Track],
                              httpHeaders: [String: String],
                              needsRelay: Bool,
                              timelineOrigin: Double?,
                              startPosition: Double?,
                              budgetSeconds: TimeInterval,
                              resumeWarmWaitSeconds: TimeInterval) async throws -> Prepared {
        let session = makeSession(budgetSeconds: budgetSeconds)
        defer { session.finishTasksAndInvalidate() }
        // Audit NAT-105: the variant is whatever the master names, on any host or scheme, so the
        // host's credentials go only where the host sent them.
        let credentials = CredentialScope(headers: httpHeaders, anchor: originURL)

        let fetched = try await fetchPlaylist(originURL, session: session, headers: httpHeaders)
        let (body, finalURL) = (fetched.body, fetched.url)
        let parsed = try parse(body, at: finalURL)
        // AE#1122: with no sidecars only the warm could keep this stand-in, and it never runs where
        // AVPlayer picks among variants, so that master is not worth a variant fetch.
        if tracks.isEmpty, case .master(let master) = parsed, master.variants.count > 1 {
            throw Refusal.noResumeWarm
        }
        let program = try await resolveProgram(of: parsed, fetched: fetched,
                                               session: session, credentials: credentials)
        let duration = try sumSegmentDurations(program.playlist.segments)

        // AE#1122: AVPlayer gets the variant this build already holds instead of fetching it again.
        // Not behind a relay: the relay writes its playlists per request, for the address the player
        // asked from, and a body frozen here would carry one address for every player. Not when the
        // variant answer set a cookie either: this session is ephemeral and keeps it, so AVPlayer
        // would ask for the segments without what the origin wanted it to hold.
        let servedVariant = needsRelay || program.setsCookie
            ? nil
            : RemoteHLSMasterRewrite.ServedVariant(
                originURL: program.namedURL, localURI: RemoteHLSMasterRewrite.servedVariantURI)
        let rewritten = try RemoteHLSMasterRewrite.rewriteDeclaringNames(
            originPlaylist: body,
            originURL: finalURL,
            renditions: RemoteHLSSubtitleProvider.renditions(for: tracks),
            servedVariant: servedVariant)
        let master = rewritten.master
        let warmTarget = rewritten.servesVariant
            ? RemoteHLSResumeWarm.target(
                startPosition: startPosition, playlist: program.playlist, playlistURL: program.url,
                variantCount: program.variantCount)
            : nil
        // AE#1122: with no sidecars the warm is the only reason to stand in. Where it does not apply,
        // nothing is mounted and AVPlayer opens the origin, as it did before.
        guard !tracks.isEmpty || warmTarget != nil else { throw Refusal.noResumeWarm }

        // The whole-program rendition is one entry with item-time cues; under a timeline origin the
        // video playlist starts at item zero, so the rendition spans the origin too.
        let provider = RemoteHLSSubtitleProvider(tracks: tracks, masterBody: master,
                                                 programDuration: duration + (timelineOrigin ?? 0),
                                                 defaultHeaders: httpHeaders, mediaURL: originURL)
        if servedVariant != nil, !rewritten.servesVariant {
            EngineLog.emit(
                "[AetherEngine] AE#1122: no variant line in the master matched the fetched variant, so "
                + "AVPlayer fetches it from the origin and there is no resume warm", category: .engine)
        }
        if rewritten.servesVariant {
            provider.setVariantPlaylistBody(
                RemoteHLSMasterRewrite.absolutizedMediaPlaylist(program.body, against: program.url))
            if let target = warmTarget {
                provider.setResumeWarm(RemoteHLSResumeWarm.Gate(
                    target: target, headers: credentials.headers(for: target.url),
                    startPosition: startPosition ?? 0, waitSeconds: resumeWarmWaitSeconds))
            }
        }
        let relay: HLSOriginRelay? = needsRelay ? HLSOriginRelay(timelineOrigin: timelineOrigin) : nil
        // Audit NET-109: the grant belongs to the URL the host handed over. A redirect target is
        // only allowed, or a cross-host redirect would move the token to the edge and leave the
        // host's own origin without it.
        relay?.grantCredentials(to: originURL, httpHeaders: httpHeaders)
        relay?.allow(finalURL)
        let server = HLSLocalServer(provider: provider, relay: relay)
        do {
            try server.start()
        } catch {
            relay?.stop()
            throw Refusal.serverUnavailable("\(error)")
        }
        guard let masterURL = server.playlistURL else {
            server.stop()
            relay?.stop()
            throw Refusal.serverUnavailable("no playlist URL after start")
        }
        // The variants in that master are the origin's, and with a relay mounted they have to come
        // back through it. Only now, because the address they point at is this server's own and does
        // not exist until it is listening. The injected renditions are relative and stay untouched.
        if let relay {
            provider.setMasterPlaylistBody(
                relay.rewritePlaylist(
                    master, relativeTo: finalURL, port: server.port, token: server.pathToken,
                    absoluteOnly: true))
        }
        // A whole-program .vtt is fetched once and never again, so it is decoded before AVPlayer sees it.
        // AE#984 R2: only the rendition the host picks fills right away; the rest wait until the item is
        // ready, because each one is an extraction the server runs next to the transcode's start.
        provider.startFill(holdingUnpicked: true)
        return Prepared(server: server, provider: provider, masterURL: masterURL,
                        renditionNames: rewritten.renditionNames)
    }

    // MARK: - Playlist reads

    private static func makeSession(budgetSeconds: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = budgetSeconds / 2
        config.timeoutIntervalForResource = budgetSeconds
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(
            configuration: EngineNetwork.configure(config), delegate: EngineTLS.sessionDelegate,
            delegateQueue: nil)
    }

    /// Matches the sibling HLS fetchers (`HLSCarriageProbe`, `HLSVODIngestReader`). This proxy fetches
    /// an origin master and one variant before AVPlayer ever opens the source, so an origin that
    /// answers with a fast, unbounded stream under the m3u8 URL could otherwise buffer until jetsam
    /// (audit NAT-5).
    private static let maximumPlaylistBytes = 2 * 1024 * 1024

    struct FetchedPlaylist {
        let body: String
        /// Where the body finally came from. Every relative URI in the playlist resolves against it,
        /// so a redirecting origin (Plex's transcode handoff) still rewrites correctly.
        let url: URL
        /// The final response carried `Set-Cookie`.
        let setsCookie: Bool
    }

    private static func fetchPlaylist(_ url: URL,
                                      session: URLSession,
                                      headers: [String: String]) async throws -> FetchedPlaylist {
        var request = URLRequest(engineURL: url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await BoundedPlaylistFetch.data(
                for: request, session: session, limit: maximumPlaylistBytes)
        } catch {
            throw Refusal.fetchFailed("\(error)")
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Refusal.fetchFailed("HTTP \(http.statusCode)")
        }
        guard let body = String(data: data, encoding: .utf8) else {
            throw Refusal.fetchFailed("body is not UTF-8")
        }
        let setsCookie = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Set-Cookie") != nil
        return FetchedPlaylist(body: body, url: response.url ?? url, setsCookie: setsCookie)
    }

    private static func parse(_ body: String, at url: URL) throws -> HLSPlaylist {
        do {
            return try HLSPlaylistParser.parse(body)
        } catch {
            throw Refusal.unusablePlaylist("\(error)")
        }
    }

    /// The media playlist that carries the program, as it was fetched.
    struct Program {
        let playlist: HLSMediaPlaylist
        let body: String
        /// Where the body finally came from; its relative URIs resolve against this.
        let url: URL
        /// The variant URL as the master names it, resolved but before any redirect. The origin URL
        /// itself when the origin is a media playlist.
        let namedURL: URL
        /// Variants the master declares; 1 for a media playlist.
        let variantCount: Int
        /// The response that carried `body` set a cookie.
        let setsCookie: Bool
    }

    /// A master is resolved through its first variant: the durations are identical across variants,
    /// and one small GET buys the length, the VOD verdict and the segment list.
    private static func resolveProgram(of playlist: HLSPlaylist,
                                       fetched: FetchedPlaylist,
                                       session: URLSession,
                                       credentials: CredentialScope) async throws -> Program {
        let url = fetched.url
        switch playlist {
        case .media(let media):
            guard media.hasEndList else { throw Refusal.notVOD }
            return Program(playlist: media, body: fetched.body, url: url, namedURL: url, variantCount: 1,
                           setsCookie: fetched.setsCookie)
        case .master(let master):
            guard let variant = master.variants.first,
                  let variantURL = HLSPlaylistParser.resolve(uri: variant.uri, against: url) else {
                throw Refusal.unusablePlaylist("master declares no resolvable variant")
            }
            let fetchedVariant = try await fetchPlaylist(
                variantURL, session: session, headers: credentials.headers(for: variantURL))
            let (variantBody, finalURL) = (fetchedVariant.body, fetchedVariant.url)
            guard case .media(let media) = try parse(variantBody, at: finalURL) else {
                throw Refusal.unusablePlaylist("variant is not a media playlist")
            }
            guard media.hasEndList else { throw Refusal.notVOD }
            return Program(playlist: media, body: variantBody, url: finalURL, namedURL: variantURL,
                           variantCount: master.variants.count, setsCookie: fetchedVariant.setsCookie)
        }
    }

    /// Longest program this proxy will serve as a whole-program WebVTT rendition.
    static let maxProgramDurationSeconds: Double = MediaDurationCeiling.seconds

    /// A hostile or malformed EXTINF (`inf`, negative, or a huge total) reaches `Int(Double)` in
    /// `wholeSecondsCovering` downstream and traps (audit NAT-1); refuse it here instead. Internal
    /// rather than private so the parsing rule is testable without a network fixture.
    static func sumSegmentDurations(_ segments: [HLSMediaSegment]) throws -> Double {
        var total = 0.0
        for segment in segments {
            guard segment.duration.isFinite, segment.duration >= 0 else {
                throw Refusal.unusablePlaylist("EXTINF is not a finite, non-negative duration")
            }
            total += segment.duration
        }
        guard total.isFinite, total <= maxProgramDurationSeconds else {
            throw Refusal.unusablePlaylist("program duration exceeds \(maxProgramDurationSeconds)s")
        }
        return total
    }
}
