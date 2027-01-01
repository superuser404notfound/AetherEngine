import Foundation
import Network

/// Host-app network routing for the engine's outbound HTTP connections.
///
/// A host that sends one source through a SOCKS5 or HTTP CONNECT endpoint (a media server at home
/// reached through a tunnel inside the app's own process, say) sets that on its own sessions with
/// `URLSessionConfiguration.proxyConfigurations`. The engine builds its sessions itself, so the
/// same list is handed over here and every session the engine builds carries it (AE#1196). The
/// network service type is handed over the same way (AE#1352).
public enum EngineNetwork {

    /// The proxy configurations every network session of the engine is built with.
    ///
    /// Empty, the default, is exactly the behaviour without this setting: no session is touched and
    /// the system's own proxy settings apply as they always did.
    ///
    /// **Engine-wide, scoped by the configurations themselves.** Several of the engine's sessions are
    /// process-wide, and some fetches run before a load exists (a prewarm, a sidecar), so the list
    /// is not a `LoadOptions` field. A host that wants one source proxied and the rest direct says
    /// so with `ProxyConfiguration.matchDomains` and `excludedDomains`: a host name outside
    /// `matchDomains` is fetched directly, and that includes one a redirect or a playlist names.
    ///
    /// **Read when a session is built.** A change applies from the next `load`: a reader that is
    /// already open keeps the process-wide sessions it was opened with, and tasks in flight finish
    /// where they started. Fetches that take a session per call (live subtitle renditions, sidecars,
    /// a carriage probe, a reconnect of the forward-only download or the held connection) read the
    /// list as it stands then. Every set rebuilds the process-wide sessions, so set it on a change,
    /// not before every load. Whatever opens the source again (a reload at the
    /// current position, a live reopen) reads the list again, so set it before the load it is
    /// meant for and leave it alone while that item plays.
    ///
    /// **Set a new list for a change.** A `ProxyConfiguration` is a struct whose copies share
    /// their state (docs/measurements.md), so editing one that was handed over reaches into the
    /// sessions already built with it, and no session is rebuilt because the list was not set.
    ///
    /// **The engine does not touch the configurations.** `allowFailover` stays whatever the host
    /// set (false, the system's default, fails a request whose proxy is unreachable instead of
    /// sending it directly), and credentials are the host's `applyCredential`.
    ///
    /// **AVPlayer takes no proxy configuration.** While the list holds anything, the native remote
    /// HLS route fetches a remote source through the engine's local relay instead of handing
    /// AVPlayer the remote URL (a playlist or redirect can lead to a covered host), and a load whose
    /// relay cannot start throws `AetherEngineError.proxiedOriginRelayUnavailable` rather than reach
    /// the origin past the proxy. A remote audio-only source is decoded by libavcodec, whose bytes
    /// come through the engine's own sessions.
    ///
    /// Lock-guarded like `EngineTLS.serverTrustEvaluator`, so it can be set from any thread.
    public static var proxyConfigurations: [ProxyConfiguration] {
        get { lock.lock(); defer { lock.unlock() }; return _configurations }
        set {
            lock.lock()
            // An empty list replacing an empty list changes nothing, and counting it would make a
            // host that clears the list before every load rebuild the process-wide sessions, and
            // lose their connections, for nothing.
            if !(_configurations.isEmpty && newValue.isEmpty) { _generation &+= 1 }
            _configurations = newValue
            lock.unlock()
        }
    }

    /// The `networkServiceType` every network session of the engine is built with (AE#1352).
    ///
    /// `.default` leaves the sessions as they are. A host that wants its media traffic marked as
    /// streaming sets `.avStreaming`, and its own sessions keep their own setting.
    ///
    /// It is a hint to the network layers, not a reservation. It marks what this device sends, so
    /// for a download the request and the acknowledgements, and not the media the server sends back.
    ///
    /// Engine-wide, and read when a session is built, by the same rules as `proxyConfigurations`:
    /// set it before the load it is meant for. Setting the value it already has changes nothing.
    /// Where AVPlayer fetches a remote URL itself (native remote HLS, native audio-only), it does
    /// not apply.
    ///
    /// Can be set from any thread.
    public static var networkServiceType: NSURLRequest.NetworkServiceType {
        get { lock.lock(); defer { lock.unlock() }; return _serviceType }
        set {
            lock.lock()
            if _serviceType != newValue { _generation &+= 1 }
            _serviceType = newValue
            lock.unlock()
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _serviceType: NSURLRequest.NetworkServiceType = .default
    nonisolated(unsafe) private static var _configurations: [ProxyConfiguration] = []
    nonisolated(unsafe) private static var _generation: UInt64 = 0

    /// Counts the changes of `proxyConfigurations` and `networkServiceType`. A process-wide session remembers the value it
    /// was built at and is rebuilt once it has moved (`SharedSession`).
    static var generation: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return _generation
    }

    /// Puts the host's settings on a configuration a session is about to be built from. With an empty
    /// list and the default service type the configuration is returned untouched, which is what keeps
    /// the default byte for byte what it was.
    @discardableResult
    static func configure(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        lock.lock()
        let configurations = _configurations
        let serviceType = _serviceType
        lock.unlock()
        if serviceType != .default { configuration.networkServiceType = serviceType }
        if !configurations.isEmpty { configuration.proxyConfigurations = configurations }
        return configuration
    }

    // MARK: - What AVPlayer may be given

    /// Whether `url` has to be kept from AVPlayer, which takes no proxy configuration.
    ///
    /// Any remote http(s) URL while the list holds something, not only one whose own host the list
    /// covers: a playlist or a redirect can lead from an uncovered host to a covered one, and
    /// AVPlayer would then fetch that one past the proxy. Fetched by the engine instead, an
    /// uncovered host still goes out directly, because the session applies the list per request.
    /// A URL on this machine never reaches a proxy and stays with AVPlayer.
    static func keepsFromAVPlayer(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host
        else { return false }
        guard !proxyConfigurations.isEmpty else { return false }
        let name = normalized(host)
        return !name.isEmpty && !isLoopback(name)
    }

    // MARK: - Which hosts the list covers

    /// Whether a request for `url` made on a session carrying the list would be sent to a proxy.
    ///
    /// AVPlayer cannot be given the list, so this is what decides that a remote source has to be
    /// fetched by the engine instead. False for anything that is not http(s).
    static func proxies(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host
        else { return false }
        return proxies(host: host, configurations: proxyConfigurations)
    }

    /// The rule the system applies to a session's `proxyConfigurations`, as measured on macOS 27
    /// with a loopback SOCKS5 listener (docs/measurements.md, AE#1196):
    ///
    /// - a configuration with no `matchDomains` takes every host, one with some takes a host that
    ///   equals an entry or ends in `.` plus the entry, compared without case. A leading `*.` or `.`
    ///   on an entry changes nothing, and an IP literal matches itself.
    /// - a request to the machine itself (`localhost`, `127.0.0.0/8`, `::1`) never goes to a proxy.
    ///
    /// `excludedDomains` is deliberately not read. The system honours it, but its getter cannot be
    /// trusted: on macOS 27.2 it hands back `matchDomains`, and nothing at all once it has been
    /// set by itself (same measurement). So an excluded host counts as covered here.
    ///
    /// That is the side to be wrong on. A host this calls proxied and the system does not is
    /// fetched by the engine directly, as AVPlayer would have fetched it. The other way round
    /// would hand AVPlayer a URL the host wanted behind its proxy.
    static func proxies(host: String, configurations: [ProxyConfiguration]) -> Bool {
        guard !configurations.isEmpty else { return false }
        let name = normalized(host)
        guard !name.isEmpty, !isLoopback(name) else { return false }
        return configurations.contains { configuration in
            let match = configuration.matchDomains
            return match.isEmpty || match.contains { covers($0, name) }
        }
    }

    private static func normalized(_ host: String) -> String {
        var name = host.lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        while name.hasSuffix(".") { name.removeLast() }
        return name
    }

    private static func covers(_ entry: String, _ name: String) -> Bool {
        var domain = normalized(entry)
        if domain.hasPrefix("*.") { domain.removeFirst(2) }
        while domain.hasPrefix(".") { domain.removeFirst() }
        guard !domain.isEmpty else { return false }
        return name == domain || name.hasSuffix("." + domain)
    }

    private static func isLoopback(_ name: String) -> Bool {
        if name == "localhost" || name.hasSuffix(".localhost") || name == "::1" { return true }
        let octets = name.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.first == "127" && octets.allSatisfy { UInt8($0) != nil }
    }

    // MARK: - Process-wide sessions

    /// A process-wide session that follows `proxyConfigurations` and `networkServiceType`.
    ///
    /// A `static let` session reads the list once, when the process first uses it, and would carry
    /// that answer for the rest of the process. This builds the session on first use like the
    /// static did, and builds a new one when a setting has changed since. Callers hold a `Lease`
    /// for as long as they make requests on it.
    final class SharedSession: @unchecked Sendable {
        private let make: @Sendable () -> URLSession
        private let lock = NSLock()
        private var current: Lease?

        /// `make` builds the session from a configuration that went through `configure(_:)`.
        init(_ make: @escaping @Sendable () -> URLSession) {
            self.make = make
        }

        /// The session for the settings as they stand. The generation is read under this session's lock,
        /// so a slower caller never replaces a newer lease with one tagged older. A change that lands
        /// while the session is built leaves a lease one behind, replaced on the next call.
        func lease() -> Lease {
            lock.lock(); defer { lock.unlock() }
            let generation = EngineNetwork.generation
            if let current, current.generation >= generation { return current }
            let lease = Lease(session: make(), generation: generation)
            current = lease
            return lease
        }

        /// A lease on a session that has no connections yet, for a reader that has to get off the one it
        /// is on (AE#1504). `URLSession` offers nothing smaller: `flush` is documented to put later requests
        /// on a new connection, and the next request went out on the old one (docs/measurements.md).
        ///
        /// It copies the old session's configuration instead of reading the settings again, so an open
        /// reader keeps its route. Later readers get it too, or a reopen would pick the slow connection
        /// out of the old pool. That pool closes when its last reader lets go of `lease`.
        func renew(_ lease: Lease) -> Lease {
            let old = lease.session
            let renewed = Lease(session: URLSession(configuration: old.configuration, delegate: old.delegate,
                                                    delegateQueue: old.delegateQueue),
                                generation: lease.generation)
            lock.lock(); defer { lock.unlock() }
            if current === lease { current = renewed }
            return renewed
        }

        /// The session a caller should use: the one it was handed (a test's), or the current
        /// shared one together with the lease that keeps it valid. The caller holds the lease
        /// until its last request on the session has been made.
        func session(or injected: URLSession?) -> (session: URLSession, lease: Lease?) {
            if let injected { return (injected, nil) }
            let lease = lease()
            return (lease.session, lease)
        }
    }

    /// One process-wide session as built for one `generation` of the settings.
    ///
    /// The session is invalidated when the last holder lets go, never before: a task created on an
    /// invalidated session raises an uncaught `NSException`, so a session that was replaced has to
    /// stay usable for the readers that are still on it. Tasks in flight finish. While settings never
    /// change, `SharedSession` holds the one lease and the session lives for the process, as the static
    /// it replaces did. Only `renew(_:)` ends that early (AE#1504).
    final class Lease: @unchecked Sendable {
        let session: URLSession
        let generation: UInt64

        init(session: URLSession, generation: UInt64) {
            self.session = session
            self.generation = generation
        }

        deinit { session.finishTasksAndInvalidate() }
    }
}
