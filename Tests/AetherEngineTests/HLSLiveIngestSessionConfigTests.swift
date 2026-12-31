import Darwin
import Foundation
import Testing
@testable import AetherEngine

/// Tune-scoped cookie continuity, isolation and connection headroom.
@Suite("Live HLS ingest shared session configuration", .timeLimit(.minutes(3)))
struct HLSLiveIngestSessionConfigTests {

    // MARK: - Loopback HLS origin

    /// Minimal HTTP/1.1 loopback origin serving a two-segment ENDLIST media playlist and valid
    /// 188-byte MPEG-TS segments (Connection: close).
    private final class LoopbackHLSOrigin: @unchecked Sendable {
        let port: UInt16
        private let listener: LoopbackListener
        private let playlistBody: Data
        private let segments: [Data]
        /// Serves `/live.m3u8` by the number of times it was asked for, from 1.
        private let livePlaylist: (@Sendable (Int) -> String)?
        private let lock = NSLock()
        private var liveRequests = 0

        init?(segments: [Data], livePlaylist: (@Sendable (Int) -> String)? = nil) {
            self.segments = segments
            self.livePlaylist = livePlaylist
            var lines = [
                "#EXTM3U",
                "#EXT-X-VERSION:3",
                "#EXT-X-TARGETDURATION:1",
                "#EXT-X-MEDIA-SEQUENCE:0",
            ]
            for index in 0..<segments.count {
                lines.append("#EXTINF:1.0,")
                lines.append("seg\(index).ts")
            }
            lines.append("#EXT-X-ENDLIST")
            self.playlistBody = Data(lines.joined(separator: "\n").utf8)

            guard let listener = LoopbackListener(backlog: 16) else { return nil }
            self.listener = listener
            self.port = listener.port
            listener.start { [weak self] conn in
                guard let self else { close(conn); return false }
                Thread.detachNewThread { [weak self] in
                    self?.serve(conn)
                }
                return true
            }
        }

        func url(_ path: String) -> URL {
            URL(string: "http://127.0.0.1:\(port)\(path)")!
        }

        func stop() {
            listener.stop()
        }

        private func serve(_ conn: Int32) {
            defer { close(conn) }
            var request = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while request.range(of: Data("\r\n\r\n".utf8)) == nil {
                let n = read(conn, &buf, buf.count)
                guard n > 0 else { return }
                request.append(contentsOf: buf[0..<n])
                if request.count > 64 * 1024 { return }
            }
            guard let head = String(data: request, encoding: .utf8),
                  let requestLine = head.components(separatedBy: "\r\n").first else { return }
            let parts = requestLine.components(separatedBy: " ")
            guard parts.count >= 2 else { return }
            let path = parts[1]

            let body: Data
            let contentType: String
            let hasCookie = head.lowercased().contains("\r\ncookie: tune=active\r\n")
            if (path == "/media.m3u8" && hasCookie) || (path.hasPrefix("/seg") && !hasCookie) {
                let refusal = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = refusal.withCString { write(conn, $0, strlen($0)) }
                return
            }
            if path == "/media.m3u8" {
                body = playlistBody
                contentType = "application/vnd.apple.mpegurl"
            } else if path == "/live.m3u8", let livePlaylist {
                let request = lock.withLock { liveRequests += 1; return liveRequests }
                body = Data(livePlaylist(request).utf8)
                contentType = "application/vnd.apple.mpegurl"
            } else if path.hasPrefix("/seg"), path.hasSuffix(".ts"),
                      let index = Int(path.dropFirst(4).dropLast(3)),
                      segments.indices.contains(index) {
                body = segments[index]
                contentType = "video/mp2t"
            } else {
                let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = notFound.withCString { write(conn, $0, strlen($0)) }
                return
            }

            let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\n"
                + (path.hasSuffix(".m3u8") ? "Set-Cookie: tune=active; Path=/\r\n" : "")
                + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            _ = header.withCString { write(conn, $0, strlen($0)) }
            body.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = write(conn, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    guard n > 0 else { return }
                    offset += n
                }
            }
        }
    }

    private static func makeTSSegment(_ index: Int) -> Data {
        var data = Data(capacity: 4 * 188)
        for packet in 0..<4 {
            var ts = [UInt8](repeating: UInt8(truncatingIfNeeded: index), count: 188)
            ts[0] = 0x47
            ts[1] = UInt8(truncatingIfNeeded: packet)
            data.append(contentsOf: ts)
        }
        return data
    }

    /// Reads from `reader` off the test's own thread until EOF or `expectedBytes`.
    private static func drain(_ reader: HLSLiveIngestReader, expectedBytes: Int) async throws -> Data {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
            var done = false
        }
        let box = Box()
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 32 * 1024)
            while true {
                let n = buf.withUnsafeMutableBufferPointer {
                    reader.read($0.baseAddress, size: Int32($0.count))
                }
                if n <= 0 { break }
                let enough = box.lock.withLock { () -> Bool in
                    box.data.append(contentsOf: buf[0..<Int(n)])
                    return box.data.count >= expectedBytes
                }
                if enough { break }
            }
            box.lock.withLock { box.done = true }
        }
        do {
            try await waitFor { box.lock.withLock { box.done } }
        } catch {
            reader.close()
            throw error
        }
        return box.lock.withLock { box.data }
    }

    // MARK: - Tests

    /// The test hook must never reach a tune that did not ask for it, and the shipped limits stay put.
    @Test("a reader built under deadlinesForTesting gets those limits, any other the shipped ones")
    func testDeadlinesStayScoped() async {
        #expect(HLSLiveIngestReader.Deadlines.shipped.request == 10)
        #expect(HLSLiveIngestReader.Deadlines.shipped.resource == 30)
        #expect(HLSLiveIngestReader.Deadlines.shipped.admissionRetry == HLSLiveIngestReader.refreshRetryBudget)
        #expect(HLSLiveIngestReader.Deadlines.shipped.slotWait == HLSLiveIngestReader.budgetSlotWaitSeconds)

        let url = URL(string: "http://127.0.0.1:9/media.m3u8")!
        let patient = HLSLiveIngestReader.Deadlines(request: 600, resource: 700, admissionRetry: 800)
        let scoped = HLSLiveIngestReader.$deadlinesForTesting.withValue(patient) {
            HLSLiveIngestReader(playlistURL: url)
        }
        defer { scoped.close() }
        #expect(scoped.session.configuration.timeoutIntervalForRequest == 600)
        #expect(scoped.session.configuration.timeoutIntervalForResource == 700)

        let plain = HLSLiveIngestReader(playlistURL: url)
        defer { plain.close() }
        #expect(plain.session.configuration.timeoutIntervalForRequest == 10)
        #expect(plain.session.configuration.timeoutIntervalForResource == 30)
    }

    /// PR #1470: 6.5 s and 1.6 s segments in turn, and the long one is listed only after three reads without
    /// it. With a limit of one, the plain count ended the ingest at the second of them.
    @Test("a short last segment does not end the feed while a long one is being written")
    func shortLastSegmentKeepsTheFeed() async throws {
        let segments = (0..<3).map(Self.makeTSSegment)
        let playlist: @Sendable (Int) -> String = { request in
            let listed = ["#EXTINF:6.5,", "seg0.ts", "#EXTINF:1.6,", "seg1.ts"]
                + (request > 4 ? ["#EXTINF:6.5,", "seg2.ts", "#EXT-X-ENDLIST"] : [])
            return (["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:7", "#EXT-X-MEDIA-SEQUENCE:0"] + listed)
                .joined(separator: "\n") + "\n"
        }
        let origin = try #require(LoopbackHLSOrigin(segments: segments, livePlaylist: playlist))
        defer { origin.stop() }
        let reader = HLSLiveIngestReader.$deadlinesForTesting.withValue(.init(stalledRefreshes: 1)) {
            HLSLiveIngestReader(playlistURL: origin.url("/live.m3u8"))
        }
        defer { reader.close() }
        let received = try await Self.drain(reader, expectedBytes: segments.reduce(0) { $0 + $1.count })
        #expect(received == segments.reduce(Data(), +))
        #expect(reader.terminalError == nil)
    }

    /// 2 s segments that come three at a time: the list is read every second, and stands still for three reads.
    @Test("segments listed several at a time do not end the feed between two batches")
    func batchesKeepTheFeed() async throws {
        let segments = (0..<6).map(Self.makeTSSegment)
        let playlist: @Sendable (Int) -> String = { request in
            let listed = (0..<(request > 4 ? 6 : 3)).flatMap { ["#EXTINF:2.0,", "seg\($0).ts"] }
            return (["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:2", "#EXT-X-MEDIA-SEQUENCE:0"] + listed
                + (request > 4 ? ["#EXT-X-ENDLIST"] : [])).joined(separator: "\n") + "\n"
        }
        let origin = try #require(LoopbackHLSOrigin(segments: segments, livePlaylist: playlist))
        defer { origin.stop() }
        let reader = HLSLiveIngestReader.$deadlinesForTesting.withValue(.init(stalledRefreshes: 1)) {
            HLSLiveIngestReader(playlistURL: origin.url("/live.m3u8"))
        }
        defer { reader.close() }
        let received = try await Self.drain(reader, expectedBytes: segments.reduce(0) { $0 + $1.count })
        #expect(received == segments.reduce(Data(), +))
        #expect(reader.terminalError == nil)
    }

    @Test("makeSharedSessionConfiguration sets connection headroom, cache policy, and timeouts")
    func sharedSessionConfigurationMatchesContract() {
        let config = HLSLiveIngestReader.makeSharedSessionConfiguration()
        #expect(config.httpMaximumConnectionsPerHost == HLSLiveIngestReader.sharedSessionConnectionsPerHost)
        #expect(config.httpMaximumConnectionsPerHost >= 32)
        #expect(config.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        #expect(config.urlCache == nil)
        #expect(config.httpCookieStorage != nil)
        #expect(config.httpShouldSetCookies)
        #expect(config.urlCredentialStorage == nil)
        #expect(config.timeoutIntervalForRequest == 10)
        #expect(config.timeoutIntervalForResource == 30)

        let reader = HLSLiveIngestReader(playlistURL: URL(string: "http://127.0.0.1:9/media.m3u8")!)
        defer { reader.close() }
        let liveConfig = reader.session.configuration
        #expect(liveConfig.httpMaximumConnectionsPerHost == HLSLiveIngestReader.sharedSessionConnectionsPerHost)
        #expect(liveConfig.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        #expect(liveConfig.urlCache == nil)
        #expect(liveConfig.httpCookieStorage != nil)
        #expect(liveConfig.httpShouldSetCookies)
        #expect(liveConfig.urlCredentialStorage == nil)
        #expect(liveConfig.timeoutIntervalForRequest == 10)
        #expect(liveConfig.timeoutIntervalForResource == 30)
    }

    @Test("tunes retain playlist cookies for segments without sending them on another tune")
    func closingOneReaderLeavesSharedSessionUsable() async throws {
        let segments = [Self.makeTSSegment(1), Self.makeTSSegment(2)]
        let expected = segments.reduce(Data(), +)
        let origin = try #require(LoopbackHLSOrigin(segments: segments))
        defer { origin.stop() }

        let playlistURL = origin.url("/media.m3u8")
        let first = HLSLiveIngestReader(playlistURL: playlistURL)
        let concurrent = HLSLiveIngestReader(playlistURL: playlistURL)
        defer {
            first.close()
            concurrent.close()
        }

        #expect(first.session !== concurrent.session)
        let fresh = try #require(first.makeFreshMainReader())
        defer { fresh.close() }
        #expect(fresh.session === first.session)

        let firstData = try await Self.drain(first, expectedBytes: expected.count)
        #expect(firstData == expected)
        #expect(first.terminalError == nil)

        // Closing the first reader must not invalidate the shared URLSession.
        first.close()

        let concurrentData = try await Self.drain(concurrent, expectedBytes: expected.count)
        #expect(concurrentData == expected)
        #expect(concurrent.terminalError == nil)

        let subsequent = HLSLiveIngestReader(playlistURL: playlistURL)
        defer { subsequent.close() }
        #expect(subsequent.session !== first.session)

        let subsequentData = try await Self.drain(subsequent, expectedBytes: expected.count)
        #expect(subsequentData == expected)
        #expect(subsequent.terminalError == nil)
    }

    @Test("shared session configuration allows more than six concurrent HTTP/1.1 requests to one host")
    func sharedSessionAllowsMoreThanSixConcurrentRequestsPerHost() async throws {
        let origin = try #require(HeldHTTPOrigin())
        defer {
            origin.release()
            origin.stop()
        }

        let session = URLSession(configuration: HLSLiveIngestReader.makeSharedSessionConfiguration())
        defer { session.invalidateAndCancel() }

        let targetConcurrency = 10
        var tasks: [URLSessionDataTask] = []
        tasks.reserveCapacity(targetConcurrency)
        defer {
            for task in tasks { task.cancel() }
        }

        for index in 0..<targetConcurrency {
            let task = session.dataTask(with: origin.url("/slot-\(index)")) { _, _, _ in }
            tasks.append(task)
            task.resume()
        }

        try await waitFor { origin.connectionCount >= targetConcurrency }
        #expect(origin.connectionCount == targetConcurrency)
    }

    @Test("caller-supplied Cookie header merges with per-tune Set-Cookie jar instead of suppressing it")
    func callerCookieHeaderMergesWithPerTuneSetCookieJar() async throws {
        let seg0 = Self.makeTSSegment(1)
        let seg1 = Self.makeTSSegment(2)
        let expected = seg0 + seg1

        final class MergingCookieOrigin: @unchecked Sendable {
            let port: UInt16
            private let listener: LoopbackListener
            private let seg0: Data
            private let seg1: Data

            init?(seg0: Data, seg1: Data) {
                self.seg0 = seg0
                self.seg1 = seg1
                guard let listener = LoopbackListener(backlog: 16) else { return nil }
                self.listener = listener
                self.port = listener.port
                listener.start { [weak self] fd in
                    guard let self else { close(fd); return false }
                    Thread.detachNewThread { [weak self] in self?.serve(fd) }
                    return true
                }
            }

            func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
            func stop() { listener.stop() }

            private func serve(_ fd: Int32) {
                defer { close(fd) }
                var req = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while req.range(of: Data("\r\n\r\n".utf8)) == nil {
                    let n = read(fd, &buf, buf.count)
                    guard n > 0 else { return }
                    req.append(contentsOf: buf[0..<n])
                }
                guard let head = String(data: req, encoding: .utf8),
                      let first = head.components(separatedBy: "\r\n").first else { return }
                let path = first.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let cookieLine = head.components(separatedBy: "\r\n")
                    .first { $0.lowercased().hasPrefix("cookie:") } ?? ""

                if path == "/start.m3u8" {
                    guard cookieLine.contains("portal_auth=v1"),
                          cookieLine.contains("caller_only=1") else {
                        let r = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        _ = r.withCString { write(fd, $0, strlen($0)) }
                        return
                    }
                    let redirect = "HTTP/1.1 302 Found\r\n"
                        + "Location: /media.m3u8\r\n"
                        + "Set-Cookie: hop_cookie=1; Path=/\r\n"
                        + "Content-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = redirect.withCString { write(fd, $0, strlen($0)) }
                    return
                }

                if path == "/media.m3u8" {
                    // Redirected request must merge Set-Cookie hop_cookie=1 from the 302 with caller cookies.
                    guard cookieLine.contains("portal_auth=v1"),
                          cookieLine.contains("caller_only=1"),
                          cookieLine.contains("hop_cookie=1") else {
                        let r = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        _ = r.withCString { write(fd, $0, strlen($0)) }
                        return
                    }
                    let playlist = """
                    #EXTM3U
                    #EXT-X-VERSION:3
                    #EXT-X-TARGETDURATION:1
                    #EXT-X-MEDIA-SEQUENCE:0
                    #EXTINF:1.0,
                    seg0.ts
                    #EXTINF:1.0,
                    seg1.ts
                    #EXT-X-ENDLIST
                    """
                    let body = Data(playlist.utf8)
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\n"
                        + "Set-Cookie: tune=active; Path=/\r\n"
                        + "Set-Cookie: portal_auth=v2; Path=/\r\n"
                        + "Set-Cookie: extra=preserved_check; Path=/other\r\n"
                        + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    _ = resp.withCString { write(fd, $0, strlen($0)) }
                    _ = body.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
                    return
                }

                // Segments require static caller_only=1, 302 hop_cookie=1, rotated portal_auth=v2, AND Set-Cookie tune=active.
                guard cookieLine.contains("caller_only=1"),
                      cookieLine.contains("hop_cookie=1"),
                      cookieLine.contains("portal_auth=v2"),
                      !cookieLine.contains("portal_auth=v1"),
                      cookieLine.contains("tune=active") else {
                    let r = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = r.withCString { write(fd, $0, strlen($0)) }
                    return
                }
                let body = path == "/seg0.ts" ? seg0 : seg1
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                _ = resp.withCString { write(fd, $0, strlen($0)) }
                _ = body.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
            }
        }

        let origin = try #require(MergingCookieOrigin(seg0: seg0, seg1: seg1))
        defer { origin.stop() }

        let reader = HLSLiveIngestReader(
            playlistURL: origin.url("/start.m3u8"),
            httpHeaders: ["Cookie": "portal_auth=v1; caller_only=1"]
        )
        defer { reader.close() }

        let drained = try await Self.drain(reader, expectedBytes: expected.count)
        #expect(drained == expected)
        #expect(reader.terminalError == nil)
    }

    @Test("invalidateTransport closes pooled keep-alive sockets even while reader remains strongly referenced")
    func invalidateTransportClosesPooledSocketsWhileReaderRetained() async throws {
        let seg0 = Self.makeTSSegment(1)
        final class KeepAliveOrigin: @unchecked Sendable {
            let port: UInt16
            private let listener: LoopbackListener
            private let seg0: Data
            private let lock = NSLock()
            private var openConnections = 0
            private var activeFDs: Set<Int32> = []
            private var stopped = false

            var activeConnectionCount: Int { lock.withLock { openConnections } }

            init?(seg0: Data) {
                self.seg0 = seg0
                guard let listener = LoopbackListener(backlog: 16) else { return nil }
                self.listener = listener
                self.port = listener.port
                listener.start { [weak self] fd in
                    guard let self else { close(fd); return false }
                    Thread.detachNewThread { [weak self] in self?.serve(fd) }
                    return true
                }
            }

            func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
            func stop() {
                let fds = lock.withLock { () -> [Int32] in
                    stopped = true
                    return Array(activeFDs)
                }
                for fd in fds { _ = shutdown(fd, SHUT_RDWR) }
                listener.stop()
            }

            private func serve(_ fd: Int32) {
                lock.withLock {
                    openConnections += 1
                    activeFDs.insert(fd)
                }
                defer {
                    close(fd)
                    lock.withLock {
                        activeFDs.remove(fd)
                        openConnections -= 1
                    }
                }
                var buf = [UInt8](repeating: 0, count: 4096)
                while !lock.withLock({ stopped }) {
                    var req = Data()
                    while req.range(of: Data("\r\n\r\n".utf8)) == nil {
                        let n = read(fd, &buf, buf.count)
                        if n < 0 && errno == EINTR { continue }
                        if n <= 0 { return }
                        req.append(contentsOf: buf[0..<n])
                    }
                    guard let head = String(data: req, encoding: .utf8),
                          let first = head.components(separatedBy: "\r\n").first else { return }
                    let path = first.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                    let body: Data
                    let ct: String
                    if path == "/media.m3u8" {
                        body = Data("""
                        #EXTM3U
                        #EXT-X-VERSION:3
                        #EXT-X-TARGETDURATION:1
                        #EXT-X-MEDIA-SEQUENCE:0
                        #EXTINF:1.0,
                        seg0.ts
                        #EXT-X-ENDLIST
                        """.utf8)
                        ct = "application/vnd.apple.mpegurl"
                    } else {
                        body = seg0
                        ct = "video/mp2t"
                    }
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: \(ct)\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\nKeep-Alive: timeout=60, max=100\r\n\r\n"
                    _ = resp.withCString { write(fd, $0, strlen($0)) }
                    _ = body.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
                }
            }
        }

        let origin = try #require(KeepAliveOrigin(seg0: seg0))
        defer { origin.stop() }

        let retainedReader = HLSLiveIngestReader(playlistURL: origin.url("/media.m3u8"))
        defer { retainedReader.invalidateTransport() }

        let drained = try await Self.drain(retainedReader, expectedBytes: seg0.count)
        #expect(drained == seg0)
        #expect(!retainedReader.isTransportInvalidated)

        // Plain close() (used by in-session live reopen) keeps TuneTransport valid for makeFreshMainReader().
        retainedReader.close()
        #expect(!retainedReader.isTransportInvalidated)
        let reopenedReader = try #require(retainedReader.makeFreshMainReader())
        defer { reopenedReader.invalidateTransport() }
        #expect(reopenedReader.session === retainedReader.session)
        let reopenedDrained = try await Self.drain(reopenedReader, expectedBytes: seg0.count)
        #expect(reopenedDrained == seg0)

        // Explicit invalidateTransport() while strong references to retainedReader/reopenedReader stay alive
        // must invalidate the shared URLSession, close any open sockets, and isolate any subsequent fresh reader.
        retainedReader.invalidateTransport()
        #expect(retainedReader.isTransportInvalidated)
        #expect(reopenedReader.isTransportInvalidated)
        try await waitFor { origin.activeConnectionCount == 0 }
        #expect(origin.activeConnectionCount == 0)

        let freshAfterInvalidate = try #require(retainedReader.makeFreshMainReader())
        defer { freshAfterInvalidate.invalidateTransport() }
        #expect(freshAfterInvalidate.session !== retainedReader.session)
        #expect(!freshAfterInvalidate.isTransportInvalidated)
    }

    // MARK: - Per-tune isolation and engine lifecycle cleanup

    @Test("HLSLiveIngestReader isolates ephemeral URLSessions across tunes")
    func liveIngestReadersIsolateEphemeralSessions() throws {
        let urlA = try #require(URL(string: "http://127.0.0.1:9/channelA.m3u8"))
        let urlB = try #require(URL(string: "http://127.0.0.1:9/channelB.m3u8"))
        let readerA = HLSLiveIngestReader(playlistURL: urlA)
        let readerB = HLSLiveIngestReader(playlistURL: urlB)

        #expect(readerA.session !== readerB.session)
        #expect(readerA.session.configuration.urlCache == nil)
        #expect(readerA.session.configuration.httpCookieStorage != nil)
        #expect(readerA.session.configuration.httpShouldSetCookies)
        #expect(readerA.session.configuration.urlCredentialStorage == nil)

        // Closing one reader must not invalidate another tune's session.
        readerA.invalidateTransport()
        let task = readerB.session.dataTask(with: urlB)
        task.cancel()
        readerB.invalidateTransport()
        #expect(task.state == .canceling || task.state == .completed)
    }

    private static var demuxedLiveMasterPlaylist: Data {
        Data("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,AUTOSELECT=YES,URI="audio.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
        video.m3u8
        """.utf8)
    }

    private static var demuxedLiveVideoPlaylist: Data {
        Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:6.0,
        v1.ts
        #EXTINF:6.0,
        v2.ts
        """.utf8)
    }

    private static var demuxedLiveAudioPlaylist: Data {
        Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:6.0,
        a1.ts
        #EXTINF:6.0,
        a2.ts
        """.utf8)
    }

    @Test("failed load with host-supplied HLSLiveIngestReader closes main and companion readers and invalidates transport")
    @MainActor
    func failedLoadWithHostSuppliedLiveIngestClosesMainAndCompanion() async throws {
        let videoSeg = TinyTransportStreamFixture.data
        let audioSeg = try LongGOPTransportStreamFixture.data()
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/master.m3u8", Self.demuxedLiveMasterPlaylist, contentType: "application/vnd.apple.mpegurl")
        origin.serve("/video.m3u8", Self.demuxedLiveVideoPlaylist, contentType: "application/vnd.apple.mpegurl")
        origin.serve("/audio.m3u8", Self.demuxedLiveAudioPlaylist, contentType: "application/vnd.apple.mpegurl")
        origin.serve("/v1.ts", videoSeg, contentType: "video/mp2t")
        origin.serve("/v2.ts", videoSeg, contentType: "video/mp2t")
        origin.serve("/a1.ts", audioSeg, contentType: "video/mp2t")
        origin.serve("/a2.ts", audioSeg, contentType: "video/mp2t")

        let engine = try AetherEngine()
        defer { engine.stop() }
        let masterURL = try #require(URL(string: "\(origin.baseURL)/master.m3u8"))
        let reader = HLSLiveIngestReader(playlistURL: masterURL)
        defer { reader.invalidateTransport() }
        #expect(!reader.followsSessionHeaders)

        let options = LoadOptions(
            suppressDisplayCriteria: true,
            isLive: true,
            autoplay: false,
            preferredDecodePath: .software
        )
        await #expect(throws: HLSIngestError.demuxedAudioNotSupported) {
            _ = try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
        }
        #expect(reader.isIngestClosed)
        #expect(reader.isTransportInvalidated)
        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
        #expect(companion.isIngestClosed)
        #expect(companion.isTransportInvalidated)
    }

    // Its one-segment playlist never grows. On a loaded one-thread runner the load outlasted the
    // shipped stall rule, and the reader had ended as ingestStalled before the release it watches.
    @Test("background pipeline release closes live ingest readers, invalidates transport, and preserves customSourceNotSeekable refusal",
          .patientPlaylistStall)
    @MainActor
    func backgroundReleaseClosesLiveIngestAndKeepsReloadRefusal() async throws {
        let seg = try LongGOPTransportStreamFixture.data()
        let videoPlaylist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:32
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:32.0,
        v1.ts
        """.utf8)
        let audioPlaylist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:32
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:32.0,
        a1.ts
        """.utf8)
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/master.m3u8", Self.demuxedLiveMasterPlaylist, contentType: "application/vnd.apple.mpegurl")
        origin.serve("/video.m3u8", videoPlaylist, contentType: "application/vnd.apple.mpegurl")
        origin.serve("/audio.m3u8", audioPlaylist, contentType: "application/vnd.apple.mpegurl")
        origin.serve("/v1.ts", seg, contentType: "video/mp2t")
        origin.serve("/a1.ts", seg, contentType: "video/mp2t")

        let engine = try AetherEngine()
        defer { engine.stop() }
        let masterURL = try #require(URL(string: "\(origin.baseURL)/master.m3u8"))
        let reader = HLSLiveIngestReader(playlistURL: masterURL)
        defer { reader.invalidateTransport() }

        let options = LoadOptions(
            suppressDisplayCriteria: true,
            isLive: true,
            liveStartupSingleSegmentMinimumSeconds: 0.5,
            autoplay: false
        )
        _ = try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
        #expect(engine.playbackBackend == .native)
        #expect(!reader.isIngestClosed)
        #expect(!companion.isIngestClosed)

        engine.releaseVideoPipelineForBackground()
        #expect(reader.isIngestClosed)
        #expect(reader.isTransportInvalidated)
        #expect(companion.isIngestClosed)
        #expect(companion.isTransportInvalidated)
        #expect(engine.state == .paused)

        let thrown = await #expect(throws: AetherEngineError.self) {
            try await engine.reloadAtCurrentPosition()
        }
        guard case .sessionNotReloadable(let refusal) = thrown else {
            Issue.record("expected sessionNotReloadable(.customSourceNotSeekable), got \(String(describing: thrown))")
            return
        }
        #expect(refusal == .customSourceNotSeekable)
    }

    @Test("Shared process-wide EngineTLS delegate isolates explicit caller Cookies across accounts while preserving same-origin 302 Authorization")
    func sharedDelegateIsolatesAccountCookiesAndPreservesSameOriginAuthOn302() async throws {
        final class AccountRedirectOrigin: @unchecked Sendable {
            let port: UInt16
            private let listener: LoopbackListener
            private let lock = NSLock()
            private(set) var userBMediaCookie: String?
            private(set) var userBMediaAuth: String?

            init?() {
                guard let listener = LoopbackListener(backlog: 16) else { return nil }
                self.listener = listener
                self.port = listener.port
                listener.start { [weak self] fd in
                    guard let self else { close(fd); return false }
                    Thread.detachNewThread { [weak self] in self?.serve(fd) }
                    return true
                }
            }

            func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
            func stop() { listener.stop() }

            private func serve(_ fd: Int32) {
                defer { close(fd) }
                var req = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while req.range(of: Data("\r\n\r\n".utf8)) == nil {
                    let n = read(fd, &buf, buf.count)
                    guard n > 0 else { return }
                    req.append(contentsOf: buf[0..<n])
                }
                guard let head = String(data: req, encoding: .utf8),
                      let first = head.components(separatedBy: "\r\n").first else { return }
                let path = first.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let lines = head.components(separatedBy: "\r\n")
                let cookie = lines.first { $0.lowercased().hasPrefix("cookie:") }?
                    .split(separator: ":", maxSplits: 1).dropFirst().first?
                    .trimmingCharacters(in: .whitespaces)
                let auth = lines.first { $0.lowercased().hasPrefix("authorization:") }?
                    .split(separator: ":", maxSplits: 1).dropFirst().first?
                    .trimmingCharacters(in: .whitespaces)

                switch path {
                case "/userA/start.m3u8":
                    let body = Data("#EXTM3U\n".utf8)
                    let resp = "HTTP/1.1 200 OK\r\nSet-Cookie: session=ACCOUNT_A_JAR; Path=/\r\n"
                        + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    _ = resp.withCString { write(fd, $0, strlen($0)) }
                    _ = body.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
                case "/userB/start.m3u8":
                    let resp = "HTTP/1.1 302 Found\r\nLocation: /userB/media.m3u8\r\n"
                        + "Content-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = resp.withCString { write(fd, $0, strlen($0)) }
                default:
                    lock.withLock {
                        userBMediaCookie = cookie
                        userBMediaAuth = auth
                    }
                    let body = Data("#EXTM3U\n".utf8)
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    _ = resp.withCString { write(fd, $0, strlen($0)) }
                    _ = body.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
                }
            }
        }

        let origin = try #require(AccountRedirectOrigin())
        defer { origin.stop() }

        let sharedConfig = URLSessionConfiguration.ephemeral
        let sharedSession = URLSession(configuration: sharedConfig, delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
        defer { sharedSession.invalidateAndCancel() }

        var reqA = URLRequest(url: origin.url("/userA/start.m3u8"))
        reqA.setValue("session=ACCOUNT_A", forHTTPHeaderField: "Cookie")
        _ = try await BoundedPlaylistFetch.data(for: reqA, session: sharedSession, limit: 4096)

        var reqB = URLRequest(url: origin.url("/userB/start.m3u8"))
        reqB.setValue("session=ACCOUNT_B", forHTTPHeaderField: "Cookie")
        reqB.setValue("Bearer token-B", forHTTPHeaderField: "Authorization")
        _ = try await BoundedPlaylistFetch.data(for: reqB, session: sharedSession, limit: 4096)

        #expect(origin.userBMediaCookie == "session=ACCOUNT_B",
                "shared EngineTLS delegate overwrote Account B's Cookie: \(String(describing: origin.userBMediaCookie))")
        #expect(origin.userBMediaAuth == "Bearer token-B",
                "same-origin 302 stripped Authorization: \(String(describing: origin.userBMediaAuth))")
    }

    @Test("Cross-port CDN receives zero portal Set-Cookie headers while same-origin 302 preserves Authorization and merged Cookies")
    func crossPortCDNReceivesZeroPortalCookiesAndSameOrigin302KeepsAuth() async throws {
        let seg0 = Self.makeTSSegment(11)

        final class StrictCDNOrigin: @unchecked Sendable {
            let port: UInt16
            private let listener: LoopbackListener
            private let seg0: Data
            private let lock = NSLock()
            private(set) var leakedCookies: [String] = []

            init?(seg0: Data) {
                self.seg0 = seg0
                guard let listener = LoopbackListener(backlog: 16) else { return nil }
                self.listener = listener
                self.port = listener.port
                listener.start { [weak self] fd in
                    guard let self else { close(fd); return false }
                    Thread.detachNewThread { [weak self] in self?.serve(fd) }
                    return true
                }
            }

            func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
            func stop() { listener.stop() }

            private func serve(_ fd: Int32) {
                defer { close(fd) }
                var req = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while req.range(of: Data("\r\n\r\n".utf8)) == nil {
                    let n = read(fd, &buf, buf.count)
                    guard n > 0 else { return }
                    req.append(contentsOf: buf[0..<n])
                }
                guard let head = String(data: req, encoding: .utf8) else { return }
                if let cookieLine = head.components(separatedBy: "\r\n")
                    .first(where: { $0.lowercased().hasPrefix("cookie:") }) {
                    lock.withLock { leakedCookies.append(cookieLine) }
                    let r = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = r.withCString { write(fd, $0, strlen($0)) }
                    return
                }
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: \(seg0.count)\r\nConnection: close\r\n\r\n"
                _ = resp.withCString { write(fd, $0, strlen($0)) }
                _ = seg0.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
            }
        }

        final class StrictPortalOrigin: @unchecked Sendable {
            let port: UInt16
            private let listener: LoopbackListener
            private let segURL: String

            init?(segURL: String) {
                self.segURL = segURL
                guard let listener = LoopbackListener(backlog: 16) else { return nil }
                self.listener = listener
                self.port = listener.port
                listener.start { [weak self] fd in
                    guard let self else { close(fd); return false }
                    Thread.detachNewThread { [weak self] in self?.serve(fd) }
                    return true
                }
            }

            func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
            func stop() { listener.stop() }

            private func serve(_ fd: Int32) {
                defer { close(fd) }
                var req = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while req.range(of: Data("\r\n\r\n".utf8)) == nil {
                    let n = read(fd, &buf, buf.count)
                    guard n > 0 else { return }
                    req.append(contentsOf: buf[0..<n])
                }
                guard let head = String(data: req, encoding: .utf8),
                      let first = head.components(separatedBy: "\r\n").first else { return }
                let path = first.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let lines = head.components(separatedBy: "\r\n")
                let authLine = lines.first { $0.lowercased().hasPrefix("authorization:") } ?? ""
                let cookieLine = lines.first { $0.lowercased().hasPrefix("cookie:") } ?? ""

                if path == "/start.m3u8" {
                    let redirect = "HTTP/1.1 302 Found\r\nLocation: /media.m3u8\r\n"
                        + "Set-Cookie: hop_auth=ok; Path=/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = redirect.withCString { write(fd, $0, strlen($0)) }
                    return
                }
                guard authLine.contains("Bearer secret-tok"),
                      cookieLine.contains("device_id=tv1"),
                      cookieLine.contains("hop_auth=ok") else {
                    let r = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = r.withCString { write(fd, $0, strlen($0)) }
                    return
                }
                let playlist = """
                #EXTM3U
                #EXT-X-VERSION:3
                #EXT-X-TARGETDURATION:1
                #EXT-X-MEDIA-SEQUENCE:0
                #EXTINF:1.0,
                \(segURL)
                #EXT-X-ENDLIST
                """
                let body = Data(playlist.utf8)
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\n"
                    + "Set-Cookie: session_tok=rotated; Path=/\r\n"
                    + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                _ = resp.withCString { write(fd, $0, strlen($0)) }
                _ = body.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
            }
        }

        let cdn = try #require(StrictCDNOrigin(seg0: seg0))
        defer { cdn.stop() }
        let portal = try #require(StrictPortalOrigin(segURL: cdn.url("/seg0.ts").absoluteString))
        defer { portal.stop() }

        let reader = HLSLiveIngestReader(
            playlistURL: portal.url("/start.m3u8"),
            httpHeaders: [
                "Authorization": "Bearer secret-tok",
                "Cookie": "device_id=tv1; session_tok=old",
            ]
        )
        defer { reader.invalidateTransport() }

        let drained = try await Self.drain(reader, expectedBytes: seg0.count)
        #expect(drained == seg0)
        #expect(cdn.leakedCookies.isEmpty, "portal Set-Cookie leaked to cross-port CDN: \(cdn.leakedCookies)")
    }
}
