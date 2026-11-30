import Foundation
import Testing
@testable import AetherEngine

/// `LoadOptions.timelineOrigin` on the relay: every media playlist it serves starts at item zero.
@Suite("Timeline origin through the relay", .timeLimit(.minutes(3)))
@MainActor
struct TimelineOriginRelayTests {

    static let media = """
    #EXTM3U
    #EXT-X-VERSION:7
    #EXT-X-PLAYLIST-TYPE:EVENT
    #EXT-X-START:TIME-OFFSET=0.001,PRECISE=YES
    #EXT-X-TARGETDURATION:10
    #EXT-X-MEDIA-SEQUENCE:15
    #EXT-X-MAP:URI="segment/init.mp4"
    #EXTINF:10.417000,
    segment/seg_00015.m4s
    #EXTINF:10.416000,
    segment/seg_00016.m4s
    """

    static let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nmedia.m3u8\n"

    private func served(_ path: String, body: String, origin timelineOrigin: Double?) async throws
        -> (text: String, relay: HLSOriginRelay, server: HLSLocalServer, originURL: URL, canned: CannedHTTPOrigin)
    {
        let canned = try #require(CannedHTTPOrigin())
        canned.route(path, .body(body, contentType: "application/vnd.apple.mpegurl"))
        let relay = HLSOriginRelay(timelineOrigin: timelineOrigin)
        let server = HLSLocalServer(relay: relay)
        try server.start()
        let originURL = try #require(URL(string: canned.baseURL + path))
        relay.grantCredentials(to: originURL, httpHeaders: [:])
        let local = try #require(server.relayURL(for: originURL))
        let (data, response) = try await URLSession.shared.data(from: local)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        return (String(decoding: data, as: UTF8.self), relay, server, originURL, canned)
    }

    @Test("a media playlist comes back with the gap and relayed segments")
    func relayPrefixesMediaPlaylistWithOrigin() async throws {
        let got = try await served("/hls/media.m3u8", body: Self.media, origin: 31.25)
        defer { got.server.stop(); got.relay.stop(); got.canned.stop() }
        let lines = got.text.components(separatedBy: "\n")
        #expect(lines.filter { $0 == "#EXT-X-GAP" }.count == 4)
        #expect(lines.contains("#EXTINF:1.250,"))
        #expect(lines.contains("#EXT-X-START:TIME-OFFSET=31.251,PRECISE=YES"))
        let segments = lines.filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix(RemoteHLSTimelineGap.uriPrefix) }
        #expect(segments.count == 2)
        #expect(segments.allSatisfy { $0.contains(HLSOriginRelay.route) })
    }

    @Test("a master playlist gets no gap")
    func relayLeavesMasterAlone() async throws {
        let got = try await served("/hls/master.m3u8", body: Self.master, origin: 31.25)
        defer { got.server.stop(); got.relay.stop(); got.canned.stop() }
        #expect(!got.text.contains("EXT-X-GAP"))
        #expect(got.text.contains(HLSOriginRelay.route))
    }

    @Test("without an origin the relay serves exactly the rewrite it always served")
    func relayWithoutOriginIsUnchanged() async throws {
        let got = try await served("/hls/media.m3u8", body: Self.media, origin: nil)
        defer { got.server.stop(); got.relay.stop(); got.canned.stop() }
        let expected = got.relay.rewritePlaylist(
            Self.media, relativeTo: got.originURL, port: got.server.port, token: got.server.pathToken)
        #expect(got.text == expected)
    }

    @Test("a stand-in with nothing but an origin still mounts the relay")
    func standInStartsForOriginAlone() async throws {
        let originURL = URL(string: "http://127.0.0.1:9/hls/media.m3u8")!
        let withOrigin = await RemoteHLSSubtitleProxy.prepare(
            originURL: originURL, tracks: [], httpHeaders: [:], needsRelay: true, timelineOrigin: 10)
        defer { withOrigin?.tearDown() }
        #expect(withOrigin?.masterURL.host == "127.0.0.1")
        #expect(withOrigin?.masterURL.port != 9)
        let options = LoadOptions(nativeRemoteHLS: true, timelineOrigin: 10)
        #expect(options.effectiveTimelineOrigin == 10)
    }

    @Test("the engine's whole-program subtitle rendition spans the origin")
    func wholeProgramRenditionSpansOrigin() async throws {
        let canned = try #require(CannedHTTPOrigin())
        defer { canned.stop() }
        // 58.75 s of program in five entries, finished.
        var vod = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:13", "#EXT-X-MEDIA-SEQUENCE:3",
                   "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-MAP:URI=\"init.mp4\""]
        for (i, d) in [12.5, 12.5, 12.5, 12.5, 8.75].enumerated() {
            vod += [String(format: "#EXTINF:%.3f,", d), "seg\(i).m4s"]
        }
        vod.append("#EXT-X-ENDLIST")
        canned.route("/vod/media.m3u8", .body(vod.joined(separator: "\n"), contentType: "application/vnd.apple.mpegurl"))
        canned.route("/subs/en.srt", .body("1\n00:00:40,000 --> 00:00:42,000\nHello\n", contentType: "text/plain"))
        let track = RemoteHLSSubtitleProvider.Track(
            externalID: AetherEngine.externalSubtitleTrackIDBase,
            source: ExternalSubtitleTrack(url: URL(string: canned.baseURL + "/subs/en.srt")!, language: "en"))
        let prepared = try #require(await RemoteHLSSubtitleProxy.prepare(
            originURL: URL(string: canned.baseURL + "/vod/media.m3u8")!, tracks: [track], httpHeaders: [:],
            needsRelay: true, timelineOrigin: 31.25))
        defer { prepared.tearDown() }
        let (masterData, _) = try await URLSession.shared.data(from: prepared.masterURL)
        let master = String(decoding: masterData, as: UTF8.self)
        let line = try #require(master.components(separatedBy: "\n").first { $0.contains("TYPE=SUBTITLES") })
        let uri = try #require(line.components(separatedBy: "URI=\"").last?.components(separatedBy: "\"").first)
        let renditionURL = try #require(URL(string: uri, relativeTo: prepared.masterURL)?.absoluteURL)
        let (data, _) = try await URLSession.shared.data(from: renditionURL)
        let rendition = String(decoding: data, as: UTF8.self)
        #expect(rendition.contains("#EXTINF:90.000"))
    }
}

/// A relay is stopped while its server can still be handling a request (a stop or a reopen while
/// AVPlayer fetches a segment). A fetch that starts after the stop must fail quietly: a task created
/// on the invalidated session is an uncaught NSException that takes the whole app down.
@Suite("Relay after stop", .timeLimit(.minutes(3)))
struct RelayAfterStopTests {
    @Test("a request that reaches a stopped relay is answered, not crashed on")
    func requestAfterStopFailsQuietly() async throws {
        let canned = try #require(CannedHTTPOrigin())
        defer { canned.stop() }
        canned.route("/hls/media.m3u8", .body("#EXTM3U\n", contentType: "application/vnd.apple.mpegurl"))
        let relay = HLSOriginRelay(timelineOrigin: 10)
        let server = HLSLocalServer(relay: relay)
        try server.start()
        defer { server.stop() }
        let originURL = try #require(URL(string: canned.baseURL + "/hls/media.m3u8"))
        relay.grantCredentials(to: originURL, httpHeaders: [:])
        let local = try #require(server.relayURL(for: originURL))
        relay.stop()
        let (_, response) = try await URLSession.shared.data(from: local)
        #expect((response as? HTTPURLResponse)?.statusCode == 502)
    }
}
