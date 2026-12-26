import Foundation

/// Stands a loopback origin in front of a remote HLS master, for these reasons (`Purpose`):
///
/// - #316: declare host sidecars as legible renditions, which only a playlist can do.
/// - AE#495 / AE#1196: relay the media through a session the engine owns (`HLSOriginRelay`).
/// - AE#1122: on a resume, serve AVPlayer the variant already fetched, and hold it until the origin
///   was asked for the resume segment where that helps (`RemoteHLSResumeWarm`).
///
/// Sidecars and the relay compose. The served variant and the warm also run under sidecars; a resume
/// mounts a stand-in of its own only when neither applies. The fetches are two playlist GETs, and
/// with sidecars the head of one segment beside the load (`RemoteHLSTimestampAnchor`); anything
/// that does not line up leaves AVPlayer on the origin (or on the relay alone, when one is needed).
/// A load is never failed over a subtitle feature.
enum RemoteHLSStandIn {

    /// Why a stand-in mounts. Empty means AVPlayer opens the origin.
    struct Purpose: OptionSet, Sendable {
        let rawValue: Int
        init(rawValue: Int) { self.rawValue = rawValue }

        static let sidecars = Purpose(rawValue: 1 << 0)
        static let relay = Purpose(rawValue: 1 << 1)
        /// Serve the fetched variant for a resume, with the warm where it finds a segment. Only ever
        /// alone: sidecars serve the variant anyway, and a relay serves none.
        static let resume = Purpose(rawValue: 1 << 2)

        /// `resumeAt` is nil for a live load.
        init(hasSidecars: Bool, needsRelay: Bool, resumeAt: Double?) {
            var purpose: Purpose = []
            if hasSidecars { purpose.insert(.sidecars) }
            if needsRelay { purpose.insert(.relay) }
            if purpose.isEmpty, RemoteHLSResumeWarm.mayApply(startPosition: resumeAt, variantCount: nil) {
                purpose = .resume
            }
            self = purpose
        }

        /// A master of the stand-in's own, rather than the relay's address for the origin.
        var writesMaster: Bool { !isDisjoint(with: [.sidecars, .resume]) }
    }

    /// Whether a load could need a stand-in, asked before the relay handshake decides `needsRelay`,
    /// so a load with nothing to stand in for never asks the origin anything.
    static func mayMount(hasSidecars: Bool, mayNeedRelay: Bool, resumeAt: Double?) -> Bool {
        !Purpose(hasSidecars: hasSidecars, needsRelay: mayNeedRelay, resumeAt: resumeAt).isEmpty
    }

    /// A standing stand-in: the caller plays `masterURL` and owns the teardown.
    struct Prepared {
        let server: HLSLocalServer
        let provider: RemoteHLSSubtitleProvider?
        let masterURL: URL
        /// What this stand-in actually serves, which is `.relay` alone when the rewrite was refused.
        let purpose: Purpose
        /// The NAME the served master declares for each injected track, in track order (audit NAT-2).
        var renditionNames: [String] = []

        var servesSubtitleRenditions: Bool { purpose.contains(.sidecars) }

        /// The provider of the injected renditions, nil when nothing was injected.
        var renditionProvider: RemoteHLSSubtitleProvider? { servesSubtitleRenditions ? provider : nil }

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
        /// AE#1122: a stand-in for a resume alone, and the variant cannot be served from it.
        case variantNotServed(String)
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
        let purpose = Purpose(hasSidecars: !tracks.isEmpty, needsRelay: needsRelay, resumeAt: startPosition)
        guard !purpose.isEmpty else { return nil }
        if purpose.writesMaster {
            do {
                let prepared = try await build(
                    originURL: originURL, tracks: tracks, httpHeaders: httpHeaders,
                    purpose: purpose, timelineOrigin: timelineOrigin,
                    startPosition: startPosition, budgetSeconds: budgetSeconds,
                    resumeWarmWaitSeconds: resumeWarmWaitSeconds)
                EngineLog.emit(mountedLine(purpose, sidecars: tracks.count, at: prepared.masterURL),
                               category: .engine)
                return prepared
            } catch {
                EngineLog.emit(refusedLine(purpose, reason: reason(error)), category: .engine)
            }
        }
        guard purpose.contains(.relay) else { return nil }
        return relayOnly(originURL: originURL, httpHeaders: httpHeaders, timelineOrigin: timelineOrigin,
                         proxied: proxied)
    }

    private static func mountedLine(_ purpose: Purpose, sidecars: Int, at masterURL: URL) -> String {
        if purpose == .resume {
            return "[AetherEngine] AE#1122: no sidecars, serving the variant for this resume over a "
                + "rewritten master at \(masterURL.absoluteString), media stays at the origin"
        }
        return "[AetherEngine] #316: serving \(sidecars) external subtitle rendition(s) over a rewritten "
            + "master at \(masterURL.absoluteString), media "
            + (purpose.contains(.relay) ? "comes back through the AE#495 relay" : "stays at the origin")
    }

    private static func refusedLine(_ purpose: Purpose, reason: String) -> String {
        purpose == .resume
            ? "[AetherEngine] AE#1122: no stand-in for this resume (\(reason)), AVPlayer opens the origin"
            : "[AetherEngine] #316: no subtitle renditions on this remote-HLS source (\(reason)), "
                + "the declared sidecars stay host-overlay only"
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
        return Prepared(server: server, provider: nil, masterURL: entry, purpose: .relay)
    }

    private static func reason(_ error: Error) -> String {
        switch error {
        case Refusal.fetchFailed(let detail): return "playlist fetch failed: \(detail)"
        case Refusal.notVOD: return "no EXT-X-ENDLIST, so not a finished program"
        case Refusal.unusablePlaylist(let detail): return "unusable playlist: \(detail)"
        case Refusal.serverUnavailable(let detail): return "loopback origin unavailable: \(detail)"
        case Refusal.variantNotServed(let detail): return "the variant cannot be served from here: \(detail)"
        case RemoteHLSMasterRewrite.Refusal.notAPlaylist: return "origin did not answer with a playlist"
        case RemoteHLSMasterRewrite.Refusal.masterWithoutVariants: return "master declares no variant URI"
        case RemoteHLSMasterRewrite.Refusal.nothingToServe:
            return "nothing to serve: no sidecar to inject, and the variant stays at the origin"
        default: return "\(error)"
        }
    }

    private static func build(originURL: URL,
                              tracks: [RemoteHLSSubtitleProvider.Track],
                              httpHeaders: [String: String],
                              purpose: Purpose,
                              timelineOrigin: Double?,
                              startPosition: Double?,
                              budgetSeconds: TimeInterval,
                              resumeWarmWaitSeconds: TimeInterval) async throws -> Prepared {
        let needsRelay = purpose.contains(.relay)
        let session = makeSession(budgetSeconds: budgetSeconds)
        defer { session.finishTasksAndInvalidate() }
        // Audit NAT-105: the variant is whatever the master names, on any host or scheme, so the
        // host's credentials go only where the host sent them.
        let credentials = CredentialScope(headers: httpHeaders, anchor: originURL)

        let fetched = try await fetchPlaylist(originURL, session: session, headers: httpHeaders)
        let (body, finalURL) = (fetched.body, fetched.url)
        let parsed = try parse(body, at: finalURL)
        // A stand-in for a resume alone is not worth a variant fetch where AVPlayer picks the variant.
        if purpose == .resume, case .master(let master) = parsed,
           !RemoteHLSResumeWarm.mayApply(startPosition: startPosition, variantCount: master.variants.count) {
            throw Refusal.variantNotServed("the master declares \(master.variants.count) variants")
        }
        let program = try await resolveProgram(of: parsed, fetched: fetched,
                                               session: session, credentials: credentials)
        let duration = try sumSegmentDurations(program.playlist.segments)

        // AE#1122: AVPlayer gets the variant this build already holds instead of fetching it again.
        // Not behind a relay: the relay writes its playlists per request, for the address the player
        // asked from, and a body frozen here would carry one address for every player. Not when the
        // master or variant answer set a cookie either: this session is ephemeral and keeps it, so
        // AVPlayer would ask for the segments without what the origin wanted it to hold.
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
        guard purpose != .resume || rewritten.servesVariant else {
            throw Refusal.variantNotServed("no variant line in the master matched the fetched variant")
        }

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
            if let target = RemoteHLSResumeWarm.target(
                startPosition: startPosition, playlist: program.playlist, playlistURL: program.url,
                variantCount: program.variantCount) {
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
        // AE#1463: runs beside the load, from the player's first request on. Behind the relay the origin
        // never sees the player's agent, only that of the relay's session, which the probe's shares. An
        // origin that set a cookie expects it back, and the probe's session does not have it.
        if purpose.contains(.sidecars), !program.setsCookie, let target = RemoteHLSTimestampAnchor.target(
            mediaPlaylistBody: program.body, media: program.playlist, at: program.url,
            startPosition: startPosition, timelineOrigin: timelineOrigin ?? 0,
            variantCount: program.variantCount) {
            provider.setTimestampProbe {
                await RemoteHLSTimestampAnchor.probe(target, credentials: credentials,
                                                     userAgent: needsRelay ? nil : $0)
            }
        }
        return Prepared(server: server, provider: provider, masterURL: masterURL, purpose: purpose,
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
        /// The response that carried `body` set a cookie, or the master's did. This session is
        /// ephemeral, so a cookie from the master reaches the variant GET here but never AVPlayer.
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
                           variantCount: master.variants.count,
                           setsCookie: fetched.setsCookie || fetchedVariant.setsCookie)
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
