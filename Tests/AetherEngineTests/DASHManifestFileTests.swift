import Foundation
import AetherLibavcodec
import Testing
@testable import AetherEngine

/// AE#1181: an on-demand MPD the host built itself and wrote to a local `.mpd` file. The manifest is
/// read from disk; everything after it is the AE#859 path, with the MPD-level BaseURL standing in for
/// the manifest's origin.
enum DASHManifestFile {
    /// Writes `text` to a fresh temporary directory as `name` and returns its file URL.
    static func write(_ text: String, name: String = "presentation.mpd") throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dash-manifest-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// The fixture manifest with an MPD-level BaseURL, so its relative representation URLs resolve
    /// against `base`. `nativeVideo` addresses the 64x64 video the native route can decode.
    static func manifest(base: String?, videoURL: String = "v.mp4", audio1URL: String = "a1.mp4",
                         audio2URL: String = "a2.mp4", nativeVideo: Bool = false) -> String {
        var mpd = DASHFixture.manifest(videoURL: videoURL, audio1URL: audio1URL, audio2URL: audio2URL)
        if nativeVideo {
            let head = DASHFixture.nativeVideoHead
            mpd = mpd
                .replacingOccurrences(of: #"indexRange="896-999""#,
                                      with: #"indexRange="\#(head.index.lowerBound)-\#(head.index.upperBound)""#)
                .replacingOccurrences(of: #"range="0-855""#,
                                      with: #"range="0-\#(head.initialization.upperBound)""#)
        }
        guard let base else { return mpd }
        return mpd.replacingOccurrences(of: "<Period duration", with: "<BaseURL>\(base)/</BaseURL><Period duration")
    }

    static func origin() throws -> RangeFilesOrigin {
        let origin = try #require(RangeFilesOrigin())
        origin.serve("/v.mp4", DASHFixture.video)
        origin.serve("/a1.mp4", DASHFixture.audio1)
        origin.serve("/a2.mp4", DASHFixture.audio2)
        origin.serve("/native-v.mp4", DASHFixture.nativeVideo)
        return origin
    }
}

@Suite("DASH manifest from a file", .timeLimit(.minutes(3)))
struct DASHManifestFileTests {

    @Test("a local .mpd opens as DASH against its BaseURL, with the headers on every request (AE#1181)")
    func opensAgainstBaseURL() throws {
        let origin = try DASHManifestFile.origin()
        defer { origin.stop() }
        let file = try DASHManifestFile.write(DASHManifestFile.manifest(base: origin.baseURL))
        defer { DASHManifestFile.remove(file) }

        let demuxer = Demuxer()
        try demuxer.open(url: file, extraHeaders: ["Referer": "https://site.example.invalid/", "X-Session": "s1"])
        defer { demuxer.close() }
        #expect(demuxer.isDASHSource)
        #expect(DASHSourceOpener.isKnownManifest(file))
        #expect(demuxer.videoStreamIndex >= 0)
        #expect(demuxer.audioTrackInfos().map(\.language) == ["eng", "deu"])
        #expect(demuxer.dashRandomAccessStartsSeconds == [0, 2, 4, 6, 8, 10])
        let requests = origin.requests
        #expect(Set(requests.map(\.path)) == ["/v.mp4", "/a1.mp4", "/a2.mp4"])
        #expect(requests.allSatisfy {
            $0.headers["referer"] == "https://site.example.invalid/" && $0.headers["x-session"] == "s1"
        })
    }

    @Test("a stream seek on a file manifest lands on the sync sample near the target (AE#1181)")
    func seeks() throws {
        let origin = try DASHManifestFile.origin()
        defer { origin.stop() }
        let file = try DASHManifestFile.write(DASHManifestFile.manifest(base: origin.baseURL))
        defer { DASHManifestFile.remove(file) }
        let demuxer = Demuxer()
        try demuxer.open(url: file)
        defer { demuxer.close() }
        let video = demuxer.videoStreamIndex
        let tb = try #require(demuxer.stream(at: video)).pointee.time_base
        func firstVideoSeconds() throws -> Double? {
            while let packet = try demuxer.readPacket() {
                defer { var owned: UnsafeMutablePointer<AVPacket>? = packet; trackedPacketFree(&owned) }
                if packet.pointee.stream_index == video {
                    return Double(packet.pointee.pts) * Double(tb.num) / Double(tb.den)
                }
            }
            return nil
        }
        #expect(demuxer.seek(to: 10.0))
        let far = try #require(try firstVideoSeconds())
        #expect(far >= 8.0 && far <= 10.0, "landed at \(far) s")
        #expect(demuxer.seek(to: Int64(5.5 * Double(tb.den) / Double(tb.num)), streamIndex: video))
        let back = try #require(try firstVideoSeconds())
        #expect(back >= 4.0 && back <= 6.0, "landed at \(back) s")
    }

    @Test("credentials reach the BaseURL's origin only, the other headers reach every host (AE#1181)")
    func credentialsScopedToBaseURL() throws {
        let home = try DASHManifestFile.origin()
        let other = try DASHManifestFile.origin()
        defer { home.stop(); other.stop() }
        let file = try DASHManifestFile.write(
            DASHManifestFile.manifest(base: home.baseURL, videoURL: "\(other.baseURL)/v.mp4"))
        defer { DASHManifestFile.remove(file) }
        let headers = ["Cookie": "sid=1", "Authorization": "Bearer t", "Referer": "https://site.example.invalid/"]
        let demuxer = Demuxer()
        try demuxer.open(url: file, extraHeaders: headers)
        defer { demuxer.close() }

        let foreign = other.requests
        #expect(Set(foreign.map(\.path)) == ["/v.mp4"])
        for request in foreign {
            #expect(request.headers["cookie"] == nil)
            #expect(request.headers["authorization"] == nil)
            #expect(request.headers["referer"] == "https://site.example.invalid/")
        }
        let own = home.requests
        #expect(Set(own.map(\.path)) == ["/a1.mp4", "/a2.mp4"])
        #expect(own.allSatisfy { $0.headers["cookie"] == "sid=1" && $0.headers["authorization"] == "Bearer t" })
    }

    @Test("without an MPD-level BaseURL no host gets credentials, every host gets the rest (AE#1181)")
    func noBaseURLNoCredentials() throws {
        let origin = try DASHManifestFile.origin()
        defer { origin.stop() }
        let file = try DASHManifestFile.write(DASHManifestFile.manifest(
            base: nil, videoURL: "\(origin.baseURL)/v.mp4", audio1URL: "\(origin.baseURL)/a1.mp4",
            audio2URL: "\(origin.baseURL)/a2.mp4"))
        defer { DASHManifestFile.remove(file) }
        let demuxer = Demuxer()
        try demuxer.open(url: file, extraHeaders: ["Cookie": "sid=1", "X-Session": "s1"])
        defer { demuxer.close() }
        let requests = origin.requests
        #expect(Set(requests.map(\.path)) == ["/v.mp4", "/a1.mp4", "/a2.mp4"])
        #expect(requests.allSatisfy { $0.headers["cookie"] == nil && $0.headers["x-session"] == "s1" })
    }

    @Test("a relative BaseURL with nothing absolute above it is refused before any request (AE#1181)")
    func relativeBaseURLRefused() throws {
        let file = try DASHManifestFile.write(DASHManifestFile.manifest(base: nil))
        defer { DASHManifestFile.remove(file) }
        let opener = DASHSourceOpener(manifestURL: file, headers: [:])
        do {
            _ = try opener.open()
            Issue.record("the open succeeded")
        } catch let error as DASHSourceError {
            guard case .representationUnreachable(let why) = error else {
                Issue.record("unexpected error \(error)")
                return
            }
            #expect(why.contains("absolute http(s) BaseURL"))
        }
    }

    @Test("a file manifest is refused for the same shapes as a remote one (AE#1181)")
    func refusals() throws {
        let base = "<BaseURL>http://127.0.0.1:9/</BaseURL>"
        func mpd(_ period: String, type: String = "static") -> String {
            #"<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type=""# + type + #"">"# + base + period + "</MPD>"
        }
        let video = #"<Representation id="v" bandwidth="1"><BaseURL>v.mp4</BaseURL><SegmentBase indexRange="10-20"/></Representation>"#
        let cases: [(String, DASHSourceError)] = [
            (mpd("<Period/>", type: "dynamic"), .liveManifest),
            (mpd("<Period/><Period/>"), .periodCount(2)),
            (mpd(#"<Period><AdaptationSet mimeType="video/mp4"><SegmentTemplate media="$Number$.m4s"/>"#
                 + #"<Representation id="v" bandwidth="1"/></AdaptationSet></Period>"#),
             .noPlayableRepresentation("no video representation is playable: it is addressed by SegmentTemplate")),
            (mpd(#"<Period><AdaptationSet mimeType="video/mp4"><ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011"/>"#
                 + video + "</AdaptationSet></Period>"),
             .noPlayableRepresentation("no video representation is playable: it is encrypted (ContentProtection)")),
        ]
        for (text, expected) in cases {
            let file = try DASHManifestFile.write(text)
            defer { DASHManifestFile.remove(file) }
            #expect(throws: expected) { _ = try DASHSourceOpener(manifestURL: file, headers: [:]).open() }
        }
    }

    @Test("a file that does not parse, is no MPD, is missing or is too large fails with its typed error (AE#1181)")
    func malformedFiles() throws {
        let broken = try DASHManifestFile.write(#"<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static"><Period>"#)
        defer { DASHManifestFile.remove(broken) }
        #expect {
            _ = try DASHSourceOpener(manifestURL: broken, headers: [:]).open()
        } throws: { error in
            if case .malformedManifest? = error as? DASHSourceError { return true }
            return false
        }

        let html = try DASHManifestFile.write("<html><body>not a manifest</body></html>")
        defer { DASHManifestFile.remove(html) }
        #expect(throws: DASHSourceError.notAManifest) { _ = try DASHSourceOpener(manifestURL: html, headers: [:]).open() }

        let missing = html.deletingLastPathComponent().appendingPathComponent("missing.mpd")
        #expect {
            _ = try DASHSourceOpener(manifestURL: missing, headers: [:]).open()
        } throws: { error in
            if case .manifestUnreadable? = error as? DASHSourceError { return true }
            return false
        }

        let big = try DASHManifestFile.write("<MPD>" + String(repeating: " ", count: DASHSourceOpener.manifestByteLimit + 1024))
        defer { DASHManifestFile.remove(big) }
        #expect(throws: DASHSourceError.manifestTooLarge(DASHSourceOpener.manifestByteLimit)) {
            _ = try DASHSourceOpener(manifestURL: big, headers: [:]).open()
        }
    }

    @Test("the metadata probe reads a file manifest, with and without limits (AE#1181)")
    func probe() throws {
        let origin = try DASHManifestFile.origin()
        defer { origin.stop() }
        let file = try DASHManifestFile.write(DASHManifestFile.manifest(base: origin.baseURL))
        defer { DASHManifestFile.remove(file) }
        let plain = try AetherEngine.probe(url: file)
        #expect(plain.videoCodecName == "h264")
        #expect(abs(plain.durationSeconds - 12) < 0.5)
        let limited = try AetherEngine.probe(url: file, limits: ProbeLimits())
        #expect(limited.videoCodecName == "h264")
    }
}

@Suite("DASH manifest from a file plays", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct DASHManifestFilePlaybackTests {

    private func playAndSeek(software: Bool) async throws {
        let origin = try DASHManifestFile.origin()
        defer { origin.stop() }
        let file = try DASHManifestFile.write(
            DASHManifestFile.manifest(base: origin.baseURL, videoURL: "native-v.mp4", nativeVideo: true))
        defer { DASHManifestFile.remove(file) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        var options = LoadOptions()
        options.suppressDisplayCriteria = true
        options.preferredDecodePath = software ? .software : .automatic
        options.httpHeaders = ["Referer": "https://site.example.invalid/"]
        try await engine.load(url: file, options: options)
        #expect(engine.videoRoute == (software ? .software : .loopback))
        engine.play()
        try await waitFor { engine.isSessionReady && engine.currentTime > 0.5 }
        // Seek while paused, so the landing is read before the clock can move on. Checked after a
        // playing seek, a loaded runner sat up to 4 s between the wait and the read (12.02 s on a 12 s
        // source), and a seek that never happened passed anyway, at 8.2 s of plain playback.
        engine.pause()
        await engine.seek(to: 8)
        try await waitFor { engine.currentTime > 7 }
        #expect(abs(engine.currentTime - 8) < 1, "landed at \(engine.currentTime) s")
        engine.play()
        try await waitFor { engine.currentTime > 8.2 }
        #expect(origin.requests.allSatisfy { $0.headers["referer"] == "https://site.example.invalid/" })
    }

    @Test("a file manifest plays and seeks on the native route (AE#1181)")
    func native() async throws {
        try await playAndSeek(software: false)
    }

    @Test("a file manifest plays and seeks on the software route (AE#1181)")
    func software() async throws {
        try await playAndSeek(software: true)
    }
}
