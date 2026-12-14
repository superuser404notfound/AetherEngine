import CommonCrypto
import Foundation
import os
import Testing
@testable import AetherEngine

/// Regression coverage for live HLS ingest startup optimizations:
/// - Eagerly starting the demuxed companion audio reader at master resolution (skipped on
///   single-request origins so video keeps the sole slot).
/// - Overlapping AES-128 key fetch with segment download, deduplicating concurrent misses for the
///   same key URI, keeping failed key fetches uncached, and preserving 404 segment skip semantics.
///
/// The tests hold requests at gated origins and look at what the reader did meanwhile, so the
/// reader's real-time limits must not run out first. Shipped, a held request with no bytes ends
/// after 10 s and frees its slot, and a CI runner left a test unscheduled for longer than that. Main
/// was red from PR #1147 on with an "overlap" that was the slot of a timed-out request. The suite
/// runs with limits past its time limit (`.patientLiveIngest`), and off the cooperative pool so a
/// starved pool does not add to the delay. A real hang is then reported by the time limit.
@Suite("Live HLS ingest startup optimizations", .timeLimit(.minutes(3)), .offCooperativePool, .patientLiveIngest)
struct HLSLiveIngestStartupOptimizationTests {

    private static func joinPrefix() -> Data {
        var bytes = makeTSSegment(tag: 0x10, packets: 24)
        // PAT program 1 points at PID 0x100. The following packet carries that PMT.
        bytes.replaceSubrange(0..<17, with: [0x47, 0x40, 0, 0x10, 0, 0, 0xb0, 13, 0, 1, 0xc1, 0, 0, 0, 1, 0xe1, 0])
        bytes.replaceSubrange(188..<194, with: [0x47, 0x41, 0, 0x10, 0, 2])
        return bytes
    }

    @Test("A progressive join needs sync and the PMT named by the PAT")
    func progressiveProbe() {
        var prefix = Self.joinPrefix()
        #expect(HLSLiveIngestReader.passesProgressiveTSProbe(prefix))
        prefix[190] = 1
        #expect(!HLSLiveIngestReader.passesProgressiveTSProbe(prefix))
        prefix[190] = 0
        prefix[376] = 0
        #expect(!HLSLiveIngestReader.passesProgressiveTSProbe(prefix))
    }

    @Test("A truncated join segment resumes by Range without duplicating delivered packets")
    func partialJoinResumesWithRange() async throws {
        let prefix = Self.joinPrefix()
        let tail = Self.makeTSSegment(tag: 0x20, packets: 8)
        let fullV1 = prefix + tail
        let v2 = Self.makeTSSegment(tag: 0x30, packets: 8)
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/video.m3u8": .init(status: 200, body: Self.twoSegmentVideoPlaylist),
                "/v2.ts": .init(status: 200, body: v2)
            ],
            queuedRoutes: [
                "/v1.ts": [
                    .init(status: 200, body: prefix, truncateAfterBody: true, declaredLength: fullV1.count),
                    .init(
                        status: 206,
                        body: tail,
                        contentRange: "bytes \(prefix.count)-\(fullV1.count - 1)/\(fullV1.count)"
                    )
                ]
            ],
            hold: ["/v1.ts.end"]
        ))
        defer { origin.stop() }
        let reader = HLSLiveIngestReader(playlistURL: origin.url("/video.m3u8"))
        defer { reader.invalidateTransport() }
        let drain = AsyncDrain(reader)
        try await waitFor { drain.data.count >= prefix.count || drain.isDone }
        try #require(drain.data == prefix)
        origin.release("/v1.ts.end")
        try await waitFor { drain.isDone }
        #expect(reader.terminalFailure == nil)
        #expect(drain.data == fullV1 + v2)
        #expect(origin.hitCount(for: "/v1.ts") == 2)
        #expect(origin.rangeHeaders(for: "/v1.ts") == [nil, "bytes=\(prefix.count)-"])
    }

    @Test("A truncated join segment fails terminally when the retry origin ignores Range")
    func partialJoinFallsBackWhenRangeIgnored() async throws {
        let prefix = Self.joinPrefix()
        let tail = Self.makeTSSegment(tag: 0x20, packets: 8)
        let fullV1 = prefix + tail
        let v2 = Self.makeTSSegment(tag: 0x30, packets: 8)
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/video.m3u8": .init(status: 200, body: Self.twoSegmentVideoPlaylist),
                "/v2.ts": .init(status: 200, body: v2)
            ],
            queuedRoutes: [
                "/v1.ts": [
                    .init(status: 200, body: prefix, truncateAfterBody: true, declaredLength: fullV1.count),
                    .init(status: 200, body: fullV1)
                ]
            ],
            hold: ["/v1.ts.end"]
        ))
        defer { origin.stop() }
        let reader = HLSLiveIngestReader(playlistURL: origin.url("/video.m3u8"))
        defer { reader.invalidateTransport() }
        let drain = AsyncDrain(reader)
        try await waitFor { drain.data.count >= prefix.count || drain.isDone }
        try #require(drain.data == prefix)
        origin.release("/v1.ts.end")
        try await waitFor { drain.isDone }
        #expect(reader.terminalFailure != nil)
        #expect(drain.data == prefix)
        #expect(origin.hitCount(for: "/v1.ts") == 2)
        #expect(origin.rangeHeaders(for: "/v1.ts") == [nil, "bytes=\(prefix.count)-"])
    }

    // MARK: - Loopback origin

    /// HTTP/1.1 loopback origin with mutable routes, request counters, and per-path response gates.
    /// Hits are recorded before parking on a held path so tests can observe in-flight overlap
    /// deterministically with `waitFor`.
    private final class GatedHLSOrigin: @unchecked Sendable {
        struct Route {
            var status: Int
            var body: Data
            var truncateAfterBody = false
            var declaredLength: Int? = nil
            var contentRange: String? = nil
        }

        let port: UInt16
        private let listener: LoopbackListener
        private let condition = NSCondition()
        private var routes: [String: Route]
        private var queuedRoutes: [String: [Route]]
        private var held: Set<String>
        private var hits: [String: Int] = [:]
        private var ranges: [String: [String?]] = [:]
        private var stopped = false

        init?(routes: [String: Route], queuedRoutes: [String: [Route]] = [:], hold: Set<String> = []) {
            self.routes = routes
            self.queuedRoutes = queuedRoutes
            self.held = hold
            guard let listener = LoopbackListener(backlog: 32) else { return nil }
            self.listener = listener
            port = listener.port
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

        func hitCount(for path: String) -> Int {
            condition.lock()
            defer { condition.unlock() }
            return hits[path] ?? 0
        }

        func rangeHeaders(for path: String) -> [String?] {
            condition.lock()
            defer { condition.unlock() }
            return ranges[path] ?? []
        }

        func isHeld(_ path: String) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            return held.contains(path)
        }

        func setRoute(_ path: String, status: Int, body: Data = Data()) {
            condition.lock()
            routes[path] = Route(status: status, body: body)
            condition.unlock()
        }

        func release(_ path: String) {
            condition.lock()
            held.remove(path)
            condition.broadcast()
            condition.unlock()
        }

        func releaseAll() {
            condition.lock()
            held.removeAll()
            condition.broadcast()
            condition.unlock()
        }

        func stop() {
            condition.lock()
            stopped = true
            held.removeAll()
            condition.broadcast()
            condition.unlock()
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
            guard let head = String(data: request, encoding: .utf8) else { return }
            let lines = head.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { return }
            let parts = requestLine.components(separatedBy: " ")
            guard parts.count >= 2 else { return }
            let path = parts[1]
            var rangeHeader: String?
            for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
                rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                break
            }

            condition.lock()
            hits[path, default: 0] += 1
            ranges[path, default: []].append(rangeHeader)
            while held.contains(path), !stopped {
                condition.wait()
            }
            let isStopped = stopped
            let route: Route?
            if var queue = queuedRoutes[path], !queue.isEmpty {
                route = queue.removeFirst()
                queuedRoutes[path] = queue.isEmpty ? nil : queue
            } else {
                route = routes[path]
            }
            condition.unlock()

            guard !isStopped else { return }

            let status = route?.status ?? 404
            let body = route?.body ?? Data()
            let reason = status == 200 ? "OK" : (status == 206 ? "Partial Content" : (status == 404 ? "Not Found" : "Error"))
            let truncate = route?.truncateAfterBody == true
            let declaredLength = route?.declaredLength ?? (body.count + (truncate ? 188 : 0))
            let contentRangeLine = route?.contentRange.map { "Content-Range: \($0)\r\n" } ?? ""
            let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: \(declaredLength)\r\n\(contentRangeLine)Connection: close\r\n\r\n"
            _ = header.withCString { write(conn, $0, strlen($0)) }
            body.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = write(conn, base.advanced(by: offset), raw.count - offset)
                    guard n > 0 else { return }
                    offset += n
                }
            }
            if truncate {
                // Let the test observe bytes at the consumer before closing the short response.
                condition.lock()
                while held.contains(path + ".end"), !stopped { condition.wait() }
                condition.unlock()
            }
        }
    }

    // MARK: - Helpers

    /// Drains an `IOReader` to EOF (or `expectedBytes` if provided) on a detached thread so blocking
    /// FIFO reads never run on the cooperative pool.
    private final class AsyncDrain: @unchecked Sendable {
        private let lock = NSLock()
        private var _data = Data()
        private var _done = false

        var isDone: Bool { lock.withLock { _done } }
        var data: Data { lock.withLock { _data } }

        init(_ reader: IOReader, expectedBytes: Int? = nil) {
            Thread.detachNewThread { [self] in
                var buf = [UInt8](repeating: 0, count: 32 * 1024)
                while true {
                    let n = buf.withUnsafeMutableBufferPointer {
                        reader.read($0.baseAddress, size: Int32($0.count))
                    }
                    if n <= 0 { break }
                    let enough: Bool = lock.withLock {
                        _data.append(contentsOf: buf[0..<Int(n)])
                        if let expectedBytes { return _data.count >= expectedBytes }
                        return false
                    }
                    if enough { break }
                }
                lock.withLock { _done = true }
            }
        }
    }

    private static func makeTSSegment(tag: UInt8, packets: Int = 4) -> Data {
        var data = Data(capacity: packets * 188)
        for packet in 0..<packets {
            var ts = [UInt8](repeating: tag, count: 188)
            ts[0] = 0x47
            ts[1] = UInt8(truncatingIfNeeded: packet)
            data.append(contentsOf: ts)
        }
        return data
    }

    private static func encryptAES128CBC(_ plaintext: Data, key: Data, iv: Data) -> Data {
        var out = Data(count: plaintext.count + kCCBlockSizeAES128)
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            plaintext.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress, key.count,
                            ivBuf.baseAddress,
                            inBuf.baseAddress, plaintext.count,
                            outBuf.baseAddress, outBuf.count,
                            &outLen
                        )
                    }
                }
            }
        }
        precondition(status == kCCSuccess)
        out.count = outLen
        return out
    }

    private static var demuxedMasterPlaylist: Data {
        Data("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,AUTOSELECT=YES,URI="audio.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
        video.m3u8
        """.utf8)
    }

    private static var twoSegmentVideoPlaylist: Data {
        Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:4.0,
        v1.ts
        #EXTINF:4.0,
        v2.ts
        #EXT-X-ENDLIST
        """.utf8)
    }

    private static var twoSegmentAudioPlaylist: Data {
        Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:2.0,
        a1.ts
        #EXTINF:2.0,
        a2.ts
        #EXT-X-ENDLIST
        """.utf8)
    }

    // MARK: - Companion audio eager startup

    @Test("companion audio starts eagerly while main video is still fetching")
    func companionAudioStartsEagerlyWhileMainVideoFetches() async throws {
        let v1 = Self.makeTSSegment(tag: 1)
        let v2 = Self.makeTSSegment(tag: 2)
        let a1 = Self.makeTSSegment(tag: 11)
        let a2 = Self.makeTSSegment(tag: 12)
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                "/video.m3u8": .init(status: 200, body: Self.twoSegmentVideoPlaylist),
                "/audio.m3u8": .init(status: 200, body: Self.twoSegmentAudioPlaylist),
                "/v1.ts": .init(status: 200, body: v1),
                "/v2.ts": .init(status: 200, body: v2),
                "/a1.ts": .init(status: 200, body: a1),
                "/a2.ts": .init(status: 200, body: a2),
            ],
            hold: ["/v1.ts"]
        ))
        defer { origin.stop() }

        let reader = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
        defer { reader.close() }

        let mainDrain = AsyncDrain(reader)

        // While /v1.ts is still held at the origin, the companion must already have fetched its
        // playlist and first audio segment eagerly.
        try await waitFor {
            origin.hitCount(for: "/v1.ts") >= 1
                && origin.hitCount(for: "/audio.m3u8") >= 1
                && origin.hitCount(for: "/a1.ts") >= 1
                && reader.companionAudioReader != nil
        }
        #expect(origin.isHeld("/v1.ts"))

        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
        #expect(companion.resolveSegmentFormatHint() == "mpegts")

        origin.release("/v1.ts")
        let audioDrain = AsyncDrain(companion)
        try await waitFor { mainDrain.isDone && audioDrain.isDone }

        #expect(reader.terminalError == nil)
        #expect(companion.terminalError == nil)
        #expect(mainDrain.data == v1 + v2)
        #expect(audioDrain.data == a1 + a2)
        #expect(mainDrain.data.first == 0x47)
        #expect(audioDrain.data.first == 0x47)

        reader.close()
    }

    @Test("companion audio does not start eagerly when origin budget is 1")
    func companionAudioDoesNotStartEagerlyWhenOriginBudgetIsOne() async throws {
        let v1 = Self.makeTSSegment(tag: 1)
        let v2 = Self.makeTSSegment(tag: 2)
        let a1 = Self.makeTSSegment(tag: 11)
        let a2 = Self.makeTSSegment(tag: 12)
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                "/video.m3u8": .init(status: 200, body: Self.twoSegmentVideoPlaylist),
                "/audio.m3u8": .init(status: 200, body: Self.twoSegmentAudioPlaylist),
                "/v1.ts": .init(status: 200, body: v1),
                "/v2.ts": .init(status: 200, body: v2),
                "/a1.ts": .init(status: 200, body: a1),
                "/a2.ts": .init(status: 200, body: a2),
            ],
            hold: ["/v1.ts"]
        ))
        defer { origin.stop() }

        let masterURL = origin.url("/master.m3u8")
        OriginRequestBudget.shared.setHostLimit(1, for: masterURL)
        defer { OriginRequestBudget.shared.setHostLimit(nil, for: masterURL) }

        let reader = HLSLiveIngestReader(playlistURL: masterURL)
        defer { reader.close() }

        let mainDrain = AsyncDrain(reader)

        try await waitFor {
            origin.hitCount(for: "/v1.ts") >= 1 && reader.companionAudioReader != nil
        }

        let audioRequestedEagerly = try await waitFor(upTo: .milliseconds(200)) {
            origin.hitCount(for: "/audio.m3u8") > 0
        }
        #expect(!audioRequestedEagerly)
        #expect(origin.hitCount(for: "/audio.m3u8") == 0)

        origin.release("/v1.ts")
        try await waitFor { mainDrain.isDone }
        #expect(reader.terminalError == nil)
        #expect(mainDrain.data == v1 + v2)
        #expect(origin.hitCount(for: "/audio.m3u8") == 0)

        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
        #expect(companion.resolveSegmentFormatHint() == "mpegts")
        #expect(origin.hitCount(for: "/audio.m3u8") == 1)

        let audioDrain = AsyncDrain(companion)
        try await waitFor { audioDrain.isDone }
        #expect(companion.terminalError == nil)
        #expect(audioDrain.data == a1 + a2)
    }

    // MARK: - AES-128 parallel and deduplicated key fetch

    @Test("AES-128 key fetch overlaps segment download and deduplicates across the join batch")
    func aes128KeyFetchOverlapsSegmentDownloadAndDeduplicatesJoinBatch() async throws {
        let keyBytes = Data((0..<16).map { UInt8($0 + 1) })
        let ivBytes = Data(repeating: 0, count: 15) + Data([1])
        let plaintext = TinyTransportStreamFixture.data
        let ciphertext = Self.encryptAES128CBC(plaintext, key: keyBytes, iv: ivBytes)

        // Five 2 s segments: the tracker's eviction margin leaves e0.ts and joins e1.ts..e4.ts as a
        // 4-segment concurrent join batch.
        let playlist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x00000000000000000000000000000001
        #EXTINF:2.0,
        e0.ts
        #EXTINF:2.0,
        e1.ts
        #EXTINF:2.0,
        e2.ts
        #EXTINF:2.0,
        e3.ts
        #EXTINF:2.0,
        e4.ts
        #EXT-X-ENDLIST
        """.utf8)

        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/enc.m3u8": .init(status: 200, body: playlist),
                "/key.bin": .init(status: 200, body: keyBytes),
                "/e0.ts": .init(status: 200, body: ciphertext),
                "/e1.ts": .init(status: 200, body: ciphertext),
                "/e2.ts": .init(status: 200, body: ciphertext),
                "/e3.ts": .init(status: 200, body: ciphertext),
                "/e4.ts": .init(status: 200, body: ciphertext),
            ],
            hold: ["/e1.ts", "/e2.ts", "/e3.ts", "/e4.ts"]
        ))
        defer { origin.stop() }

        let reader = HLSLiveIngestReader(playlistURL: origin.url("/enc.m3u8"))
        defer { reader.close() }

        let drain = AsyncDrain(reader)

        // /key.bin must arrive while /e1.ts..e4.ts are still held, proving key fetch overlaps segment
        // download rather than running serially after it.
        try await waitFor {
            origin.hitCount(for: "/e1.ts") >= 1
                && origin.hitCount(for: "/e2.ts") >= 1
                && origin.hitCount(for: "/e3.ts") >= 1
                && origin.hitCount(for: "/e4.ts") >= 1
                && origin.hitCount(for: "/key.bin") >= 1
        }
        #expect(origin.isHeld("/e1.ts"))

        origin.releaseAll()
        try await waitFor { drain.isDone }

        var expected = Data(capacity: plaintext.count * 4)
        for _ in 0..<4 { expected.append(plaintext) }

        #expect(reader.terminalError == nil)
        #expect(drain.data == expected)
        #expect(origin.hitCount(for: "/key.bin") == 1)
    }

    @Test("failed AES-128 key fetch is not cached and the next attempt recovers")
    func aes128KeyFailureIsNotCachedAndNextAttemptRecovers() async throws {
        let keyBytes = Data((0..<16).map { UInt8($0 + 0x20) })
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/key.bin": .init(status: 500, body: Data()),
            ]
        ))
        defer { origin.stop() }

        let reader = HLSLiveIngestReader(playlistURL: origin.url("/enc.m3u8"))
        defer { reader.close() }

        let keyURL = origin.url("/key.bin")
        do {
            _ = try await reader.fetchKey(keyURL)
            Issue.record("expected HTTP 500 key fetch to throw")
        } catch let error as HLSIngestError {
            if case .playlistUnreachable(let status) = error {
                #expect(status == 500)
            } else {
                Issue.record("unexpected HLSIngestError: \(error)")
            }
        }
        #expect(reader.cachedKeyCount == 0)
        #expect(origin.hitCount(for: "/key.bin") == 1)

        origin.setRoute("/key.bin", status: 200, body: keyBytes)
        let recovered = try await reader.fetchKey(keyURL)
        #expect(recovered == keyBytes)
        #expect(reader.cachedKeyCount == 1)
        #expect(origin.hitCount(for: "/key.bin") == 2)

        // Subsequent call must hit the in-memory cache rather than issuing another HTTP request.
        let cached = try await reader.fetchKey(keyURL)
        #expect(cached == keyBytes)
        #expect(origin.hitCount(for: "/key.bin") == 2)
    }

    @Test("404 AES-128 segment still skips cleanly when its parallel key fetch fails")
    func aes128Segment404StillSkipsEvenWhenKeyFails() async throws {
        let goodKey = Data((0..<16).map { UInt8($0 + 0x40) })
        let iv2 = Data(repeating: 0, count: 15) + Data([2])
        let plaintext = TinyTransportStreamFixture.data
        let encSeg2 = Self.encryptAES128CBC(plaintext, key: goodKey, iv: iv2)

        let playlist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-KEY:METHOD=AES-128,URI="bad-key.bin",IV=0x00000000000000000000000000000001
        #EXTINF:2.0,
        e1.ts
        #EXT-X-KEY:METHOD=AES-128,URI="good-key.bin",IV=0x00000000000000000000000000000002
        #EXTINF:2.0,
        e2.ts
        #EXT-X-ENDLIST
        """.utf8)

        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/enc.m3u8": .init(status: 200, body: playlist),
                "/e1.ts": .init(status: 404, body: Data()),
                "/bad-key.bin": .init(status: 500, body: Data()),
                "/e2.ts": .init(status: 200, body: encSeg2),
                "/good-key.bin": .init(status: 200, body: goodKey),
            ],
            hold: ["/e1.ts"]
        ))
        defer { origin.stop() }

        let reader = HLSLiveIngestReader(playlistURL: origin.url("/enc.m3u8"))
        defer { reader.close() }

        let drain = AsyncDrain(reader)

        // Wait until /bad-key.bin has been requested (and answered 500) while /e1.ts is still open,
        // then release /e1.ts with 404 to confirm the skipped segment never surfaces the key error.
        try await waitFor {
            origin.hitCount(for: "/e1.ts") >= 1 && origin.hitCount(for: "/bad-key.bin") >= 1
        }
        origin.release("/e1.ts")

        try await waitFor { drain.isDone }

        #expect(reader.terminalError == nil)
        #expect(drain.data == plaintext)
        #expect(origin.hitCount(for: "/good-key.bin") == 1)
    }

    // MARK: - Companion lifecycle, joinIsSpent, and OriginRequestBudget edge cases

    private static var liveTwoSegmentVideoPlaylist: Data {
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

    private static var liveTwoSegmentAudioPlaylist: Data {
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

    /// 2 s 16x16 2 fps H.264 + 48 kHz mono AAC MPEG-TS segment for live muxed-variant tests.
    private static var muxedVideoAudioTSData: Data {
        let b64 = """
        R0AREABC8CUAAcEAAP8B/wAB/IAUSBIBBkZGbXBlZwlTZXJ2aWNlMDF3fEPK////////////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        //////////////////////9HQAAQAACwDQABwQAAAAHwACqxBLL/////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        /////////////////////////////////////////////0dQABAAArAXAAHBAADhAPAAG+EA8AAP
        4QHwAC9EuZv/////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////R0EAMAdQ
        AAB+zH4AAAAB4AAAgIAFIQAH52EAAAABCfAAAAABZ0LACtp7ARAAAAMAEAAAAwBA8SJqAAAAAWjO
        AZcgAAABBgX//03cRem95tlIt5Ys2CDZI+7veDI2NCAtIGNvcmUgMTY1IHIzMjIyIGIzNTYwNWEg
        LSBILjI2NC9NUEVHLTQgQVZDIGNvZGVjIC0gQ29weWxlZnQgMjAwMy0yMDI1IC0gaHR0cDovL3d3
        dy52aWRlb2xhbi5HAQARb3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTAgcmVmPTEgZGVi
        bG9jaz0wOjA6MCBhbmFseXNlPTA6MCBtZT1kaWEgc3VibWU9MCBwc3k9MSBwc3lfcmQ9MS4wMDow
        LjAwIG1peGVkX3JlZj0wIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MCA4eDhkY3Q9
        MCBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X0cBABJwc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9
        MCB0aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVj
        aW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAg
        YmZyYW1lcz0wIHdlaWdodHA9MCBrZXlpbnQ9MiBrZXlpbnRfbWluPTIgc2NlRwEAM0EA////////
        ////////////////////////////////////////////////////////////////////////////
        /25lY3V0PTAgaW50cmFfcmVmcmVzaD0wIHJjPWNyZiBtYnRyZWU9MCBjcmY9NTEuMCBxY29tcD0w
        LjYwIHFwbWluPTAgcXBtYXg9NjkgcXBzdGVwPTQgaXBfcmF0aW89MS40MCBhcT0wAIAAAAFliIQ6
        JigAFcBHQQEwAUAAAAHAANKAgAUhAAfYYf/xTEADX/zcAExhdmM2My4xLjEwMgACMEAO//FMQAF/
        /AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wB
        GCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARgg
        B//xTEABf/wBGCAH//FMQAF//AEYIEcBATGVAP//////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        //////8H//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAHR0EANJoQAADWsH4A////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////AAAB4AAAgIAFIQALRvEAAAABCfAAAAABQZogEqVH
        QQEyAUAAAAHAAMOAgAUhAAnXYf/xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEAB
        f/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8
        ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEY
        IAf/8UxAAX/8ARggB//xTEcBATOkAP//////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        //////////////////9AAX/8ARggB//xTEABf/wBGCAHR0AAEQAAsA0AAcEAAAAB8AAqsQSy////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        //////////////////////////////////////////////////////////////////9HUAARAAKw
        FwABwQAA4QDwABvhAPAAD+EB8AAvRLmb////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        /////////////0dBADVzUAABLpR+AP//////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        /////////////////////wAAAeAAAICABSEADaaBAAAAAQnwAAAAAWdCwAraewEQAAADABAAAAMA
        QPEiagAAAAFozgGXIAAAAWWIggMomKAAID+AR0EBNAFAAAABwADDgIAFIQAL1mH/8UxAAX/8ARgg
        B//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/
        8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FM
        QAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxHAQE1pAD/////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////QAF//AEYIAf/8UxAAX/8
        ARggB0dBATYBQAAAAcAAw4CABSEADdVh//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH
        //FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//x
        TEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxA
        AX/8ARggB//xTEABf/wBGCAH//FMRwEBN6QA////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        /////////////////////////0ABf/wBGCAH//FMQAF//AEYIAdHQQA2mhAAAYZ4fgD/////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        //////////////////////////////////8AAAHgAACAgAUhABEGEQAAAAEJ8AAAAAFBmiASpUdB
        ATgBQAAAAcAAw4CABSEAD9Rh//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF/
        /AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wB
        GCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARgg
        B//xTEABf/wBGCAH//FMRwEBOaQA////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        ////////////////////////////////////////////////////////////////////////////
        /////////////////0ABf/wBGCAH//FMQAF//AEYIAdHQQE6O0D/////////////////////////
        ////////////////////////////////////////////////////AAABwAB2gIAFIQAR02H/8UxA
        AX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF/
        /AEYIAf/8UxAAX/8ARggB//xTEABf/wBGCAH//FMQAF//AEYIAf/8UxAAX/8ARggBw==
        """
        return Data(base64Encoded: b64, options: .ignoreUnknownCharacters)!
    }

    @Test("eagerly started companion with no attached consumer does not block main joinIsSpent",
          .patientPlaylistStall)
    func unreadEagerCompanionDoesNotBlockMainJoinIsSpent() async throws {
        let v1 = Self.makeTSSegment(tag: 1)
        let v2 = Self.makeTSSegment(tag: 2)
        let a1 = Self.makeTSSegment(tag: 11)
        let a2 = Self.makeTSSegment(tag: 12)
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                "/video.m3u8": .init(status: 200, body: Self.liveTwoSegmentVideoPlaylist),
                "/audio.m3u8": .init(status: 200, body: Self.liveTwoSegmentAudioPlaylist),
                "/v1.ts": .init(status: 200, body: v1),
                "/v2.ts": .init(status: 200, body: v2),
                "/a1.ts": .init(status: 200, body: a1),
                "/a2.ts": .init(status: 200, body: a2),
            ],
            hold: ["/a2.ts"]
        ))
        defer { origin.stop() }

        let reader = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
        defer { reader.close() }

        // Drain without an expectedBytes cap so the consumer parks on the live FIFO after v1 + v2.
        let mainDrain = AsyncDrain(reader)

        try await waitFor {
            mainDrain.data.count == v1.count + v2.count
                && origin.hitCount(for: "/a1.ts") >= 1
                && origin.hitCount(for: "/a2.ts") >= 1
                && reader.pumpJoinState.parked
        }
        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
        #expect(origin.isHeld("/a2.ts"))
        #expect(!companion.pumpJoinState.committed)
        #expect(!companion.pumpJoinState.started, "eager prefetch without a consumer must not count as active")
        #expect(reader.joinIsSpent)
    }

    @Test("closing a companion on muxed-audio fallback unblocks joinIsSpent and frees buffered bytes",
          .patientPlaylistStall)
    func closedCompanionOnMuxedFallbackUnblocksJoinIsSpentAndFreesBuffer() async throws {
        let v1 = Self.makeTSSegment(tag: 1)
        let v2 = Self.makeTSSegment(tag: 2)
        let a1 = Self.makeTSSegment(tag: 11)
        let a2 = Self.makeTSSegment(tag: 12)

        // Case 1: consumer attaches via resolveSegmentFormatHint while a2.ts is held (join uncommitted,
        // a1.ts already buffered in FIFO), then companion.close() runs on fallback.
        do {
            let origin = try #require(GatedHLSOrigin(
                routes: [
                    "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                    "/video.m3u8": .init(status: 200, body: Self.liveTwoSegmentVideoPlaylist),
                    "/audio.m3u8": .init(status: 200, body: Self.liveTwoSegmentAudioPlaylist),
                    "/v1.ts": .init(status: 200, body: v1),
                    "/v2.ts": .init(status: 200, body: v2),
                    "/a1.ts": .init(status: 200, body: a1),
                    "/a2.ts": .init(status: 200, body: a2),
                ],
                hold: ["/a2.ts"]
            ))
            defer { origin.stop() }

            let reader = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
            defer { reader.close() }

            let mainDrain = AsyncDrain(reader)
            try await waitFor {
                mainDrain.data.count == v1.count + v2.count
                    && reader.companionAudioReader != nil
                    && reader.pumpJoinState.parked
            }
            let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
            #expect(companion.resolveSegmentFormatHint() == "mpegts")
            try await waitFor { companion.bufferedByteCount == a1.count }

            // While the attached companion is still open and waiting on held a2.ts, joinIsSpent is false.
            #expect(companion.pumpJoinState.started)
            #expect(!companion.pumpJoinState.committed)
            #expect(!reader.joinIsSpent)

            // Simulate HLSVideoEngine muxed-audio fallback closing the unusable companion.
            companion.close()
            #expect(companion.isIngestClosed)
            #expect(companion.bufferedByteCount == 0)
            #expect(!companion.pumpJoinState.started)
            #expect(reader.joinIsSpent)
        }

        // Case 2: companion fails before committing its join batch (404 audio playlist -> nil format hint).
        do {
            let origin = try #require(GatedHLSOrigin(
                routes: [
                    "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                    "/video.m3u8": .init(status: 200, body: Self.liveTwoSegmentVideoPlaylist),
                    "/audio.m3u8": .init(status: 404, body: Data()),
                    "/v1.ts": .init(status: 200, body: v1),
                    "/v2.ts": .init(status: 200, body: v2),
                ]
            ))
            defer { origin.stop() }

            let reader = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
            defer { reader.close() }

            let mainDrain = AsyncDrain(reader)
            try await waitFor {
                mainDrain.data.count == v1.count + v2.count
                    && reader.companionAudioReader != nil
                    && reader.pumpJoinState.parked
            }
            let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
            #expect(companion.resolveSegmentFormatHint() == nil)
            companion.close()
            #expect(companion.isIngestClosed)
            #expect(reader.joinIsSpent)
        }
    }

    @Test("paced origins and cross-host single-slot master playlists skip speculative overlap")
    func pacedAndCrossHostSerialOriginsSkipSpeculativeOverlap() async throws {
        // 1. Paced origin disarms speculative overlap even when concurrency limit > 1.
        // Use dedicated GatedHLSOrigin ports rather than OriginRequestBudget.resetForTesting()
        // so parallel tests keep their per-origin host limits intact.
        let pacedOrigin = try #require(GatedHLSOrigin(routes: [:]))
        let unpacedOrigin = try #require(GatedHLSOrigin(routes: [:]))
        defer {
            pacedOrigin.stop()
            unpacedOrigin.stop()
        }
        let pacedURL = pacedOrigin.url("/master.m3u8")
        let targetURL = unpacedOrigin.url("/audio.m3u8")
        let pin = OriginRequestBudget.shared.pinQuietPeriodCapForTesting(5)
        defer { pin.release() }
        OriginRequestBudget.shared.noteRefusal(for: pacedURL, status: 429, retryAfter: nil)
        #expect(OriginRequestBudget.shared.isPaced(pacedURL))
        #expect(!HLSLiveIngestReader.allowsSpeculativeOverlap(readerOriginURL: pacedURL, targetURL: targetURL))
        #expect(!HLSLiveIngestReader.allowsSpeculativeOverlap(readerOriginURL: targetURL, targetURL: pacedURL))

        // 2. Cross-host master playlist: host limit 1 on master origin suppresses eager companion fetch
        // on a separate rendition host while video is held.
        let v1 = Self.makeTSSegment(tag: 1)
        let a1 = Self.makeTSSegment(tag: 11)
        let mediaOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/video.m3u8": .init(status: 200, body: Self.twoSegmentVideoPlaylist),
                "/audio.m3u8": .init(status: 200, body: Self.twoSegmentAudioPlaylist),
                "/v1.ts": .init(status: 200, body: v1),
                "/v2.ts": .init(status: 200, body: v1),
                "/a1.ts": .init(status: 200, body: a1),
                "/a2.ts": .init(status: 200, body: a1),
            ],
            hold: ["/v1.ts"]
        ))
        defer { mediaOrigin.stop() }

        let crossHostMaster = Data("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,AUTOSELECT=YES,URI="\(mediaOrigin.url("/audio.m3u8").absoluteString)"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
        \(mediaOrigin.url("/video.m3u8").absoluteString)
        """.utf8)
        let portalOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/master.m3u8": .init(status: 200, body: crossHostMaster),
            ]
        ))
        defer { portalOrigin.stop() }

        let masterURL = portalOrigin.url("/master.m3u8")
        OriginRequestBudget.shared.setHostLimit(1, for: masterURL)
        defer { OriginRequestBudget.shared.setHostLimit(nil, for: masterURL) }

        let reader = HLSLiveIngestReader(playlistURL: masterURL)
        defer { reader.close() }

        let mainDrain = AsyncDrain(reader)
        try await waitFor {
            mediaOrigin.hitCount(for: "/v1.ts") >= 1 && reader.companionAudioReader != nil
        }

        let speculativeWorkStarted = try await waitFor(upTo: .milliseconds(200)) {
            mediaOrigin.hitCount(for: "/audio.m3u8") > 0 || mediaOrigin.hitCount(for: "/v2.ts") > 0
        }
        #expect(!speculativeWorkStarted)
        #expect(mediaOrigin.hitCount(for: "/audio.m3u8") == 0)
        #expect(mediaOrigin.hitCount(for: "/v2.ts") == 0)

        mediaOrigin.release("/v1.ts")
        try await waitFor { mainDrain.isDone }
        #expect(reader.terminalError == nil)
        #expect(mainDrain.data == v1 + v1)
        #expect(mediaOrigin.hitCount(for: "/audio.m3u8") == 0)
        #expect(OriginRequestBudget.shared.snapshot(for: masterURL)?.peakInflight == 1)
    }

    @Test("software and audio-only live loads close an eagerly started companion audio reader")
    @MainActor
    func softwareAndAudioOnlyLiveLoadsCloseEagerCompanion() async throws {
        let muxedSeg = Self.muxedVideoAudioTSData
        let audioSeg = Self.makeTSSegment(tag: 21)
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                "/video.m3u8": .init(status: 200, body: Self.liveTwoSegmentVideoPlaylist),
                "/audio.m3u8": .init(status: 200, body: Self.liveTwoSegmentAudioPlaylist),
                "/v1.ts": .init(status: 200, body: muxedSeg),
                "/v2.ts": .init(status: 200, body: muxedSeg),
                "/a1.ts": .init(status: 200, body: audioSeg),
                "/a2.ts": .init(status: 200, body: audioSeg),
            ]
        ))
        defer { origin.stop() }

        // 1. Live muxed variant routed to software decode closes the unused companion reader.
        do {
            let engine = try AetherEngine()
            defer { engine.stop() }
            let reader = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
            defer { reader.close() }

            var options = LoadOptions()
            options.isLive = true
            options.autoplay = false
            options.preferredDecodePath = .software

            _ = try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
            let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
            #expect(engine.playbackBackend == .software)
            #expect(companion.isIngestClosed)
            #expect(companion.bufferedByteCount == 0)
        }

        // 2. Live muxed variant routed to audio-only playback closes the unused companion reader.
        do {
            let engine = try AetherEngine()
            defer { engine.stop() }
            let reader = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
            defer { reader.close() }

            var options = LoadOptions()
            options.isLive = true
            options.autoplay = false
            options.audioOnly = true

            _ = try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
            let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
            #expect(engine.playbackBackend == .audio)
            #expect(companion.isIngestClosed)
            #expect(companion.bufferedByteCount == 0)
        }

        // 3. Video-only live variant with companion audio routed to software fast-fails and closes the companion.
        do {
            let videoOnlySeg = TinyTransportStreamFixture.data
            let videoOnlyOrigin = try #require(GatedHLSOrigin(
                routes: [
                    "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                    "/video.m3u8": .init(status: 200, body: Self.liveTwoSegmentVideoPlaylist),
                    "/audio.m3u8": .init(status: 200, body: Self.liveTwoSegmentAudioPlaylist),
                    "/v1.ts": .init(status: 200, body: videoOnlySeg),
                    "/v2.ts": .init(status: 200, body: videoOnlySeg),
                    "/a1.ts": .init(status: 200, body: audioSeg),
                    "/a2.ts": .init(status: 200, body: audioSeg),
                ]
            ))
            defer { videoOnlyOrigin.stop() }

            let engine = try AetherEngine()
            defer { engine.stop() }
            let reader = HLSLiveIngestReader(playlistURL: videoOnlyOrigin.url("/master.m3u8"))
            defer { reader.close() }

            var options = LoadOptions()
            options.isLive = true
            options.autoplay = false
            options.preferredDecodePath = .software

            await #expect(throws: HLSIngestError.self) {
                _ = try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
            }
            let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
            #expect(companion.isIngestClosed)
            #expect(companion.bufferedByteCount == 0)
        }
    }

    @Test("A master returned by the audio rendition cannot spawn a grandchild or break muxed fallback")
    func companionMasterIsRejectedWithoutGrandchildrenAndKeepsMuxedAudio() async throws {
        // Both links in the nested master are unserved (404), so even an unfixed reader cannot recurse indefinitely.
        let audioMaster = Data("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="nested",NAME="English",DEFAULT=YES,URI="grandchild.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=128000,AUDIO="nested"
        nested-variant.m3u8
        """.utf8)
        let videoPlaylist = Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:2
        #EXTINF:2.0,
        v1.ts
        #EXT-X-ENDLIST
        """.utf8)
        let origin = try #require(GatedHLSOrigin(routes: [
            "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
            "/video.m3u8": .init(status: 200, body: videoPlaylist),
            "/audio.m3u8": .init(status: 200, body: audioMaster),
            "/v1.ts": .init(status: 200, body: Self.muxedVideoAudioTSData),
        ]))
        defer { origin.stop() }

        let reader = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
        defer { reader.close() }
        let profile = DemuxerOpenProfile.livePlayback.withProbeBudget(probesize: 4 * 1024, maxAnalyzeDuration: 500_000)
        let preopened = try await BlockingWork.detached {
            let dem = Demuxer()
            try dem.open(reader: reader, formatHint: "mpegts", profile: profile, isLive: true)
            return dem
        }.value
        let muxedAudioIndex = preopened.audioStreamIndex
        try #require(muxedAudioIndex >= 0)
        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)

        let hint = await BlockingWork.detached { companion.resolveSegmentFormatHint() }.value
        #expect(hint == nil)
        #expect(companion.terminalError == .demuxedAudioNotSupported)
        #expect(companion.companionAudioReader == nil)
        #expect(reader.terminalError == nil)

        let session = HLSVideoEngine(
            url: URL(string: "aether-custom://source")!,
            isLiveSession: true,
            preopenedDemuxer: preopened,
            sourceReopenableByURL: false,
            companionAudioReader: companion
        )
        defer { session.stop() }
        try await BlockingWork.detached { try session.prepare() }.value
        #expect(companion.isIngestClosed)
        #expect(session.activeAudioSourceStreamIndex == muxedAudioIndex)

        for path in ["/master.m3u8", "/video.m3u8", "/v1.ts", "/audio.m3u8"] {
            #expect(origin.hitCount(for: path) == 1)
        }
        #expect(origin.hitCount(for: "/nested-variant.m3u8") == 0)
        #expect(origin.hitCount(for: "/grandchild.m3u8") == 0)
    }

    @Test("HLSVideoEngine muxed-audio fallback closes unusable companion and lets joinIsSpent settle")
    func hlsVideoEngineMuxedFallbackClosesCompanionAndSettlesJoinIsSpent() async throws {
        let muxedSeg = Self.muxedVideoAudioTSData
        let singleLiveVideoPlaylist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:12
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:12.0,
        v1.ts
        """.utf8)
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                "/video.m3u8": .init(status: 200, body: singleLiveVideoPlaylist),
                "/audio.m3u8": .init(status: 404, body: Data()),
                "/v1.ts": .init(status: 200, body: muxedSeg),
            ]
        ))
        defer { origin.stop() }

        let reader = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
        defer { reader.close() }

        // Bound probe below the 4-frame fixture length so find_stream_info returns immediately
        // without parking until the live ingest stall counter cancels the FIFO.
        let fastProbeProfile = DemuxerOpenProfile.livePlayback.withProbeBudget(
            probesize: 4 * 1024,
            maxAnalyzeDuration: 500_000
        )
        let preopened = try await BlockingWork.detached {
            let dem = Demuxer()
            try dem.open(reader: reader, formatHint: "mpegts", profile: fastProbeProfile, isLive: true)
            return dem
        }.value
        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)

        // `joinIsSpent` latches only when someone reads it, and the producer's no-cut watchdog ends
        // this load 35 s after its last segment (the fixture cuts two). Read only after `start()`, a
        // one-thread CI runner that left this task unscheduled that long found the reader closed, and
        // the fact never came true. A thread reads it from the start, the way manifest renders do.
        // It also notes whether the companion was closed by then, so the order still counts.
        let joinSpentSeen = OSAllocatedUnfairLock<(seen: Bool, companionClosed: Bool)>(
            initialState: (false, false))
        let stopWatching = OSAllocatedUnfairLock(initialState: false)
        defer { stopWatching.withLock { $0 = true } }
        Thread.detachNewThread { [weak reader, weak companion] in
            while !stopWatching.withLock({ $0 }), let reader {
                if reader.joinIsSpent {
                    let closed = companion?.isIngestClosed ?? true
                    joinSpentSeen.withLock { $0 = (true, closed) }
                    return
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }

        let session = HLSVideoEngine(
            url: URL(string: "aether-custom://source")!,
            isLiveSession: true,
            liveStartupSingleSegmentMinimumSeconds: 0.5,
            liveCutTargetSeconds: 0.5,
            liveCadenceObservation: { [weak reader] in reader?.observedLiveCadenceSeconds },
            liveJoinSpentObservation: { [weak reader] in reader?.joinIsSpent },
            preopenedDemuxer: preopened,
            sourceReopenableByURL: false,
            companionAudioReader: companion
        )
        defer { session.stop() }

        _ = try await BlockingWork.detached {
            try session.start()
        }.value

        #expect(companion.isIngestClosed)
        #expect(companion.bufferedByteCount == 0)
        try await waitFor { joinSpentSeen.withLock { $0.seen } }
        #expect(joinSpentSeen.withLock { $0.companionClosed },
                "joinIsSpent latched while the unusable companion was still open")
    }

    @Test("AES-128 key fetch falls back to serial after segment download when origin is single-slot")
    func aes128KeyFetchFallsBackToSerialWhenOriginIsSingleSlot() async throws {
        let keyBytes = Data((0..<16).map { UInt8($0 + 0x50) })
        let ivBytes = Data(repeating: 0, count: 15) + Data([1])
        let plaintext = TinyTransportStreamFixture.data
        let ciphertext = Self.encryptAES128CBC(plaintext, key: keyBytes, iv: ivBytes)

        let playlist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x00000000000000000000000000000001
        #EXTINF:2.0,
        e1.ts
        #EXT-X-ENDLIST
        """.utf8)

        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/enc.m3u8": .init(status: 200, body: playlist),
                "/e1.ts": .init(status: 200, body: ciphertext),
                "/key.bin": .init(status: 200, body: keyBytes),
            ],
            hold: ["/e1.ts"]
        ))
        defer { origin.stop() }

        let playlistURL = origin.url("/enc.m3u8")
        OriginRequestBudget.shared.setHostLimit(1, for: playlistURL)
        defer { OriginRequestBudget.shared.setHostLimit(nil, for: playlistURL) }

        let reader = HLSLiveIngestReader(playlistURL: playlistURL)
        defer { reader.close() }

        let drain = AsyncDrain(reader)
        try await waitFor { origin.hitCount(for: "/e1.ts") >= 1 }

        let keyRequestedWhileSegmentHeld = try await waitFor(upTo: .milliseconds(200)) {
            origin.hitCount(for: "/key.bin") > 0
        }
        #expect(!keyRequestedWhileSegmentHeld)
        #expect(origin.hitCount(for: "/key.bin") == 0)

        origin.release("/e1.ts")
        try await waitFor { drain.isDone }
        #expect(reader.terminalError == nil)
        #expect(drain.data == plaintext)
        #expect(origin.hitCount(for: "/key.bin") == 1)
    }

    @Test("terminal main ingest and non-muxed companion open failures close eager companion immediately")
    @MainActor
    func terminalMainIngestAndFailedCompanionOpenCloseEagerCompanion() async throws {
        let fmp4VideoPlaylist = Data("""
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:6.0,
        v1.m4s
        """.utf8)
        let audioSeg = Self.makeTSSegment(tag: 31)
        // The map is fMP4 but the segment under it is MPEG-TS, a carriage the ingest refuses
        // (`unsupportedSegmentFormat`); fMP4 itself plays since the live ingest reads EXT-X-MAP.
        let initSection = FragmentedMP4LiveFixture.initSection(.video)
        let tsUnderMap = Self.makeTSSegment(tag: 32)

        // 1. Direct HLSLiveIngestReader: main variant goes terminal on an EXT-X-MAP segment that is not
        // fMP4 after eagerly starting its companion audio reader; companion must close without waiting
        // for caller reader.close().
        do {
            let origin = try #require(GatedHLSOrigin(
                routes: [
                    "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                    "/video.m3u8": .init(status: 200, body: fmp4VideoPlaylist),
                    "/init.mp4": .init(status: 200, body: initSection),
                    "/v1.m4s": .init(status: 200, body: tsUnderMap),
                    "/audio.m3u8": .init(status: 200, body: Self.liveTwoSegmentAudioPlaylist),
                    "/a1.ts": .init(status: 200, body: audioSeg),
                    "/a2.ts": .init(status: 200, body: audioSeg),
                ]
            ))
            defer { origin.stop() }

            let reader = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
            defer { reader.close() }

            let drain = AsyncDrain(reader)
            try await waitFor { drain.isDone }
            #expect(reader.terminalError == .unsupportedSegmentFormat)

            let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
            try await waitFor { companion.isIngestClosed }
            #expect(companion.bufferedByteCount == 0)
        }

        // 2. Engine-built live HLS reroute (AE#678): failed load closes both the engine-built main
        // ingest reader and its companion audio reader before throwing.
        do {
            let origin = try #require(GatedHLSOrigin(
                routes: [
                    "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                    "/video.m3u8": .init(status: 200, body: fmp4VideoPlaylist),
                    "/init.mp4": .init(status: 200, body: initSection),
                    "/v1.m4s": .init(status: 200, body: tsUnderMap),
                    "/audio.m3u8": .init(status: 200, body: Self.liveTwoSegmentAudioPlaylist),
                    "/a1.ts": .init(status: 200, body: audioSeg),
                    "/a2.ts": .init(status: 200, body: audioSeg),
                ]
            ))
            defer { origin.stop() }

            let engine = try AetherEngine()
            defer { engine.stop() }
            let masterURL = origin.url("/master.m3u8")
            RemoteHLSMediaSelection.noteLivePlaylist(masterURL)

            var options = LoadOptions()
            options.isLive = true
            options.autoplay = false

            await #expect(throws: HLSIngestError.self) {
                _ = try await engine.load(source: .url(masterURL), options: options)
            }
            let engineIngest = try #require(engine.customReader as? HLSLiveIngestReader)
            #expect(engineIngest.isIngestClosed)
            #expect(engineIngest.bufferedByteCount == 0)
        }

        // 3. HLSVideoEngine with video-only main (no muxed audio fallback) and unusable companion
        // closes the companion before throwing.
        do {
            let videoOnlySeg = TinyTransportStreamFixture.data
            let singleLiveVideoPlaylist = Data("""
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:12
            #EXT-X-MEDIA-SEQUENCE:1
            #EXTINF:12.0,
            v1.ts
            """.utf8)
            let origin = try #require(GatedHLSOrigin(
                routes: [
                    "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                    "/video.m3u8": .init(status: 200, body: singleLiveVideoPlaylist),
                    "/audio.m3u8": .init(status: 404, body: Data()),
                    "/v1.ts": .init(status: 200, body: videoOnlySeg),
                ]
            ))
            defer { origin.stop() }

            let reader = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
            defer { reader.close() }

            let fastProbeProfile = DemuxerOpenProfile.livePlayback.withProbeBudget(
                probesize: 4 * 1024,
                maxAnalyzeDuration: 500_000
            )
            let preopened = try await BlockingWork.detached {
                let dem = Demuxer()
                try dem.open(reader: reader, formatHint: "mpegts", profile: fastProbeProfile, isLive: true)
                return dem
            }.value
            let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)

            let session = HLSVideoEngine(
                url: URL(string: "aether-custom://source")!,
                isLiveSession: true,
                liveStartupSingleSegmentMinimumSeconds: 0.5,
                liveCutTargetSeconds: 0.5,
                preopenedDemuxer: preopened,
                sourceReopenableByURL: false,
                companionAudioReader: companion
            )
            defer { session.stop() }

            await #expect(throws: HLSVideoEngine.HLSVideoEngineError.self) {
                _ = try await BlockingWork.detached {
                    try session.start()
                }.value
            }
            #expect(companion.isIngestClosed)
            #expect(companion.bufferedByteCount == 0)
        }
    }

    @Test("cancelling the last waiter aborts an in-flight AES-128 key fetch and allows a fresh retry")
    func cancellingLastWaiterAbortsInFlightKeyFetchAndAllowsRetry() async throws {
        let keyBytes = Data((0..<16).map { UInt8($0 + 0x60) })
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/hung-key.bin": .init(status: 200, body: keyBytes),
            ],
            hold: ["/hung-key.bin"]
        ))
        defer { origin.stop() }

        let reader = HLSLiveIngestReader(playlistURL: origin.url("/enc.m3u8"))
        defer { reader.close() }
        let keyURL = origin.url("/hung-key.bin")

        let waiter1 = Task { try await reader.fetchKey(keyURL) }
        let waiter2 = Task { try await reader.fetchKey(keyURL) }

        // Both waiters on the one fetch. Counting requests alone passed with only waiter1 in: a waiter2
        // that started after waiter1's cancel opened a fetch of its own, three requests in all.
        try await waitFor {
            origin.hitCount(for: "/hung-key.bin") == 1 && reader.inFlightKeyFetchCount == 1
                && reader.inFlightKeyWaiterCount == 2
        }

        // Cancelling only one waiter keeps the shared key fetch alive for the remaining waiter.
        waiter1.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiter1.value }
        #expect(reader.inFlightKeyFetchCount == 1)

        // Cancelling the last remaining waiter aborts the shared fetch and clears the in-flight entry.
        waiter2.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiter2.value }
        try await waitFor { reader.inFlightKeyFetchCount == 0 }

        // Releasing the origin allows a subsequent fetchKey call to start a fresh request cleanly.
        origin.release("/hung-key.bin")
        let recovered = try await reader.fetchKey(keyURL)
        #expect(recovered == keyBytes)
        #expect(origin.hitCount(for: "/hung-key.bin") == 2)
    }

    @Test("Closing a companion and cancelling its key task leaves the main key waiter intact (PR #1178)",
          arguments: [false, true])
    @MainActor
    func pr1178CompanionKeyWaiterCancelledTwice(attachBeforeClose: Bool) async throws {
        let url = URL(fileURLWithPath: "/shared.key")
        let main = HLSLiveIngestReader(playlistURL: url)
        let companion = HLSLiveIngestReader(playlistURL: url)
        defer { main.close(); companion.close() }
        let entry = HLSLiveIngestReader.InFlightKeyFetch(id: 1)
        let mainID = entry.reserveWaiterID(owner: main)
        let companionID = entry.reserveWaiterID(owner: companion)
        let key = Data(repeating: 0x71, count: 16)

        var mainAttached = false
        let mainTask = Task { @MainActor in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                if let result = entry.attachWaiter(mainID, continuation: continuation) {
                    continuation.resume(with: result)
                }
                mainAttached = true
            }
        }
        try await waitFor { mainAttached }

        await #expect(throws: CancellationError.self) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                if attachBeforeClose {
                    #expect(entry.attachWaiter(companionID, continuation: continuation) == nil)
                }
                let close = entry.cancelWaiters(forOwner: ObjectIdentifier(companion))
                #expect(!close.shouldAbortTask)
                let duplicate = entry.cancelWaiter(companionID)
                #expect(!duplicate.shouldAbortTask)
                #expect(duplicate.continuation == nil)
                for waiter in close.continuations { waiter.resume(throwing: CancellationError()) }
                for waiter in entry.finish(with: .success(key)) { waiter.resume(returning: key) }
                if !attachBeforeClose, let result = entry.attachWaiter(companionID, continuation: continuation) {
                    continuation.resume(with: result)
                }
            }
        }
        #expect(try await mainTask.value == key)
    }

    @Test("Int.max origin slots split between main video and companion without overflow")
    func effectiveReaderSlotLimitSplitsIntMaxWithoutOverflow() {
        let main = HLSLiveIngestReader.effectiveReaderSlotLimit(
            budgetLimit: Int.max, sharesOriginWithPartner: true, role: .mainVideo
        )
        let companion = HLSLiveIngestReader.effectiveReaderSlotLimit(
            budgetLimit: Int.max, sharesOriginWithPartner: true, role: .companionAudio
        )
        #expect(main == Int.max / 2 + 1)
        #expect(companion == Int.max / 2)
    }

    @Test("rotating AES-128 keys do not overcommit a three-slot origin", arguments: [false, true])
    func rotatingAES128KeysRespectThreeSlotOrigin(separatePlaylistOrigin: Bool) async throws {
        let key1 = Data(repeating: 0x71, count: 16)
        let key2 = Data(repeating: 0x72, count: 16)
        let iv = Data(repeating: 0, count: 15) + Data([1])
        let plaintext1 = Self.makeTSSegment(tag: 0x11)
        let plaintext2 = Self.makeTSSegment(tag: 0x22)
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/e1.ts": .init(status: 200, body: Self.encryptAES128CBC(plaintext1, key: key1, iv: iv)),
                "/e2.ts": .init(status: 200, body: Self.encryptAES128CBC(plaintext2, key: key2, iv: iv)),
                "/key1.bin": .init(status: 200, body: key1),
                "/key2.bin": .init(status: 200, body: key2),
            ],
            hold: ["/e1.ts", "/e2.ts", "/key1.bin", "/key2.bin"]
        ))
        defer { origin.stop() }
        let playlistOrigin: GatedHLSOrigin
        if separatePlaylistOrigin {
            playlistOrigin = try #require(GatedHLSOrigin(routes: [:]))
        } else {
            playlistOrigin = origin
        }
        defer { if separatePlaylistOrigin { playlistOrigin.stop() } }
        let segmentURL = origin.url("/e1.ts")
        let keyURL = origin.url("/key1.bin")
        let playlistURL = playlistOrigin.url("/enc.m3u8")
        playlistOrigin.setRoute("/enc.m3u8", status: 200, body: Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-KEY:METHOD=AES-128,URI="\(keyURL.absoluteString)",IV=0x00000000000000000000000000000001
        #EXTINF:2.0,
        \(segmentURL.absoluteString)
        #EXT-X-KEY:METHOD=AES-128,URI="\(origin.url("/key2.bin").absoluteString)",IV=0x00000000000000000000000000000001
        #EXTINF:2.0,
        \(origin.url("/e2.ts").absoluteString)
        #EXT-X-ENDLIST
        """.utf8))

        let budget = OriginRequestBudget.shared
        budget.setHostLimit(3, for: segmentURL)
        defer { budget.setHostLimit(nil, for: segmentURL) }
        #expect(!HLSLiveIngestReader.allowsSpeculativeKeyOverlap(
            readerOriginURL: playlistURL, segmentURL: segmentURL, keyURL: keyURL
        ))
        if separatePlaylistOrigin {
            // Either actual request origin can be capped while the playlist origin is uncapped.
            #expect(!HLSLiveIngestReader.allowsSpeculativeKeyOverlap(
                readerOriginURL: playlistURL, segmentURL: segmentURL, keyURL: playlistURL
            ))
            #expect(!HLSLiveIngestReader.allowsSpeculativeKeyOverlap(
                readerOriginURL: playlistURL, segmentURL: playlistURL, keyURL: keyURL
            ))
        }

        let reader = HLSLiveIngestReader(playlistURL: playlistURL)
        defer { reader.close() }
        let drain = AsyncDrain(reader)
        func bothSegmentsStarted() -> Bool {
            origin.hitCount(for: "/e1.ts") > 0 && origin.hitCount(for: "/e2.ts") > 0
        }
        func keyStarted() -> Bool {
            origin.hitCount(for: "/key1.bin") > 0 || origin.hitCount(for: "/key2.bin") > 0
        }
        // If the old speculative keys win the first two slots, one segment cannot even start.
        try await waitFor { bothSegmentsStarted() || keyStarted() || drain.isDone }
        try #require(bothSegmentsStarted(), "A key request displaced one of the two segment requests")
        let keyOverlapped = try await waitFor(upTo: .milliseconds(200)) { keyStarted() }
        try #require(!keyOverlapped, "No key request should start while both segment responses are held")

        origin.release("/e2.ts")
        try await waitFor { origin.hitCount(for: "/key2.bin") > 0 || drain.isDone }
        #expect(origin.hitCount(for: "/key1.bin") == 0)
        origin.release("/key2.bin")
        try await waitFor { reader.cachedKeyCount >= 1 || drain.isDone }
        #expect(drain.data.isEmpty)

        origin.releaseAll()
        try await waitFor { drain.isDone }
        #expect(reader.terminalError == nil)
        #expect(drain.data == plaintext1 + plaintext2)
        #expect(origin.hitCount(for: "/key1.bin") == 1)
        #expect(origin.hitCount(for: "/key2.bin") == 1)
        #expect((budget.snapshot(for: segmentURL)?.peakInflight ?? Int.max) <= 3)
    }

    @Test("An off-origin companion key cannot overbook the media host after the slot wait expires")
    func companionKeyRespectsSaturatedMediaOrigin() async throws {
        let key = Data(repeating: 0x75, count: 16)
        let media = try #require(GatedHLSOrigin(routes: ["/key": .init(status: 200, body: key)]))
        defer { media.stop() }
        let playlists = try #require(GatedHLSOrigin(routes: [:]))
        defer { playlists.stop() }
        let reader = HLSLiveIngestReader(playlistURL: playlists.url("/audio.m3u8"), role: .companionAudio)
        defer { reader.close() }
        reader.budgetSlotWaitSecondsForTesting = 0.1

        // Hold the two video slots without relying on the timing of slow HTTP responses.
        let url = media.url("/key")
        let budget = OriginRequestBudget.shared
        budget.setHostLimit(2, for: url)
        defer { budget.setHostLimit(nil, for: url) }
        let first = try #require(budget.tryAcquire(for: media.url("/v1.ts"), label: "video"))
        defer { budget.release(first) }
        do {
            let second = try #require(budget.tryAcquire(for: media.url("/v2.ts"), label: "video"))
            defer { budget.release(second) }
            await #expect(throws: URLError(.timedOut)) { try await reader.fetchKey(url) }
            #expect(media.hitCount(for: "/key") == 0)
        }
        let fetched = try await reader.fetchKey(url)
        #expect(fetched == key)
        #expect(media.hitCount(for: "/key") == 1)
        #expect(budget.snapshot(for: url)?.peakInflight == 2)
    }

    @Test("multi-slot capped origins partition companion concurrency and avoid speculative key overcommit")
    func cappedOriginsPartitionCompanionSlotsAndGuardKeyHeadroom() async throws {
        // 1. Slot partitioning across shared-origin main video and companion audio.
        #expect(HLSLiveIngestReader.segmentFetchConcurrency(budgetLimit: nil, sharesOriginWithPartner: true, role: .mainVideo) == 4)
        #expect(HLSLiveIngestReader.segmentFetchConcurrency(budgetLimit: 2, sharesOriginWithPartner: true, role: .mainVideo) == 1)
        #expect(HLSLiveIngestReader.segmentFetchConcurrency(budgetLimit: 2, sharesOriginWithPartner: true, role: .companionAudio) == 1)
        #expect(HLSLiveIngestReader.segmentFetchConcurrency(budgetLimit: 3, sharesOriginWithPartner: true, role: .mainVideo) == 2)
        #expect(HLSLiveIngestReader.segmentFetchConcurrency(budgetLimit: 3, sharesOriginWithPartner: true, role: .companionAudio) == 1)
        #expect(HLSLiveIngestReader.segmentFetchConcurrency(budgetLimit: 4, sharesOriginWithPartner: true, role: .mainVideo) == 2)
        #expect(HLSLiveIngestReader.segmentFetchConcurrency(budgetLimit: 4, sharesOriginWithPartner: true, role: .companionAudio) == 2)

        // 2. Two-segment AES-128 batch on a 2-slot origin fills both slots with segments rather than
        // parking a speculative 3rd key request behind them.
        let keyBytes = Data((0..<16).map { UInt8($0 + 0x70) })
        let ivBytes = Data(repeating: 0, count: 15) + Data([1])
        let plaintext = TinyTransportStreamFixture.data
        let ciphertext = Self.encryptAES128CBC(plaintext, key: keyBytes, iv: ivBytes)

        let twoSegPlaylist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x00000000000000000000000000000001
        #EXTINF:2.0,
        e1.ts
        #EXTINF:2.0,
        e2.ts
        #EXT-X-ENDLIST
        """.utf8)

        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/enc.m3u8": .init(status: 200, body: twoSegPlaylist),
                "/e1.ts": .init(status: 200, body: ciphertext),
                "/e2.ts": .init(status: 200, body: ciphertext),
                "/key.bin": .init(status: 200, body: keyBytes),
            ],
            hold: ["/e1.ts", "/e2.ts"]
        ))
        defer { origin.stop() }

        let playlistURL = origin.url("/enc.m3u8")
        OriginRequestBudget.shared.setHostLimit(2, for: playlistURL)
        defer { OriginRequestBudget.shared.setHostLimit(nil, for: playlistURL) }

        let reader = HLSLiveIngestReader(playlistURL: playlistURL)
        defer { reader.close() }

        let drain = AsyncDrain(reader)
        try await waitFor {
            origin.hitCount(for: "/e1.ts") >= 1 && origin.hitCount(for: "/e2.ts") >= 1
        }

        let keyOvercommitted = try await waitFor(upTo: .milliseconds(200)) {
            origin.hitCount(for: "/key.bin") > 0
        }
        #expect(!keyOvercommitted)
        #expect(origin.hitCount(for: "/key.bin") == 0)

        origin.releaseAll()
        try await waitFor { drain.isDone }
        #expect(reader.terminalError == nil)
        #expect(drain.data == plaintext + plaintext)
        #expect(origin.hitCount(for: "/key.bin") == 1)
    }

    // MARK: - Pacer overcommit, key retry, dynamic partner coordination, and immediate cancellation

    @Test("paced origin with free concurrency slots succeeds on fetchKey and live drain when slot wait is shorter than quiet period")
    func pacedOriginDoesNotFailStartupOrFetchKey() async throws {
        let keyBytes = Data((0..<16).map { UInt8($0 + 0x31) })
        let v1 = Self.makeTSSegment(tag: 1)
        let v2 = Self.makeTSSegment(tag: 2)
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/video.m3u8": .init(status: 200, body: Self.twoSegmentVideoPlaylist),
                "/v1.ts": .init(status: 200, body: v1),
                "/v2.ts": .init(status: 200, body: v2),
                "/key.bin": .init(status: 200, body: keyBytes),
            ]
        ))
        defer { origin.stop() }

        let playlistURL = origin.url("/video.m3u8")
        let keyURL = origin.url("/key.bin")
        let budget = OriginRequestBudget.shared
        let pin = budget.pinQuietPeriodCapForTesting(5)
        defer {
            budget.setHostLimit(nil, for: playlistURL)
            pin.release()
        }
        budget.noteRefusal(for: playlistURL, status: 429, retryAfter: 5)
        #expect(budget.isPaced(playlistURL))

        let reader = HLSLiveIngestReader(playlistURL: playlistURL)
        defer { reader.close() }
        reader.budgetSlotWaitSecondsForTesting = 0.05

        let fetchedKey = try await reader.fetchKey(keyURL)
        #expect(fetchedKey == keyBytes)

        let drain = AsyncDrain(reader)
        try await waitFor { drain.isDone }
        #expect(reader.terminalError == nil)
        #expect(drain.data == v1 + v2)
    }

    @Test("segment AES-128 key fetch retries transient 503 refusal and delivers decrypted bytes")
    func segmentAES128KeyRetryRecoversOnTransientRefusal() async throws {
        let keyBytes = Data((0..<16).map { UInt8($0 + 0x45) })
        let ivBytes = Data(repeating: 0, count: 15) + Data([1])
        let plaintext = TinyTransportStreamFixture.data
        let ciphertext = Self.encryptAES128CBC(plaintext, key: keyBytes, iv: ivBytes)

        let playlist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x00000000000000000000000000000001
        #EXTINF:2.0,
        e1.ts
        #EXT-X-ENDLIST
        """.utf8)

        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/enc.m3u8": .init(status: 200, body: playlist),
                "/e1.ts": .init(status: 200, body: ciphertext),
                "/key.bin": .init(status: 200, body: keyBytes),
            ],
            queuedRoutes: [
                "/key.bin": [
                    .init(status: 503, body: Data()),
                    .init(status: 200, body: keyBytes),
                ],
            ]
        ))
        defer { origin.stop() }

        let reader = HLSLiveIngestReader(playlistURL: origin.url("/enc.m3u8"))
        defer { reader.close() }

        let drain = AsyncDrain(reader)
        try await waitFor { drain.isDone }

        #expect(reader.terminalError == nil)
        #expect(drain.data == plaintext)
        #expect(origin.hitCount(for: "/key.bin") == 2)
        #expect(reader.cachedKeyCount == 1)
    }

    @Test("cross-host master pointing to shared CDN guards serial variant and partitions multi-slot CDN symmetrically")
    func crossHostMasterSharedCDNSerialGuardAndSymmetricalPartitioning() async throws {
        let budget = OriginRequestBudget.shared

        // Subcase A: uncapped portal master -> 1-slot CDN variant suppresses eager companion fetch.
        do {
            let v1 = Self.makeTSSegment(tag: 1)
            let v2 = Self.makeTSSegment(tag: 2)
            let a1 = Self.makeTSSegment(tag: 11)
            let a2 = Self.makeTSSegment(tag: 12)
            let cdnOrigin = try #require(GatedHLSOrigin(
                routes: [
                    "/video.m3u8": .init(status: 200, body: Self.twoSegmentVideoPlaylist),
                    "/audio.m3u8": .init(status: 200, body: Self.twoSegmentAudioPlaylist),
                    "/v1.ts": .init(status: 200, body: v1),
                    "/v2.ts": .init(status: 200, body: v2),
                    "/a1.ts": .init(status: 200, body: a1),
                    "/a2.ts": .init(status: 200, body: a2),
                ],
                hold: ["/v1.ts"]
            ))
            defer { cdnOrigin.stop() }

            let crossHostMaster = Data("""
            #EXTM3U
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,AUTOSELECT=YES,URI="\(cdnOrigin.url("/audio.m3u8").absoluteString)"
            #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
            \(cdnOrigin.url("/video.m3u8").absoluteString)
            """.utf8)
            let portalOrigin = try #require(GatedHLSOrigin(
                routes: [
                    "/master.m3u8": .init(status: 200, body: crossHostMaster),
                ]
            ))
            defer { portalOrigin.stop() }

            let cdnURL = cdnOrigin.url("/video.m3u8")
            budget.setHostLimit(1, for: cdnURL)
            defer { budget.setHostLimit(nil, for: cdnURL) }

            let reader = HLSLiveIngestReader(playlistURL: portalOrigin.url("/master.m3u8"))
            defer { reader.close() }

            let mainDrain = AsyncDrain(reader)
            try await waitFor {
                cdnOrigin.hitCount(for: "/v1.ts") >= 1 && reader.companionAudioReader != nil
            }

            let audioRequestedEagerly = try await waitFor(upTo: .milliseconds(200)) {
                cdnOrigin.hitCount(for: "/audio.m3u8") > 0
            }
            #expect(!audioRequestedEagerly)
            #expect(cdnOrigin.hitCount(for: "/audio.m3u8") == 0)

            cdnOrigin.release("/v1.ts")
            try await waitFor { mainDrain.isDone }
            #expect(reader.terminalError == nil)
            #expect(mainDrain.data == v1 + v2)
            #expect(cdnOrigin.hitCount(for: "/audio.m3u8") == 0)
        }

        // Subcase B: uncapped portal master -> 2-slot CDN partitions 1 slot each, then main regains both after companion.close().
        do {
            #expect(HLSLiveIngestReader.effectiveReaderSlotLimit(
                budgetLimit: 2, sharesOriginWithPartner: true, role: .mainVideo
            ) == 1)
            #expect(HLSLiveIngestReader.effectiveReaderSlotLimit(
                budgetLimit: 2, sharesOriginWithPartner: true, role: .companionAudio
            ) == 1)

            let v1 = Self.makeTSSegment(tag: 1)
            let v2 = Self.makeTSSegment(tag: 2)
            let v3 = Self.makeTSSegment(tag: 3)
            let a1 = Self.makeTSSegment(tag: 11)
            let a2 = Self.makeTSSegment(tag: 12)
            let threeSegmentVideoPlaylist = Data("""
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:4
            #EXT-X-MEDIA-SEQUENCE:1
            #EXTINF:4.0,
            v1.ts
            #EXTINF:4.0,
            v2.ts
            #EXTINF:4.0,
            v3.ts
            #EXT-X-ENDLIST
            """.utf8)
            let cdnOrigin = try #require(GatedHLSOrigin(
                routes: [
                    "/video.m3u8": .init(status: 200, body: threeSegmentVideoPlaylist),
                    "/audio.m3u8": .init(status: 200, body: Self.twoSegmentAudioPlaylist),
                    "/v1.ts": .init(status: 200, body: v1),
                    "/v2.ts": .init(status: 200, body: v2),
                    "/v3.ts": .init(status: 200, body: v3),
                    "/a1.ts": .init(status: 200, body: a1),
                    "/a2.ts": .init(status: 200, body: a2),
                ],
                hold: ["/v1.ts", "/v2.ts", "/v3.ts", "/a1.ts", "/a2.ts"]
            ))
            defer { cdnOrigin.stop() }

            let crossHostMaster = Data("""
            #EXTM3U
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,AUTOSELECT=YES,URI="\(cdnOrigin.url("/audio.m3u8").absoluteString)"
            #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
            \(cdnOrigin.url("/video.m3u8").absoluteString)
            """.utf8)
            let portalOrigin = try #require(GatedHLSOrigin(
                routes: [
                    "/master.m3u8": .init(status: 200, body: crossHostMaster),
                ]
            ))
            defer { portalOrigin.stop() }

            let cdnURL = cdnOrigin.url("/video.m3u8")
            budget.setHostLimit(2, for: cdnURL)
            defer { budget.setHostLimit(nil, for: cdnURL) }

            let reader = HLSLiveIngestReader(playlistURL: portalOrigin.url("/master.m3u8"))
            defer { reader.close() }

            let mainDrain = AsyncDrain(reader)
            try await waitFor {
                cdnOrigin.hitCount(for: "/v1.ts") >= 1
                    && cdnOrigin.hitCount(for: "/a1.ts") >= 1
                    && reader.companionAudioReader != nil
            }

            let secondSegmentsStarted = try await waitFor(upTo: .milliseconds(200)) {
                cdnOrigin.hitCount(for: "/v2.ts") > 0 || cdnOrigin.hitCount(for: "/a2.ts") > 0
            }
            #expect(!secondSegmentsStarted)
            #expect((budget.snapshot(for: cdnURL)?.peakInflight ?? Int.max) <= 2)

            let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
            companion.close()
            cdnOrigin.release("/a1.ts")
            cdnOrigin.release("/a2.ts")
            cdnOrigin.release("/v1.ts")

            // Once companion closes, mainVideo regains both CDN slots and launches v2 and v3 together.
            try await waitFor {
                cdnOrigin.hitCount(for: "/v2.ts") >= 1 && cdnOrigin.hitCount(for: "/v3.ts") >= 1
            }
            #expect((budget.snapshot(for: cdnURL)?.peakInflight ?? Int.max) <= 2)

            cdnOrigin.releaseAll()
            try await waitFor { mainDrain.isDone }
            #expect(reader.terminalError == nil)
            #expect(mainDrain.data == v1 + v2 + v3)
            #expect((budget.snapshot(for: cdnURL)?.peakInflight ?? Int.max) <= 2)
        }
    }

    @Test("separate playlist hosts dynamically record shared media origin so both streams drain within limit")
    func separatePlaylistHostsShareMediaOriginWithinBudget() async throws {
        let v1 = Self.makeTSSegment(tag: 1)
        let v2 = Self.makeTSSegment(tag: 2)
        let v3 = Self.makeTSSegment(tag: 3)
        let v4 = Self.makeTSSegment(tag: 4)
        let a1 = Self.makeTSSegment(tag: 11)
        let a2 = Self.makeTSSegment(tag: 12)
        let a3 = Self.makeTSSegment(tag: 13)
        let a4 = Self.makeTSSegment(tag: 14)

        let mediaOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/v1.ts": .init(status: 200, body: v1),
                "/v2.ts": .init(status: 200, body: v2),
                "/v3.ts": .init(status: 200, body: v3),
                "/v4.ts": .init(status: 200, body: v4),
                "/a1.ts": .init(status: 200, body: a1),
                "/a2.ts": .init(status: 200, body: a2),
                "/a3.ts": .init(status: 200, body: a3),
                "/a4.ts": .init(status: 200, body: a4),
            ],
            hold: ["/v1.ts", "/a1.ts"]
        ))
        defer { mediaOrigin.stop() }

        let videoPlaylist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:4.0,
        \(mediaOrigin.url("/v1.ts").absoluteString)
        #EXTINF:4.0,
        \(mediaOrigin.url("/v2.ts").absoluteString)
        #EXTINF:4.0,
        \(mediaOrigin.url("/v3.ts").absoluteString)
        #EXTINF:4.0,
        \(mediaOrigin.url("/v4.ts").absoluteString)
        #EXT-X-ENDLIST
        """.utf8)
        let audioPlaylist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:4.0,
        \(mediaOrigin.url("/a1.ts").absoluteString)
        #EXTINF:4.0,
        \(mediaOrigin.url("/a2.ts").absoluteString)
        #EXTINF:4.0,
        \(mediaOrigin.url("/a3.ts").absoluteString)
        #EXTINF:4.0,
        \(mediaOrigin.url("/a4.ts").absoluteString)
        #EXT-X-ENDLIST
        """.utf8)

        let audioPlaylistOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/audio.m3u8": .init(status: 200, body: audioPlaylist),
            ]
        ))
        defer { audioPlaylistOrigin.stop() }

        let masterPlaylist = Data("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,AUTOSELECT=YES,URI="\(audioPlaylistOrigin.url("/audio.m3u8").absoluteString)"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
        video.m3u8
        """.utf8)
        let videoPlaylistOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/master.m3u8": .init(status: 200, body: masterPlaylist),
                "/video.m3u8": .init(status: 200, body: videoPlaylist),
            ]
        ))
        defer { videoPlaylistOrigin.stop() }

        let mediaURL = mediaOrigin.url("/v1.ts")
        let budget = OriginRequestBudget.shared
        budget.setHostLimit(4, for: mediaURL)
        defer { budget.setHostLimit(nil, for: mediaURL) }

        let reader = HLSLiveIngestReader(playlistURL: videoPlaylistOrigin.url("/master.m3u8"))
        defer { reader.close() }
        reader.setJoinsAtPlaylistStart(true)

        let mainDrain = AsyncDrain(reader)
        try await waitFor {
            mediaOrigin.hitCount(for: "/v1.ts") >= 1
                && mediaOrigin.hitCount(for: "/a1.ts") >= 1
                && reader.companionAudioReader != nil
        }

        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
        let audioDrain = AsyncDrain(companion)
        #expect((budget.snapshot(for: mediaURL)?.peakInflight ?? Int.max) <= 4)

        mediaOrigin.releaseAll()
        try await waitFor { mainDrain.isDone && audioDrain.isDone }

        #expect(reader.terminalError == nil)
        #expect(companion.terminalError == nil)
        #expect(mainDrain.data == v1 + v2 + v3 + v4)
        #expect(audioDrain.data == a1 + a2 + a3 + a4)
        #expect((budget.snapshot(for: mediaURL)?.peakInflight ?? Int.max) <= 4)
    }

    @Test("cancelling the last fetchKey waiter aborts budgeted slot wait immediately without releasing held slot")
    func lastWaiterFetchKeyCancellationAbortsBudgetedImmediately() async throws {
        let keyBytes = Data((0..<16).map { UInt8($0 + 0x51) })
        let keyOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/key.bin": .init(status: 200, body: keyBytes),
            ]
        ))
        defer { keyOrigin.stop() }

        let keyURL = keyOrigin.url("/key.bin")
        let budget = OriginRequestBudget.shared
        budget.setHostLimit(1, for: keyURL)
        defer { budget.setHostLimit(nil, for: keyURL) }

        let held = try #require(budget.tryAcquire(for: keyURL, label: "holder"))
        var released = false
        defer {
            if !released { budget.release(held) }
        }

        let reader = HLSLiveIngestReader(playlistURL: keyOrigin.url("/enc.m3u8"))
        defer { reader.close() }
        #expect(reader.budgetSlotWaitSecondsForTesting == nil)

        let waiter = Task { try await reader.fetchKey(keyURL) }
        try await waitFor { budget.snapshot(for: keyURL)?.waiting == 1 }

        waiter.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiter.value }
        try await waitFor {
            reader.inFlightKeyFetchCount == 0 && budget.snapshot(for: keyURL)?.waiting == 0
        }
        #expect(keyOrigin.hitCount(for: "/key.bin") == 0)
        #expect(budget.snapshot(for: keyURL)?.inflight == 1)

        budget.release(held)
        released = true
        let recovered = try await reader.fetchKey(keyURL)
        #expect(recovered == keyBytes)
        #expect(keyOrigin.hitCount(for: "/key.bin") == 1)
    }

    @Test("fast-fail 403 segment aborts sibling task parked in budgeted slot wait immediately")
    func fastFail403SegmentAbortsSiblingBudgetedWaitImmediately() async throws {
        let saturatedOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/seg1.ts": .init(status: 200, body: Self.makeTSSegment(tag: 2)),
            ]
        ))
        defer { saturatedOrigin.stop() }

        let seg1URL = saturatedOrigin.url("/seg1.ts")
        let playlist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:4.0,
        seg0.ts
        #EXTINF:4.0,
        \(seg1URL.absoluteString)
        #EXT-X-ENDLIST
        """.utf8)

        let fastFailOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/live.m3u8": .init(status: 200, body: playlist),
                "/seg0.ts": .init(status: 403, body: Data()),
            ],
            hold: ["/seg0.ts"]
        ))
        defer { fastFailOrigin.stop() }

        let budget = OriginRequestBudget.shared
        // Limit 2 allows ingestSegmentBatch to open a 2-segment window (seg0 + seg1 concurrently)
        // while holding both slots forces seg1 to park in budgeted's 30 s slot wait.
        budget.setHostLimit(2, for: seg1URL)
        defer { budget.setHostLimit(nil, for: seg1URL) }

        let held1 = try #require(budget.tryAcquire(for: seg1URL, label: "holder-1"))
        defer { budget.release(held1) }
        let held2 = try #require(budget.tryAcquire(for: seg1URL, label: "holder-2"))
        defer { budget.release(held2) }

        let reader = HLSLiveIngestReader(playlistURL: fastFailOrigin.url("/live.m3u8"))
        defer { reader.close() }
        #expect(reader.budgetSlotWaitSecondsForTesting == nil)

        let drain = AsyncDrain(reader)
        try await waitFor {
            fastFailOrigin.hitCount(for: "/seg0.ts") >= 1 && budget.snapshot(for: seg1URL)?.waiting == 1
        }

        fastFailOrigin.release("/seg0.ts")
        try await waitFor {
            drain.isDone && budget.snapshot(for: seg1URL)?.waiting == 0
        }

        #expect(reader.terminalError == .playlistUnreachable(status: 403))
        #expect(saturatedOrigin.hitCount(for: "/seg1.ts") == 0)
        #expect(budget.snapshot(for: seg1URL)?.inflight == 2)
    }

    @Test("reader.cancel() aborts ingestTask, wakes a 30s budget slot wait, and closes eager companion")
    func cancelAbortsIngestBudgetWaitAndCompanion() async throws {
        let a1 = Self.makeTSSegment(tag: 11)
        let a2 = Self.makeTSSegment(tag: 12)
        let segOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/v1.ts": .init(status: 200, body: Self.makeTSSegment(tag: 1)),
            ]
        ))
        defer { segOrigin.stop() }

        let companionOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/audio.m3u8": .init(status: 200, body: Self.liveTwoSegmentAudioPlaylist),
                "/a1.ts": .init(status: 200, body: a1),
                "/a2.ts": .init(status: 200, body: a2),
            ],
            hold: ["/a1.ts"]
        ))
        defer { companionOrigin.stop() }

        let segURL = segOrigin.url("/v1.ts")
        let videoPlaylist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:4.0,
        \(segURL.absoluteString)
        #EXT-X-ENDLIST
        """.utf8)
        let masterPlaylist = Data("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,AUTOSELECT=YES,URI="\(companionOrigin.url("/audio.m3u8").absoluteString)"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
        video.m3u8
        """.utf8)
        let masterOrigin = try #require(GatedHLSOrigin(
            routes: [
                "/master.m3u8": .init(status: 200, body: masterPlaylist),
                "/video.m3u8": .init(status: 200, body: videoPlaylist),
            ],
            hold: ["/video.m3u8"]
        ))
        defer { masterOrigin.stop() }

        let budget = OriginRequestBudget.shared
        budget.setHostLimit(1, for: segURL)
        defer { budget.setHostLimit(nil, for: segURL) }
        let held = try #require(budget.tryAcquire(for: segURL, label: "holder"))
        defer { budget.release(held) }

        let reader = HLSLiveIngestReader(playlistURL: masterOrigin.url("/master.m3u8"))
        defer { reader.close() }
        #expect(reader.budgetSlotWaitSecondsForTesting == nil)

        let drain = AsyncDrain(reader)
        try await waitFor {
            masterOrigin.hitCount(for: "/video.m3u8") >= 1
                && companionOrigin.hitCount(for: "/a1.ts") >= 1
                && reader.companionAudioReader != nil
        }
        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)

        // Release the video playlist so mainVideo parks in the real 30s OriginRequestBudget wait.
        masterOrigin.release("/video.m3u8")
        try await waitFor { budget.snapshot(for: segURL)?.waiting == 1 }

        reader.cancel()
        try await waitFor {
            reader.isIngestClosed
                && companion.isIngestClosed
                && budget.snapshot(for: segURL)?.waiting == 0
                && drain.isDone
        }
        // Idempotent second cancel preserves already-published metadata.
        reader.cancel()
        #expect(reader.upstreamTargetDuration == 4)
        #expect(reader.terminalError == nil)
        #expect(segOrigin.hitCount(for: "/v1.ts") == 0)
        #expect(budget.snapshot(for: segURL)?.inflight == 1)
    }

    @Test("makeFreshMainReader() suppresses companion audio creation on demuxed master playlists")
    func makeFreshMainReaderSuppressesCompanionAudio() async throws {
        let v1 = Self.makeTSSegment(tag: 1)
        let v2 = Self.makeTSSegment(tag: 2)
        let a1 = Self.makeTSSegment(tag: 11)
        let a2 = Self.makeTSSegment(tag: 12)
        let origin = try #require(GatedHLSOrigin(
            routes: [
                "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
                "/video.m3u8": .init(status: 200, body: Self.twoSegmentVideoPlaylist),
                "/audio.m3u8": .init(status: 200, body: Self.twoSegmentAudioPlaylist),
                "/v1.ts": .init(status: 200, body: v1),
                "/v2.ts": .init(status: 200, body: v2),
                "/a1.ts": .init(status: 200, body: a1),
                "/a2.ts": .init(status: 200, body: a2),
            ]
        ))
        defer { origin.stop() }

        let initial = HLSLiveIngestReader(playlistURL: origin.url("/master.m3u8"))
        defer { initial.close() }
        let fresh = try #require(initial.makeFreshMainReader())
        defer { fresh.close() }

        let drain = AsyncDrain(fresh)
        try await waitFor { drain.isDone }

        #expect(fresh.terminalError == nil)
        #expect(fresh.resolveSegmentFormatHint() == "mpegts")
        #expect(drain.data == v1 + v2)
        #expect(fresh.companionAudioReader == nil)
        #expect(origin.hitCount(for: "/audio.m3u8") == 0)
        #expect(origin.hitCount(for: "/a1.ts") == 0)
        #expect(origin.hitCount(for: "/a2.ts") == 0)
    }

    @Test("long batches check each distinct origin once per window decision")
    func distinctOriginsForLongBatch() {
        let root = URL(string: "https://cdn.example")!
        let segments = (0..<4096).map { root.appendingPathComponent("\($0).ts") }
        let key = URL(string: "https://keys.example/key")!
        #expect(HLSLiveIngestReader.distinctBatchOrigins(segments + [key, key]) == [segments[0], key])
    }

    @Test("a free portal slot cannot bypass a full CDN")
    func fullCDNBlocksPortalSegment() async throws {
        let bytes = Self.makeTSSegment(tag: 4)
        let cdn = try #require(GatedHLSOrigin(routes: ["/v.ts": .init(status: 200, body: bytes)]))
        defer { cdn.stop() }
        let segment = cdn.url("/v.ts")
        let playlist = Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:2
        #EXTINF:2,
        \(segment.absoluteString)
        #EXT-X-ENDLIST
        """.utf8)
        let portal = try #require(GatedHLSOrigin(routes: ["/m.m3u8": .init(status: 200, body: playlist)]))
        defer { portal.stop() }
        let url = portal.url("/m.m3u8")
        let budget = OriginRequestBudget.shared
        budget.setHostLimit(1, for: url)
        budget.setHostLimit(2, for: segment)
        defer { budget.setHostLimit(nil, for: url); budget.setHostLimit(nil, for: segment) }
        let first = try #require(budget.tryAcquire(for: segment, label: "holder"))
        defer { budget.release(first) }
        var second = budget.tryAcquire(for: segment, label: "holder")
        defer { budget.release(second) }
        let reader = HLSLiveIngestReader(playlistURL: url)
        defer { reader.close() }
        let drain = AsyncDrain(reader)
        try await waitFor { budget.snapshot(for: segment)?.waiting == 1 }
        #expect(cdn.hitCount(for: "/v.ts") == 0)
        budget.release(second)
        second = nil
        try await waitFor { drain.isDone }
        #expect(drain.data == bytes)
        #expect(budget.snapshot(for: segment)?.peakInflight == 2)
    }

    @Test("cross-host capped portal enforces concurrency ceiling across uncapped media origin")
    func crossHostCappedPortalEnforcesBudgetAcrossUncappedMediaOrigin() async throws {
        let budget = OriginRequestBudget.shared

        // Case 1: portalOrigin limit 1 (200 OK master -> uncapped mediaOrigin with AES-128 video + demuxed audio).
        do {
            let vKey = Data((0..<16).map { UInt8($0 + 0x10) })
            let aKey = Data((0..<16).map { UInt8($0 + 0x20) })
            let iv = Data(repeating: 0, count: 15) + Data([1])
            let vPlain = Self.makeTSSegment(tag: 1)
            let aPlain = Self.makeTSSegment(tag: 11)
            let vCipher = Self.encryptAES128CBC(vPlain, key: vKey, iv: iv)
            let aCipher = Self.encryptAES128CBC(aPlain, key: aKey, iv: iv)

            let encryptedVideoPlaylist = Data("""
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:4
            #EXT-X-MEDIA-SEQUENCE:1
            #EXT-X-KEY:METHOD=AES-128,URI="vkey.bin",IV=0x00000000000000000000000000000001
            #EXTINF:4.0,
            v1.ts
            #EXTINF:4.0,
            v2.ts
            #EXT-X-ENDLIST
            """.utf8)
            let encryptedAudioPlaylist = Data("""
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:2
            #EXT-X-MEDIA-SEQUENCE:1
            #EXT-X-KEY:METHOD=AES-128,URI="akey.bin",IV=0x00000000000000000000000000000001
            #EXTINF:2.0,
            a1.ts
            #EXTINF:2.0,
            a2.ts
            #EXT-X-ENDLIST
            """.utf8)

            let mediaOrigin = try #require(GatedHLSOrigin(
                routes: [
                    "/video.m3u8": .init(status: 200, body: encryptedVideoPlaylist),
                    "/audio.m3u8": .init(status: 200, body: encryptedAudioPlaylist),
                    "/vkey.bin": .init(status: 200, body: vKey),
                    "/akey.bin": .init(status: 200, body: aKey),
                    "/v1.ts": .init(status: 200, body: vCipher),
                    "/v2.ts": .init(status: 200, body: vCipher),
                    "/a1.ts": .init(status: 200, body: aCipher),
                    "/a2.ts": .init(status: 200, body: aCipher),
                ],
                hold: ["/v1.ts", "/a1.ts"]
            ))
            defer { mediaOrigin.stop() }

            let crossHostMaster = Data("""
            #EXTM3U
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,AUTOSELECT=YES,URI="\(mediaOrigin.url("/audio.m3u8").absoluteString)"
            #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
            \(mediaOrigin.url("/video.m3u8").absoluteString)
            """.utf8)
            let portalOrigin = try #require(GatedHLSOrigin(
                routes: [
                    "/master.m3u8": .init(status: 200, body: crossHostMaster),
                ]
            ))
            defer { portalOrigin.stop() }

            let masterURL = portalOrigin.url("/master.m3u8")
            budget.setHostLimit(1, for: masterURL)
            defer { budget.setHostLimit(nil, for: masterURL) }

            #expect(!HLSLiveIngestReader.allowsSpeculativeKeyOverlap(
                credentialOriginURL: masterURL,
                readerOriginURL: mediaOrigin.url("/audio.m3u8"),
                segmentURL: mediaOrigin.url("/a1.ts"),
                keyURL: mediaOrigin.url("/akey.bin")
            ))

            let reader = HLSLiveIngestReader(playlistURL: masterURL)
            defer { reader.close() }

            let mainDrain = AsyncDrain(reader)
            try await waitFor {
                mediaOrigin.hitCount(for: "/v1.ts") == 1 && reader.companionAudioReader != nil
            }
            let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)

            // Start companion draining concurrently; it must park on the 1-slot portalOrigin budget
            // while v1.ts is held, and mainVideo must not start v2.ts or vkey.bin.
            let audioDrain = AsyncDrain(companion)
            try await waitFor { budget.snapshot(for: masterURL)?.waiting == 1 }

            let overlappedWhileV1Held = try await waitFor(upTo: .milliseconds(200)) {
                mediaOrigin.hitCount(for: "/v2.ts") > 0
                    || mediaOrigin.hitCount(for: "/vkey.bin") > 0
                    || mediaOrigin.hitCount(for: "/audio.m3u8") > 0
                    || mediaOrigin.hitCount(for: "/a1.ts") > 0
                    || mediaOrigin.hitCount(for: "/akey.bin") > 0
            }
            #expect(!overlappedWhileV1Held)
            #expect(mediaOrigin.hitCount(for: "/v2.ts") == 0)
            #expect(mediaOrigin.hitCount(for: "/vkey.bin") == 0)
            #expect(mediaOrigin.hitCount(for: "/audio.m3u8") == 0)

            mediaOrigin.release("/v1.ts")
            try await waitFor { mediaOrigin.hitCount(for: "/a1.ts") == 1 }

            // While companionAudio holds a1.ts, it must not speculatively overlap akey.bin or a2.ts.
            let audioOverlappedWhileA1Held = try await waitFor(upTo: .milliseconds(200)) {
                mediaOrigin.hitCount(for: "/akey.bin") > 0 || mediaOrigin.hitCount(for: "/a2.ts") > 0
            }
            #expect(!audioOverlappedWhileA1Held)
            #expect(mediaOrigin.hitCount(for: "/akey.bin") == 0)
            #expect(mediaOrigin.hitCount(for: "/a2.ts") == 0)

            mediaOrigin.release("/a1.ts")
            try await waitFor { mainDrain.isDone && audioDrain.isDone }

            #expect(reader.terminalError == nil)
            #expect(companion.terminalError == nil)
            #expect(mainDrain.data == vPlain + vPlain)
            #expect(audioDrain.data == aPlain + aPlain)
            #expect(mediaOrigin.hitCount(for: "/vkey.bin") == 1)
            #expect(mediaOrigin.hitCount(for: "/akey.bin") == 1)
            #expect(budget.snapshot(for: masterURL)?.peakInflight == 1)
        }

        // Case 2: portalOrigin limit 2 partitions 1 slot each to mainVideo and companionAudio,
        // keeps peakInflight <= 2, and returns both slots to mainVideo once companion closes.
        do {
            let v1 = Self.makeTSSegment(tag: 1)
            let v2 = Self.makeTSSegment(tag: 2)
            let v3 = Self.makeTSSegment(tag: 3)
            let a1 = Self.makeTSSegment(tag: 11)
            let a2 = Self.makeTSSegment(tag: 12)
            let threeSegmentVideoPlaylist = Data("""
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:4
            #EXT-X-MEDIA-SEQUENCE:1
            #EXTINF:4.0,
            v1.ts
            #EXTINF:4.0,
            v2.ts
            #EXTINF:4.0,
            v3.ts
            #EXT-X-ENDLIST
            """.utf8)
            let mediaOrigin = try #require(GatedHLSOrigin(
                routes: [
                    "/video.m3u8": .init(status: 200, body: threeSegmentVideoPlaylist),
                    "/audio.m3u8": .init(status: 200, body: Self.twoSegmentAudioPlaylist),
                    "/v1.ts": .init(status: 200, body: v1),
                    "/v2.ts": .init(status: 200, body: v2),
                    "/v3.ts": .init(status: 200, body: v3),
                    "/a1.ts": .init(status: 200, body: a1),
                    "/a2.ts": .init(status: 200, body: a2),
                ],
                hold: ["/v1.ts", "/v2.ts", "/v3.ts", "/a1.ts", "/a2.ts"]
            ))
            defer { mediaOrigin.stop() }

            let crossHostMaster = Data("""
            #EXTM3U
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,AUTOSELECT=YES,URI="\(mediaOrigin.url("/audio.m3u8").absoluteString)"
            #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
            \(mediaOrigin.url("/video.m3u8").absoluteString)
            """.utf8)
            let portalOrigin = try #require(GatedHLSOrigin(
                routes: [
                    "/master.m3u8": .init(status: 200, body: crossHostMaster),
                ]
            ))
            defer { portalOrigin.stop() }

            let masterURL = portalOrigin.url("/master.m3u8")
            budget.setHostLimit(2, for: masterURL)
            defer { budget.setHostLimit(nil, for: masterURL) }

            let reader = HLSLiveIngestReader(playlistURL: masterURL)
            defer { reader.close() }

            let mainDrain = AsyncDrain(reader)
            try await waitFor {
                mediaOrigin.hitCount(for: "/v1.ts") >= 1
                    && mediaOrigin.hitCount(for: "/a1.ts") >= 1
                    && reader.companionAudioReader != nil
            }

            let secondSegmentsStarted = try await waitFor(upTo: .milliseconds(200)) {
                mediaOrigin.hitCount(for: "/v2.ts") > 0 || mediaOrigin.hitCount(for: "/a2.ts") > 0
            }
            #expect(!secondSegmentsStarted)
            #expect((budget.snapshot(for: masterURL)?.peakInflight ?? Int.max) <= 2)

            let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
            companion.close()
            mediaOrigin.release("/a1.ts")
            mediaOrigin.release("/a2.ts")
            mediaOrigin.release("/v1.ts")

            try await waitFor {
                mediaOrigin.hitCount(for: "/v2.ts") >= 1 && mediaOrigin.hitCount(for: "/v3.ts") >= 1
            }
            #expect((budget.snapshot(for: masterURL)?.peakInflight ?? Int.max) <= 2)

            mediaOrigin.releaseAll()
            try await waitFor { mainDrain.isDone }
            #expect(reader.terminalError == nil)
            #expect(mainDrain.data == v1 + v2 + v3)
            #expect((budget.snapshot(for: masterURL)?.peakInflight ?? Int.max) <= 2)
        }
    }

    @Test("single-slot admission timeout is shorter than retry/format budgets and retries initial startup, refresh, segment, and key fetches")
    func singleSlotContentionRetriesAcrossStartupRefreshSegmentAndKey() async throws {
        // 1. Shipped budgetSlotWaitSeconds must fit inside unreachableRetryBudget (12 s) and formatResolveTimeout (30 s).
        #expect(HLSLiveIngestReader.budgetSlotWaitSeconds <= HLSLiveIngestReader.unreachableRetryBudget)
        #expect(HLSLiveIngestReader.budgetSlotWaitSeconds < 30)

        // 2. Exercise contention across ALL FOUR ingest phases (startup playlist, segment fetch, AES-128 key fetch,
        // and live refreshMediaPlaylist) using separate 1-slot origins so each phase's retry loop is proven non-vacuously.
        let v1 = Self.makeTSSegment(tag: 31)
        let v2 = Self.makeTSSegment(tag: 32)
        let keyBytes = Data((0..<16).map { UInt8($0 + 0x20) })
        let iv1 = Data(repeating: 0, count: 15) + Data([1])
        let iv2 = Data(repeating: 0, count: 15) + Data([2])
        let c1 = Self.encryptAES128CBC(v1, key: keyBytes, iv: iv1)
        let c2 = Self.encryptAES128CBC(v2, key: keyBytes, iv: iv2)

        let segCDN = try #require(GatedHLSOrigin(routes: [
            "/v1.ts": .init(status: 200, body: c1),
            "/v2.ts": .init(status: 200, body: c2),
        ]))
        defer { segCDN.stop() }

        let keyCDN = try #require(GatedHLSOrigin(routes: [
            "/k1.key": .init(status: 200, body: keyBytes),
        ]))
        defer { keyCDN.stop() }

        let livePlaylist1 = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:1
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-KEY:METHOD=AES-128,URI="\(keyCDN.url("/k1.key").absoluteString)",IV=0x00000000000000000000000000000001
        #EXTINF:1.0,
        \(segCDN.url("/v1.ts").absoluteString)
        """.utf8)
        let livePlaylist2 = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:1
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-KEY:METHOD=AES-128,URI="\(keyCDN.url("/k1.key").absoluteString)",IV=0x00000000000000000000000000000001
        #EXTINF:1.0,
        \(segCDN.url("/v1.ts").absoluteString)
        #EXT-X-KEY:METHOD=AES-128,URI="\(keyCDN.url("/k1.key").absoluteString)",IV=0x00000000000000000000000000000002
        #EXTINF:1.0,
        \(segCDN.url("/v2.ts").absoluteString)
        #EXT-X-ENDLIST
        """.utf8)

        let playlistOrigin = try #require(GatedHLSOrigin(routes: [
            "/media.m3u8": .init(status: 200, body: livePlaylist1),
        ]))
        defer { playlistOrigin.stop() }

        let mediaURL = playlistOrigin.url("/media.m3u8")
        let segURL = segCDN.url("/v1.ts")
        let keyURL = keyCDN.url("/k1.key")
        let budget = OriginRequestBudget.shared
        budget.setHostLimit(1, for: mediaURL)
        budget.setHostLimit(1, for: segURL)
        budget.setHostLimit(1, for: keyURL)
        defer {
            budget.setHostLimit(nil, for: mediaURL)
            budget.setHostLimit(nil, for: segURL)
            budget.setHostLimit(nil, for: keyURL)
        }

        // Pre-saturate playlistOrigin (Phase 1), segCDN (Phase 2), and keyCDN (Phase 3).
        var heldPlaylist = budget.tryAcquire(for: mediaURL, label: "startup-holder")
        var heldSeg = budget.tryAcquire(for: segURL, label: "segment-holder")
        var heldKey = budget.tryAcquire(for: keyURL, label: "key-holder")
        defer {
            budget.release(heldPlaylist)
            budget.release(heldSeg)
            budget.release(heldKey)
        }

        let reader = HLSLiveIngestReader(playlistURL: mediaURL)
        defer { reader.close() }
        reader.budgetSlotWaitSecondsForTesting = 0.08
        let drain = AsyncDrain(reader)

        // Phase 1: startup fetchInitialPlaylist contention timeout + retry.
        try await waitFor { playlistOrigin.hitCount(for: "/media.m3u8") == 0 && budget.snapshot(for: mediaURL)?.waiting == 1 }
        _ = try await waitFor(upTo: .milliseconds(180)) { drain.isDone }
        #expect(!drain.isDone, "reader died on startup playlist admission timeout instead of retrying")
        budget.release(heldPlaylist)
        heldPlaylist = nil

        // Phase 2: fetchSegment contention timeout + retry (heldSeg still holds segCDN's sole slot).
        try await waitFor { playlistOrigin.hitCount(for: "/media.m3u8") >= 1 && budget.snapshot(for: segURL)?.waiting == 1 }
        _ = try await waitFor(upTo: .milliseconds(180)) { drain.isDone }
        #expect(!drain.isDone, "reader died on segment admission timeout instead of retrying")
        budget.release(heldSeg)
        heldSeg = nil

        // Phase 3: fetchKeyForSegment contention timeout + retry (heldKey still holds keyCDN's sole slot;
        // hostLimit=1 disables speculative key overlap so key fetch runs strictly after /v1.ts completes).
        try await waitFor { segCDN.hitCount(for: "/v1.ts") == 1 && budget.snapshot(for: keyURL)?.waiting == 1 }
        _ = try await waitFor(upTo: .milliseconds(180)) { drain.isDone }
        #expect(!drain.isDone, "reader died on AES-128 key admission timeout instead of retrying")

        // Release heldKey so Phase 3's key fetch (which also acquires parent mediaURL) completes,
        // v1 commits to the FIFO, and Poll #2 sees no new segments and enters its 1s refresh sleep.
        budget.release(heldKey)
        heldKey = nil
        try await waitFor {
            drain.data == v1
                && playlistOrigin.hitCount(for: "/media.m3u8") >= 2
                && budget.snapshot(for: mediaURL)?.inflight == 0
        }

        // Re-saturate playlistOrigin during the 1s sleep so Phase 4 (refreshMediaPlaylist Poll #3)
        // hits contention timeout + retry.
        heldPlaylist = budget.tryAcquire(for: mediaURL, label: "refresh-holder")
        #expect(heldPlaylist != nil)

        // Phase 4: refreshMediaPlaylist contention timeout + retry after v1 is committed to FIFO.
        try await waitFor { budget.snapshot(for: mediaURL)?.waiting == 1 }
        _ = try await waitFor(upTo: .milliseconds(180)) { drain.isDone }
        #expect(!drain.isDone, "reader died on refreshMediaPlaylist admission timeout instead of retrying")

        playlistOrigin.setRoute("/media.m3u8", status: 200, body: livePlaylist2)
        budget.release(heldPlaylist)
        heldPlaylist = nil

        try await waitFor { drain.isDone }
        #expect(reader.terminalError == nil)
        #expect(drain.data == v1 + v2)
        #expect(budget.snapshot(for: mediaURL)?.peakInflight == 1)
        #expect(budget.snapshot(for: segURL)?.peakInflight == 1)
        #expect(budget.snapshot(for: keyURL)?.peakInflight == 1)
    }

    @Test("cross-host blocked video CDN fetch leaves capped portal slot free for companion playlist refresh")
    func crossHostBlockedVideoSegmentLeavesPortalSlotFreeForCompanionRefresh() async throws {
        let v1 = Self.makeTSSegment(tag: 41)
        let videoPlaylist = Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:2
        #EXTINF:2,
        v1.ts
        #EXT-X-ENDLIST
        """.utf8)
        let videoCDN = try #require(GatedHLSOrigin(routes: [
            "/video.m3u8": .init(status: 200, body: videoPlaylist),
            "/v1.ts": .init(status: 200, body: v1),
        ]))
        defer { videoCDN.stop() }

        let portalURL = URL(string: "http://127.0.0.1:65531/master.m3u8")!
        let videoPlaylistURL = videoCDN.url("/video.m3u8")
        let budget = OriginRequestBudget.shared
        budget.setHostLimit(1, for: portalURL)
        budget.setHostLimit(1, for: videoPlaylistURL)
        defer {
            budget.setHostLimit(nil, for: portalURL)
            budget.setHostLimit(nil, for: videoPlaylistURL)
        }

        // Saturate portal before starting a cross-host reader whose credentialOrigin is portalURL.
        let portalHold = try #require(budget.tryAcquire(for: portalURL, label: "portal-saturator"))
        var activePortalHold: OriginRequestBudget.Ticket? = portalHold
        defer { budget.release(activePortalHold) }

        let reader = HLSLiveIngestReader(
            playlistURL: videoPlaylistURL,
            httpHeaders: [:],
            role: .mainVideo,
            credentialOrigin: portalURL
        )
        defer { reader.close() }
        let mainDrain = AsyncDrain(reader)

        // Sequential acquisition grabs videoCDN's only slot first and holds it idle while parked on portalURL.
        try await waitFor {
            budget.snapshot(for: portalURL)?.waiting == 1
        }
        #expect(budget.snapshot(for: videoPlaylistURL)?.inflight == 0,
                "cross-host ingest fetch held videoCDN slot idle while parked waiting on portal")

        budget.release(activePortalHold)
        activePortalHold = nil
        try await waitFor { mainDrain.isDone }
        #expect(mainDrain.data == v1)
    }

    @Test("unstarted companion does not halve mainVideo join window and shared AES-128 key fetches once per tune")
    func unstartedCompanionDoesNotHalveMainVideoWindowAndSharedKeyFetchesOncePerTune() async throws {
        // 1. Paced 4-slot origin skips eager companion start; mainVideo must keep all 4 slots until companion starts.
        let vSeg = Self.makeTSSegment(tag: 51)
        let aSeg = Self.makeTSSegment(tag: 52)
        let fourVideoPlaylist = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:2.0,
        v1.ts
        #EXTINF:2.0,
        v2.ts
        #EXTINF:2.0,
        v3.ts
        #EXTINF:2.0,
        v4.ts
        #EXT-X-ENDLIST
        """.utf8)
        let audioPortal = try #require(GatedHLSOrigin(routes: [
            "/audio.m3u8": .init(status: 200, body: Self.twoSegmentAudioPlaylist),
            "/a1.ts": .init(status: 200, body: aSeg),
            "/a2.ts": .init(status: 200, body: aSeg),
        ]))
        defer { audioPortal.stop() }

        let crossMaster = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,AUTOSELECT=YES,URI="\(audioPortal.url("/audio.m3u8").absoluteString)"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
        /video.m3u8
        """.utf8)
        let mediaCDN = try #require(GatedHLSOrigin(
            routes: [
                "/master.m3u8": .init(status: 200, body: crossMaster),
                "/video.m3u8": .init(status: 200, body: fourVideoPlaylist),
                "/v1.ts": .init(status: 200, body: vSeg),
                "/v2.ts": .init(status: 200, body: vSeg),
                "/v3.ts": .init(status: 200, body: vSeg),
                "/v4.ts": .init(status: 200, body: vSeg),
            ],
            hold: ["/v1.ts", "/v2.ts", "/v3.ts", "/v4.ts"]
        ))
        defer {
            mediaCDN.releaseAll()
            mediaCDN.stop()
        }

        let audioPortalURL = audioPortal.url("/audio.m3u8")
        let mediaCDNURL = mediaCDN.url("/master.m3u8")
        let budget = OriginRequestBudget.shared
        budget.setHostLimit(1, for: audioPortalURL)
        budget.setHostLimit(4, for: mediaCDNURL)
        defer {
            budget.setHostLimit(nil, for: audioPortalURL)
            budget.setHostLimit(nil, for: mediaCDNURL)
        }

        let pacedReader = HLSLiveIngestReader(playlistURL: mediaCDNURL)
        pacedReader.setJoinsAtPlaylistStart(true)
        defer { pacedReader.close() }
        let pacedDrain = AsyncDrain(pacedReader)
        try await waitFor {
            mediaCDN.hitCount(for: "/v1.ts") >= 1
                && mediaCDN.hitCount(for: "/v2.ts") >= 1
                && mediaCDN.hitCount(for: "/v3.ts") >= 1
                && mediaCDN.hitCount(for: "/v4.ts") >= 1
        }
        #expect(audioPortal.hitCount(for: "/audio.m3u8") == 0)
        mediaCDN.releaseAll()
        try await waitFor { pacedDrain.isDone }

        // 2. Tune-scoped AES-128 key cache: mainVideo + companionAudio + makeFreshMainReader() sharing /shared.key hit it once.
        let keyBytes = Data((0..<16).map { UInt8($0 + 0x40) })
        let iv = Data(repeating: 0, count: 15) + Data([1])
        let vCipher = Self.encryptAES128CBC(vSeg, key: keyBytes, iv: iv)
        let aCipher = Self.encryptAES128CBC(aSeg, key: keyBytes, iv: iv)
        let encVideo = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-KEY:METHOD=AES-128,URI="shared.key",IV=0x00000000000000000000000000000001
        #EXTINF:2.0,
        ev1.ts
        #EXT-X-ENDLIST
        """.utf8)
        let encAudio = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-KEY:METHOD=AES-128,URI="shared.key",IV=0x00000000000000000000000000000001
        #EXTINF:2.0,
        ea1.ts
        #EXT-X-ENDLIST
        """.utf8)
        let keyOrigin = try #require(GatedHLSOrigin(routes: [
            "/master.m3u8": .init(status: 200, body: Self.demuxedMasterPlaylist),
            "/video.m3u8": .init(status: 200, body: encVideo),
            "/audio.m3u8": .init(status: 200, body: encAudio),
            "/shared.key": .init(status: 200, body: keyBytes),
            "/ev1.ts": .init(status: 200, body: vCipher),
            "/ea1.ts": .init(status: 200, body: aCipher),
        ]))
        defer { keyOrigin.stop() }

        let mainEnc = HLSLiveIngestReader(playlistURL: keyOrigin.url("/master.m3u8"))
        defer { mainEnc.close() }
        let mainEncDrain = AsyncDrain(mainEnc)
        try await waitFor { mainEncDrain.isDone && mainEnc.companionAudioReader != nil }
        let compEnc = try #require(mainEnc.companionAudioReader as? HLSLiveIngestReader)
        let compEncDrain = AsyncDrain(compEnc)
        try await waitFor { compEncDrain.isDone }

        let reopenedEnc = try #require(mainEnc.makeFreshMainReader())
        defer { reopenedEnc.close() }
        let reopenedDrain = AsyncDrain(reopenedEnc)
        try await waitFor { reopenedDrain.isDone }

        #expect(mainEncDrain.data == vSeg)
        #expect(compEncDrain.data == aSeg)
        #expect(reopenedDrain.data == vSeg)
        #expect(keyOrigin.hitCount(for: "/shared.key") == 1)
    }
}
