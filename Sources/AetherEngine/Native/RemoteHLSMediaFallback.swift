import Foundation

/// The media playlist behind a remote master the display refused (#98 on the `nativeRemoteHLS` bypass).
/// AVPlayer tone maps a bare media playlist for a display it refuses the HDR master on.
enum RemoteHLSMediaFallback {

    static let budgetSeconds: TimeInterval = 5
    static let maximumPlaylistBytes = 2 * 1024 * 1024

    /// `standIn` is what the stand-in in front of the origin serves, nil without one. One that is there for a
    /// resume alone (AE#1122) serves the very variant its master names, so that still works without the master.
    /// Sidecars live in the master, and a relay's address for the variant is not read here.
    static func applies(code: Int, alreadyFellBack: Bool, standIn: RemoteHLSStandIn.Purpose?) -> Bool {
        MasterFallbackDecision.isDisplayRejectionCode(code) && !alreadyFellBack
            && (standIn == nil || standIn == .resume)
    }

    /// The highest-bandwidth variant that carries its own sound, resolved against `base`. A variant whose
    /// audio is a rendition of its own would play silent once the master is gone, so it is no answer.
    static func mediaPlaylistURL(inMaster body: String, at base: URL) -> URL? {
        guard case .master(let master)? = try? HLSPlaylistParser.parse(body) else { return nil }
        return master.variants
            .filter { variant in
                variant.audioGroupID.map { !master.demuxedAudioGroupIDs.contains($0) } ?? true
            }
            .max { $0.bandwidth < $1.bandwidth }
            .flatMap { HLSPlaylistParser.resolve(uri: $0.uri, against: base) }
    }

    static func mediaPlaylistURL(behind masterURL: URL, httpHeaders: [String: String]) async -> URL? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = budgetSeconds
        config.timeoutIntervalForResource = budgetSeconds
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(
            configuration: EngineNetwork.configure(config), delegate: EngineTLS.sessionDelegate,
            delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(engineURL: masterURL)
        for (field, value) in httpHeaders { request.setValue(value, forHTTPHeaderField: field) }
        guard let (data, response) = try? await BoundedPlaylistFetch.data(
            for: request, session: session, limit: maximumPlaylistBytes) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        guard let body = String(data: data, encoding: .utf8) else { return nil }
        return mediaPlaylistURL(inMaster: body, at: response.url ?? masterURL)
    }
}
