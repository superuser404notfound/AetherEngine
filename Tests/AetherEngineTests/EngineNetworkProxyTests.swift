import Foundation
import Network
import Testing

@testable import AetherEngine

/// AE#1196: `EngineNetwork.proxyConfigurations` reaches every kind of request the engine makes.
///
/// The origins here are loopback servers addressed by a host name that exists nowhere
/// (`media.aether-proxy.test`). Only the SOCKS5 proxy can turn that name into a connection, because
/// SOCKS5 with a domain address resolves at the proxy, so a response is proof the request went
/// through it and a request sent directly cannot even resolve. The proxy records what it was asked.
///
/// Everything that sets `EngineNetwork.proxyConfigurations` or `networkServiceType` lives in this one
/// suite: both are process-wide and suites otherwise run in parallel. Every list set here names `matchDomains`, so
/// the other suites' origins on `127.0.0.1` are outside it while a test of this suite runs.
@Suite("EngineNetwork.proxyConfigurations (AE#1196)", .serialized, .timeLimit(.minutes(3)))
struct EngineNetworkProxyTests {

    private static let domain = "aether-proxy.test"
    private static let host = "media.aether-proxy.test"

    private static func socks(port: UInt16) throws -> ProxyConfiguration {
        var configuration = ProxyConfiguration(
            socksv5Proxy: .hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port))))
        configuration.matchDomains = [domain]
        return configuration
    }

    /// Sets the list for one test and puts back what was there.
    private static func withProxies<T>(_ list: [ProxyConfiguration],
                                       _ body: () async throws -> T) async rethrows -> T {
        let previous = EngineNetwork.proxyConfigurations
        defer { EngineNetwork.proxyConfigurations = previous }
        EngineNetwork.proxyConfigurations = list
        return try await body()
    }

    private static func url(_ path: String, port: UInt16) throws -> URL {
        try #require(URL(string: "http://\(host):\(port)\(path)"))
    }

    /// Every request the proxy saw was a CONNECT that named the made-up host, by name.
    private static func expectOnlyProxiedConnects(_ proxy: LoopbackSOCKS5Proxy, to port: UInt16,
                                                  sourceLocation: SourceLocation = #_sourceLocation) {
        let requests = proxy.requests
        #expect(!requests.isEmpty, "nothing reached the proxy", sourceLocation: sourceLocation)
        for request in requests {
            #expect(request == .init(command: 1, address: .domain, host: host, port: port),
                    sourceLocation: sourceLocation)
        }
    }

    // MARK: - The setting

    @Test("No list is set by default, and a session configuration is left as it was")
    func emptyByDefault() {
        #expect(EngineNetwork.proxyConfigurations.isEmpty)
        let configuration = EngineNetwork.configure(.ephemeral)
        #expect(configuration.proxyConfigurations.isEmpty)
        // An empty list replacing an empty list is not a change: no process-wide session is rebuilt.
        let generation = EngineNetwork.generation
        EngineNetwork.proxyConfigurations = []
        #expect(EngineNetwork.generation == generation)
    }

    /// A configuration of its own every time. A `ProxyConfiguration` copied from another shares its
    /// state with it (measured, docs/measurements.md), so one edited copy would edit them all.
    private static func configuration(match: [String] = [], excluded: [String] = []) -> ProxyConfiguration {
        var configuration = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: 1080))
        if !match.isEmpty { configuration.matchDomains = match }
        if !excluded.isEmpty { configuration.excludedDomains = excluded }
        return configuration
    }

    @Test("Which hosts a list covers follows the rule the system applies")
    func coveredHosts() throws {
        let everything = [Self.configuration()]
        #expect(!EngineNetwork.proxies(host: "media.example", configurations: []))
        #expect(EngineNetwork.proxies(host: "media.example", configurations: everything))
        #expect(EngineNetwork.proxies(host: "10.9.8.7", configurations: everything))
        // A request to the machine itself never goes to a proxy.
        for own in ["127.0.0.1", "127.9.9.9", "localhost", "LOCALHOST", "[::1]", "::1"] {
            #expect(!EngineNetwork.proxies(host: own, configurations: everything), "\(own)")
        }

        let scoped = [Self.configuration(match: ["aether-proxy.test", "10.9.8.7"])]
        for covered in ["aether-proxy.test", "media.aether-proxy.test", "a.b.aether-proxy.test",
                        "MEDIA.Aether-Proxy.TEST", "media.aether-proxy.test.", "10.9.8.7"] {
            #expect(EngineNetwork.proxies(host: covered, configurations: scoped), "\(covered)")
        }
        for direct in ["xaether-proxy.test", "other.test", "aether-proxy.test.example", "10.9.8.70"] {
            #expect(!EngineNetwork.proxies(host: direct, configurations: scoped), "\(direct)")
        }
        for spelling in ["*.aether-proxy.test", ".aether-proxy.test"] {
            let wildcard = [Self.configuration(match: [spelling])]
            #expect(EngineNetwork.proxies(host: "aether-proxy.test", configurations: wildcard))
            #expect(EngineNetwork.proxies(host: "media.aether-proxy.test", configurations: wildcard))
        }

        // One configuration that takes the host is enough.
        let elsewhere = Self.configuration(match: ["other.test"])
        #expect(!EngineNetwork.proxies(host: "media.aether-proxy.test", configurations: [elsewhere]))
        #expect(EngineNetwork.proxies(host: "media.aether-proxy.test", configurations: [elsewhere] + scoped))

        // `excludedDomains` is not read, because its getter cannot be: an excluded host counts as
        // covered, which costs a relay the system would not have needed and never a request past
        // the proxy. With a match list beside it or alone, the answer is the match list's.
        let excluding = [Self.configuration(match: ["aether-proxy.test"], excluded: ["cdn.aether-proxy.test"])]
        #expect(EngineNetwork.proxies(host: "cdn.aether-proxy.test", configurations: excluding))
        #expect(EngineNetwork.proxies(host: "media.aether-proxy.test", configurations: excluding))
        #expect(!EngineNetwork.proxies(host: "other.test", configurations: excluding))
        let onlyExcluding = [Self.configuration(excluded: ["cdn.aether-proxy.test"])]
        #expect(EngineNetwork.proxies(host: "cdn.aether-proxy.test", configurations: onlyExcluding))
        #expect(EngineNetwork.proxies(host: "media.aether-proxy.test", configurations: onlyExcluding))

        #expect(!EngineNetwork.proxies(try #require(URL(string: "file:///media.mkv"))))
        #expect(!EngineNetwork.proxies(try #require(URL(string: "smb://media.aether-proxy.test/a.mkv"))))
    }

    @Test("A process-wide session is rebuilt when the list changes, and the old one stays usable")
    func sharedSessionFollowsTheList() async throws {
        let shared = EngineNetwork.SharedSession {
            URLSession(configuration: EngineNetwork.configure(.ephemeral))
        }
        let direct = shared.lease()
        #expect(shared.lease() === direct, "an unchanged list builds no second session")
        #expect(direct.session.configuration.proxyConfigurations.isEmpty)

        try await Self.withProxies([Self.socks(port: 1080)]) {
            let proxied = shared.lease()
            #expect(proxied !== direct)
            #expect(proxied.session.configuration.proxyConfigurations.count == 1)
            #expect(shared.lease() === proxied)
            // A reader that was built before the change is still on the old session and makes its
            // next request there. An invalidated session would raise here.
            direct.session.dataTask(with: try #require(URL(string: "http://127.0.0.1:9/"))).cancel()
        }
        let again = shared.lease()
        #expect(again !== direct, "clearing the list is a change too")
        #expect(again.session.configuration.proxyConfigurations.isEmpty)
    }

    @Test("AE#1504: a renewed lease is a new session on the old route, and later readers get it too")
    func renewedLeaseKeepsTheRoute() async throws {
        let shared = EngineNetwork.SharedSession {
            URLSession(configuration: EngineNetwork.configure(.ephemeral))
        }
        try await Self.withProxies([Self.socks(port: 1080)]) {
            let old = shared.lease()
            let renewed = shared.renew(old)
            #expect(renewed.session !== old.session)
            #expect(renewed.session.configuration.proxyConfigurations.count == 1)
            #expect(shared.lease() === renewed, "a reopen would pick the slow connection out of the old pool")
            old.session.dataTask(with: try #require(URL(string: "http://127.0.0.1:9/"))).cancel()

            // A reader still on the old session renews for itself and leaves the shared one alone.
            let again = shared.renew(old)
            #expect(again !== renewed)
            #expect(shared.lease() === renewed)
        }
        // The film that is playing keeps its route when the list changes; the next load does not.
        let direct = shared.lease()
        #expect(direct.session.configuration.proxyConfigurations.isEmpty)
    }

    // MARK: - The network service type (AE#1352)

    private static func withServiceType<T>(_ type: NSURLRequest.NetworkServiceType,
                                           _ body: () throws -> T) rethrows -> T {
        let previous = EngineNetwork.networkServiceType
        defer { EngineNetwork.networkServiceType = previous }
        EngineNetwork.networkServiceType = type
        return try body()
    }

    @Test("The service type is default until a host sets one, and setting the same one rebuilds nothing")
    func serviceTypeDefault() {
        #expect(EngineNetwork.networkServiceType == .default)
        // A configuration's own type survives the default setting.
        let own = URLSessionConfiguration.ephemeral
        own.networkServiceType = .responsiveData
        #expect(EngineNetwork.configure(own).networkServiceType == .responsiveData)

        let generation = EngineNetwork.generation
        EngineNetwork.networkServiceType = .default
        #expect(EngineNetwork.generation == generation)
    }

    @Test("Sessions built after the change carry the service type, the host's own do not")
    func serviceTypeReachesTheEngineSessions() {
        Self.withServiceType(.avStreaming) {
            for longLived in [false, true] {
                #expect(AVIOReader.makeSessionConfig(longLived: longLived).networkServiceType == .avStreaming)
            }
            #expect(SidecarTextFetch.sessionConfiguration().networkServiceType == .avStreaming)
            #expect(HLSLiveIngestReader.makeSharedSessionConfiguration().networkServiceType == .avStreaming)
            #expect(URLSessionConfiguration.ephemeral.networkServiceType == .default)
            #expect(URLSessionConfiguration.default.networkServiceType == .default)
        }
        #expect(AVIOReader.makeSessionConfig().networkServiceType == .default)
    }

    @Test("A process-wide session is rebuilt when the service type changes, next to a proxy list too")
    func sharedSessionFollowsTheServiceType() async throws {
        let shared = EngineNetwork.SharedSession {
            URLSession(configuration: EngineNetwork.configure(.ephemeral))
        }
        let before = shared.lease()
        #expect(before.session.configuration.networkServiceType == .default)
        try Self.withServiceType(.avStreaming) {
            let marked = shared.lease()
            #expect(marked !== before)
            #expect(marked.session.configuration.networkServiceType == .avStreaming)
            #expect(shared.lease() === marked)
            // The replaced session is still usable for a reader that holds it.
            before.session.dataTask(with: try #require(URL(string: "http://127.0.0.1:9/"))).cancel()
        }
        #expect(shared.lease().session.configuration.networkServiceType == .default)

        try await Self.withProxies([Self.socks(port: 1080)]) {
            Self.withServiceType(.avStreaming) {
                let both = shared.lease().session.configuration
                #expect(both.networkServiceType == .avStreaming)
                #expect(both.proxyConfigurations.count == 1)
            }
        }
    }

    // MARK: - Through a proxy

    @Test("A data task on a process-wide session arrives at the proxy as CONNECT")
    func dataTaskGoesThroughTheProxy() async throws {
        let origin = try #require(CannedHTTPOrigin())
        defer { origin.stop() }
        origin.route("/film.srt", .body("1\n00:00:01,000 --> 00:00:02,000\nhello\n", contentType: "text/plain"))
        let proxy = try #require(LoopbackSOCKS5Proxy())
        defer { proxy.stop() }

        try await Self.withProxies([Self.socks(port: proxy.port)]) {
            let file = try await SidecarTextFetch.download(
                try Self.url("/film.srt", port: origin.port), headers: [:], formatHint: nil)
            defer { try? FileManager.default.removeItem(at: file) }
            #expect(try String(contentsOf: file, encoding: .utf8).contains("hello"))
        }
        #expect(origin.requests(to: "/film.srt").count == 1)
        Self.expectOnlyProxiedConnects(proxy, to: origin.port)
    }

    @Test("The reader's ranges arrive at the proxy, and an open reader keeps its sessions when the list is cleared")
    func readerGoesThroughTheProxyAndStaysThere() async throws {
        // Large enough that a seek near the end is outside anything the reader holds, so it has to ask.
        let total: Int64 = 96 * 1024 * 1024
        let farOffset: Int64 = 80 * 1024 * 1024
        let origin = try #require(ThrottledOriginServer(totalSize: total, throttleUs: 0, patternedBody: true))
        defer { origin.stop() }
        let proxy = try #require(LoopbackSOCKS5Proxy())
        defer { proxy.stop() }
        let source = try Self.url("/movie.bin", port: origin.port)

        let previous = EngineNetwork.proxyConfigurations
        defer { EngineNetwork.proxyConfigurations = previous }
        EngineNetwork.proxyConfigurations = [try Self.socks(port: proxy.port)]

        let reader = AVIOReader(url: source, chunkSize: 256 * 1024, prefetchEnabled: false,
                                chunkRequestTimeout: 30, chunkMaxRetries: 1)
        defer { reader.markClosed(); reader.close() }
        let first = ReadResult()
        let opened = runOnOwnThread {
            do {
                try reader.open()
                first.set(Self.read(reader, count: 256 * 1024))
            } catch {
                first.fail(error)
            }
        }
        try await waitFor { opened.isSet }
        #expect(first.error == nil, "open failed: \(String(describing: first.error))")
        #expect(first.bytes.count == 256 * 1024)
        #expect(first.bytes.first == ThrottledOriginServer.patternByte(at: 0))
        let requestsBefore = origin.rangeRequestCount
        #expect(requestsBefore > 0)

        // The list goes away while the reader is open. A seek far ahead needs a new request, for a
        // host name only the proxy can reach, so it is answered only if the reader is still on the
        // sessions it was built with.
        EngineNetwork.proxyConfigurations = []
        let far = ReadResult()
        let sought = runOnOwnThread {
            guard reader.seek(offset: farOffset, whence: Int32(SEEK_SET)) == farOffset else { return }
            far.set(Self.read(reader, count: 256 * 1024))
        }
        try await waitFor { sought.isSet }
        #expect(far.bytes.count == 256 * 1024)
        #expect(far.bytes.first == ThrottledOriginServer.patternByte(at: farOffset))
        #expect(origin.rangeRequestCount > requestsBefore, "the seek was served without a new request")
        Self.expectOnlyProxiedConnects(proxy, to: origin.port)
    }

    @Test("A stream task arrives at the proxy as CONNECT, with no special case")
    func streamTaskGoesThroughTheProxy() async throws {
        let total: Int64 = 512 * 1024
        let origin = try #require(ThrottledOriginServer(totalSize: total, throttleUs: 0))
        defer { origin.stop() }
        let proxy = try #require(LoopbackSOCKS5Proxy())
        defer { proxy.stop() }

        let delegate = HeldRecorder()
        try await Self.withProxies([Self.socks(port: proxy.port)]) {
            let connection = HeldSourceConnection(
                url: try Self.url("/movie.bin", port: origin.port), offset: 0, extraHeaders: [:],
                userAgent: "AetherEngine/test", label: "proxy-test", delegate: delegate)
            connection.start()
            try await waitFor { delegate.ended }
        }
        #expect(delegate.endError == nil)
        #expect(delegate.statuses == [206])
        #expect(Int64(delegate.byteCount) == total)
        Self.expectOnlyProxiedConnects(proxy, to: origin.port)
    }

    @Test("A relayed native HLS load fetches playlists and segments through the proxy")
    func relayedHLSLoadGoesThroughTheProxy() async throws {
        let origin = try #require(Self.hlsOrigin())
        defer { origin.stop() }
        let proxy = try #require(LoopbackSOCKS5Proxy())
        defer { proxy.stop() }
        let master = try Self.url("/master.m3u8", port: origin.port)

        try await Self.withProxies([Self.socks(port: proxy.port)]) {
            // What the native remote HLS route reads to decide that AVPlayer must not get this URL.
            #expect(EngineNetwork.proxies(master))
            // The stand-in the route mounts for it, and a client in AVPlayer's place: it only ever
            // talks to loopback.
            let prepared = try #require(await RemoteHLSStandIn.prepare(
                originURL: master, tracks: [], httpHeaders: [:], needsRelay: true))
            defer { prepared.tearDown() }
            #expect(prepared.masterURL.host == "127.0.0.1")

            let masterBody = try await Self.text(of: prepared.masterURL)
            #expect(masterBody.contains("#EXT-X-STREAM-INF"))
            let variant = try #require(Self.firstLocalURI(in: masterBody))
            let mediaBody = try await Self.text(of: variant)
            #expect(mediaBody.contains("#EXTINF"))
            let segment = try #require(Self.firstLocalURI(in: mediaBody))
            #expect(try await Self.text(of: segment) == Self.segmentBody)
        }
        #expect(origin.requests.map(\.path) == ["/master.m3u8", "/media.m3u8", "/seg0.ts"])
        Self.expectOnlyProxiedConnects(proxy, to: origin.port)
    }

    @Test("The native remote HLS route hands AVPlayer the relay, never the origin, once the list holds something")
    @MainActor
    func nativeRouteMountsTheRelayForACoveredOrigin() async throws {
        let origin = try #require(Self.hlsOrigin())
        defer { origin.stop() }
        let proxy = try #require(LoopbackSOCKS5Proxy())
        defer { proxy.stop() }
        let master = try Self.url("/master.m3u8", port: origin.port)
        let engine = AetherEngine()

        // Outside the list there is nothing to stand in for: AVPlayer gets the origin as before.
        let uncovered = try await engine.prepareRemoteHLSStandIn(
            originURL: master, options: LoadOptions(nativeRemoteHLS: true), startPosition: nil,
            expectedGeneration: engine.loadGeneration)
        #expect(uncovered == nil)
        #expect(engine.remoteHLSStandIn == nil)

        // Set by hand: `withProxies` takes a closure that cannot carry the main-actor engine.
        let previous = EngineNetwork.proxyConfigurations
        defer { EngineNetwork.proxyConfigurations = previous }
        EngineNetwork.proxyConfigurations = [try Self.socks(port: proxy.port)]
        do {
            for isLive in [false, true] {
                var options = LoadOptions(nativeRemoteHLS: true)
                options.isLive = isLive
                let playbackURL = try await engine.prepareRemoteHLSStandIn(
                    originURL: master, options: options, startPosition: nil,
                    expectedGeneration: engine.loadGeneration)
                let served = try #require(playbackURL, "live: \(isLive)")
                #expect(served.host == "127.0.0.1", "live: \(isLive)")
                #expect(served != master)
                #expect(engine.remoteHLSStandIn != nil)
                engine.remoteHLSStandIn?.tearDown()
                engine.remoteHLSStandIn = nil
            }

            // An origin the list does not cover is relayed too: its playlist could name a covered
            // host, and AVPlayer would fetch that one without the proxy.
            let elsewhere = try #require(URL(string: "http://portal.elsewhere.test:\(origin.port)/master.m3u8"))
            #expect(!EngineNetwork.proxies(elsewhere))
            let relayed = try await engine.prepareRemoteHLSStandIn(
                originURL: elsewhere, options: LoadOptions(nativeRemoteHLS: true), startPosition: nil,
                expectedGeneration: engine.loadGeneration)
            #expect(try #require(relayed).host == "127.0.0.1")
            engine.remoteHLSStandIn?.tearDown()
            engine.remoteHLSStandIn = nil
        }
        // Mounting the relay asks the origin nothing; the player's own reads would go through it.
        #expect(origin.requests.isEmpty)
    }

    @Test("Any remote URL is kept from AVPlayer while the list holds something, a local one never")
    func whatAVPlayerMayTake() async throws {
        let remote = try #require(URL(string: "https://cdn.elsewhere.test/a.m3u8"))
        let local = try #require(URL(string: "http://127.0.0.1:8080/a.m3u8"))
        let file = URL(fileURLWithPath: "/tmp/a.m3u8")
        let localhost = try #require(URL(string: "http://localhost/a"))
        #expect(!EngineNetwork.keepsFromAVPlayer(remote))
        try await Self.withProxies([Self.socks(port: 9)]) {
            #expect(EngineNetwork.keepsFromAVPlayer(remote))
            #expect(!EngineNetwork.keepsFromAVPlayer(local))
            #expect(!EngineNetwork.keepsFromAVPlayer(localhost))
            #expect(!EngineNetwork.keepsFromAVPlayer(file))
        }
    }

    @Test("A relay that cannot come up fails the load for a covered origin")
    func missingRelayRefusesACoveredOrigin() {
        let proxied = AetherEngine.standInRefusal(timelineOrigin: nil, proxied: true)
        guard case .proxiedOriginRelayUnavailable? = proxied else {
            Issue.record("expected proxiedOriginRelayUnavailable, got \(String(describing: proxied))")
            return
        }
        let timeline = AetherEngine.standInRefusal(timelineOrigin: 10, proxied: true)
        guard case .timelineOriginRelayUnavailable? = timeline else {
            Issue.record("expected timelineOriginRelayUnavailable, got \(String(describing: timeline))")
            return
        }
        #expect(AetherEngine.standInRefusal(timelineOrigin: nil, proxied: false) == nil)
    }

    // MARK: - A proxy that is not there

    @Test("With the proxy unreachable every request fails and none reaches the origin")
    func unreachableProxyFailsEveryRequest() async throws {
        let dataOrigin = try #require(CannedHTTPOrigin())
        defer { dataOrigin.stop() }
        dataOrigin.route("/film.srt", .body("hello", contentType: "text/plain"))
        let mediaOrigin = try #require(ThrottledOriginServer(totalSize: 512 * 1024, throttleUs: 0))
        defer { mediaOrigin.stop() }
        let hls = try #require(Self.hlsOrigin())
        defer { hls.stop() }
        let nowhere = try #require(RefusingLoopbackPort())

        // `allowFailover` is left alone, which is false: the engine does not touch a configuration.
        try await Self.withProxies([Self.socks(port: nowhere.port)]) {
            await #expect(throws: (any Error).self) {
                _ = try await SidecarTextFetch.download(
                    try Self.url("/film.srt", port: dataOrigin.port), headers: [:], formatHint: nil)
            }

            // The load: a reader whose source cannot be opened fails it.
            let reader = AVIOReader(url: try Self.url("/movie.bin", port: mediaOrigin.port),
                                    chunkRequestTimeout: 10, chunkMaxRetries: 1)
            defer { reader.markClosed(); reader.close() }
            let outcome = ReadResult()
            let tried = runOnOwnThread {
                do { try reader.open() } catch { outcome.fail(error) }
            }
            try await waitFor { tried.isSet }
            #expect(outcome.error != nil, "the reader opened a source whose proxy is not there")

            let held = HeldRecorder()
            let connection = HeldSourceConnection(
                url: try Self.url("/movie.bin", port: mediaOrigin.port), offset: 0, extraHeaders: [:],
                userAgent: nil, label: "proxy-test", delegate: held)
            connection.start()
            try await waitFor { held.ended }
            #expect(held.endError != nil)
            #expect(held.statuses.isEmpty)

            // The relayed route: the player gets a 502 from loopback, never the origin's bytes.
            let prepared = try #require(await RemoteHLSStandIn.prepare(
                originURL: try Self.url("/master.m3u8", port: hls.port), tracks: [], httpHeaders: [:],
                needsRelay: true))
            defer { prepared.tearDown() }
            var request = URLRequest(url: prepared.masterURL)
            request.timeoutInterval = 150
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 502)
        }
        #expect(dataOrigin.requests.isEmpty)
        #expect(mediaOrigin.requestLog.isEmpty)
        #expect(hls.requests.isEmpty)
    }

    // MARK: - Helpers

    private static let segmentBody = "not really a transport stream"

    private static func hlsOrigin() -> CannedHTTPOrigin? {
        guard let origin = CannedHTTPOrigin() else { return nil }
        origin.route("/master.m3u8", .body("""
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=800000
            media.m3u8

            """, contentType: "application/vnd.apple.mpegurl"))
        origin.route("/media.m3u8", .body("""
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:4
            #EXTINF:4.0,
            seg0.ts
            #EXT-X-ENDLIST

            """, contentType: "application/vnd.apple.mpegurl"))
        origin.route("/seg0.ts", .body(segmentBody, contentType: "video/mp2t"))
        return origin
    }

    /// The first URI a relayed playlist names, which is always the relay's own address.
    private static func firstLocalURI(in playlist: String) -> URL? {
        playlist.components(separatedBy: "\n")
            .first { $0.hasPrefix("http://127.0.0.1:") }
            .flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// A request to the relay's loopback address. 150 s only because a request must name something;
    /// the hang catcher is the suite's `.timeLimit`.
    private static func text(of url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 150
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        return String(decoding: data, as: UTF8.self)
    }

    /// Blocks: called on a thread of its own.
    private static func read(_ reader: AVIOReader, count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = bytes[got...].withUnsafeMutableBufferPointer {
                reader.read(into: $0.baseAddress!, size: Int32(min($0.count, 256 * 1024)))
            }
            if n <= 0 { break }
            got += Int(n)
        }
        return Array(bytes[..<got])
    }
}

/// What a blocking read on its own thread came back with.
private final class ReadResult: @unchecked Sendable {
    private let lock = NSLock()
    private var _bytes: [UInt8] = []
    private var _error: Error?
    func set(_ bytes: [UInt8]) { lock.withLock { _bytes = bytes } }
    func fail(_ error: Error) { lock.withLock { _error = error } }
    var bytes: [UInt8] { lock.withLock { _bytes } }
    var error: Error? { lock.withLock { _error } }
}

/// Takes everything a held connection delivers and counts it.
private final class HeldRecorder: HeldSourceConnectionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _statuses: [Int] = []
    private var _byteCount = 0
    private var _ended = false
    private var _endError: Error?

    var statuses: [Int] { lock.withLock { _statuses } }
    var byteCount: Int { lock.withLock { _byteCount } }
    var ended: Bool { lock.withLock { _ended } }
    var endError: Error? { lock.withLock { _endError } }

    func heldConnection(_ connection: HeldSourceConnection, didReceive response: HTTPURLResponse,
                        from url: URL) -> Bool {
        lock.withLock { _statuses.append(response.statusCode) }
        return response.statusCode == 200 || response.statusCode == 206
    }

    func heldConnection(_ connection: HeldSourceConnection, didReceive data: Data) {
        lock.withLock { _byteCount += data.count }
    }

    func heldConnectionPullBudget(_ connection: HeldSourceConnection) -> Int { 128 * 1024 }

    func heldConnection(_ connection: HeldSourceConnection, didEndWith error: Error?) {
        lock.withLock {
            _endError = error
            _ended = true
        }
    }
}
