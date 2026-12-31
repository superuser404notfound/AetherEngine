import Testing
import Foundation
@testable import AetherEngine

/// A live stream read straight off its URL (an IPTV panel's continuous MPEG-TS form of a channel)
/// and refused for a while, as a connection-limited panel refuses an account's requests with 509
/// while another device holds its last slot, keeps its session: the reader asks again on a short,
/// steady wait until it is served, the refusals arm no pacer, and a refused open is the origin's
/// answer, typed, rather than a minute of the same request.
///
/// The loopback cases run with the reconnect backoff scaled down, the way the other reader suites
/// do, and are judged by what came through and how many requests it took; the give-up case's only
/// wall-clock check is a lower bound (time spent >= budget) that a slow runner can only satisfy.
/// Scale and budget go to each reader at init: process-wide hooks raced between these tests, which
/// run in parallel, and handed one test's one-second budget to its neighbour.
/// The wait itself is a pure rule, tested as one.
@Suite("Live stream reader rides out refusals", .offCooperativePool, .timeLimit(.minutes(3)))
struct LiveStreamRefusalRetryTests {

    // MARK: - Loopback origin

    /// One HTTP/1.1 response per connection (Connection: close), scripted per request.
    private final class ScriptedOrigin: @unchecked Sendable {
        struct Response {
            var status: Int
            var headers: [String: String] = [:]
            var body = Data()
            var contentType = "video/mp2t"
            /// Write only this much of `body`, wait `holdBeforeCut`, then close: a connection that
            /// breaks mid-response (the declared length stays the whole body's).
            var cutAfter: Int? = nil
            var holdBeforeCut: TimeInterval = 0
        }

        let port: UInt16
        private let listener: LoopbackListener
        private let respond: @Sendable (_ index: Int) -> Response
        private let lock = NSLock()
        private var count = 0

        /// `respond` gets how many requests came before this one.
        init?(respond: @escaping @Sendable (_ index: Int) -> Response) {
            self.respond = respond
            guard let listener = LoopbackListener(backlog: 16) else { return nil }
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

        func stop() {
            listener.stop()
        }

        var requestCount: Int {
            lock.withLock { count }
        }

        var url: URL {
            URL(string: "http://127.0.0.1:\(port)/live/user/pass/1.ts")!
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
            let index: Int = lock.withLock {
                count += 1
                return count - 1
            }
            let response = respond(index)
            var header = "HTTP/1.1 \(response.status) \(response.status == 200 ? "OK" : "Status")\r\n"
            header += "Content-Type: \(response.contentType)\r\n"
            for (field, value) in response.headers {
                header += "\(field): \(value)\r\n"
            }
            header += "Content-Length: \(response.body.count)\r\nConnection: close\r\n\r\n"
            _ = header.withCString { write(conn, $0, strlen($0)) }
            response.body.withUnsafeBytes { raw in
                let end = min(raw.count, response.cutAfter ?? raw.count)
                var offset = 0
                while offset < end {
                    let n = write(conn, raw.baseAddress!.advanced(by: offset), end - offset)
                    guard n > 0 else { return }
                    offset += n
                }
            }
            if response.cutAfter != nil, response.holdBeforeCut > 0 {
                Thread.sleep(forTimeInterval: response.holdBeforeCut)
            }
        }
    }

    /// Valid sync bytes at 188-byte cadence, enough to be read in several reader calls.
    private static func streamBytes(count packets: Int) -> Data {
        var data = Data(capacity: packets * 188)
        for packet in 0..<packets {
            var ts = [UInt8](repeating: UInt8(truncatingIfNeeded: packet), count: 188)
            ts[0] = 0x47
            data.append(contentsOf: ts)
        }
        return data
    }

    private static func makeLiveReader(
        _ url: URL, label: String = "live", backoffScale: Double = 0.02,
        refusalBudget: TimeInterval = AVIOReader.liveRefusalRetryBudget
    ) -> AVIOReader {
        AVIOReader(url: url, label: label, prefetchEnabled: true, isLive: true,
                   backoffScale: backoffScale, liveRefusalRetryBudget: refusalBudget)
    }

    /// Reads until `expectedBytes` have come through or the reader fails; the bytes, and the code
    /// the read ended with when it did not deliver them. The last read asks only for what is left: a
    /// reader that already prefetched the next connection hands over a whole 64 KB, and on a loaded
    /// runner that overshot `chunk.count * 16` with no failure (CI, 2026-11-21).
    private static func drain(_ reader: AVIOReader, expectedBytes: Int) -> (bytes: Int, failure: Int32?) {
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
        defer { buf.deallocate() }
        var total = 0
        while total < expectedBytes {
            let n = reader.read(into: buf, size: Int32(min(64 * 1024, expectedBytes - total)))
            if n <= 0 { return (total, n) }
            total += Int(n)
        }
        return (total, nil)
    }

    // MARK: - The wait

    @Test("the wait is a second, or the origin's Retry-After up to five seconds")
    func waitIsASecondOrTheRetryAfterUpToFive() {
        #expect(AVIOReader.liveRefusalWait(retryAfter: 0) == 1)
        #expect(AVIOReader.liveRefusalWait(retryAfter: 0.3) == 1)
        #expect(AVIOReader.liveRefusalWait(retryAfter: 2) == 2)
        #expect(AVIOReader.liveRefusalWait(retryAfter: 5) == 5)
        #expect(AVIOReader.liveRefusalWait(retryAfter: 30) == 5)
    }

    // MARK: - The stream

    @Test("a stream refused mid-session is asked for again until it is served, and arms no pacer")
    func refusedMidStreamIsRetriedUntilServed() throws {
        let first = Self.streamBytes(count: 400)
        let second = Self.streamBytes(count: 400)
        let refusals = 3
        let origin = try #require(ScriptedOrigin { index in
            switch index {
            case 0: return .init(status: 200, body: first)
            case 1...refusals: return .init(status: 509)
            default: return .init(status: 200, body: second)
            }
        })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let drained = Self.drain(reader, expectedBytes: first.count + second.count)

        #expect(drained.failure == nil)
        #expect(drained.bytes >= first.count + second.count)
        // The first body, the refusals, and the body that followed them: nothing was given up on
        // and nothing asked twice over.
        #expect(origin.requestCount >= refusals + 2)
        // The refusals armed no pacer and lowered no budget: the books hold no refusal for this
        // origin (a witness stamp carries no count).
        let books = OriginRequestBudget.shared.snapshot(for: origin.url)
        #expect((books?.refusals ?? 0) == 0)
        #expect(books?.limit == nil)
        #expect(!OriginRequestBudget.shared.isPaced(origin.url))
    }

    @Test("a stream refused for longer than the budget ends as a read error")
    func refusedPastTheBudgetGivesUp() throws {
        let budget: TimeInterval = 1
        let first = Self.streamBytes(count: 400)
        let origin = try #require(ScriptedOrigin { index in
            index == 0 ? .init(status: 200, body: first) : .init(status: 509)
        })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url, refusalBudget: budget)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let started = DispatchTime.now()
        let drained = Self.drain(reader, expectedBytes: first.count + 1)
        let spent = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9

        #expect(drained.bytes == first.count)
        #expect(drained.failure == FFmpegErr.eio)
        // Given up only once the budget ran out: the old count-based ladder's six attempts at this
        // pace end in a fraction of it. A slow runner only lengthens this, so it bounds nothing
        // from above; how many requests fit in the second is the runner's business, not the rule's.
        #expect(spent >= budget, "gave up after \(spent) s")
        #expect(origin.requestCount - 1 >= 2, "\(origin.requestCount - 1) refused attempts")
    }

    // MARK: - Connections that end after real data (AE#1520)

    @Test("a dead channel that answers with the same bytes every time is paced and given up on")
    func sameBytesEveryTimeGivesUp() throws {
        let tail = Self.streamBytes(count: 1089)
        let origin = try #require(ScriptedOrigin { _ in .init(status: 200, body: tail) })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url, backoffScale: 0.001)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let drained = Self.drain(reader, expectedBytes: tail.count * 200)

        #expect(drained.failure == FFmpegErr.eio)
        #expect(origin.requestCount < 40, "\(origin.requestCount) requests")
    }

    @Test("a dead channel on a server that answers slowly is given up on too")
    func sameBytesSlowlyGivesUp() throws {
        let tail = Self.streamBytes(count: 1089)
        // Six answers a second at most, so the rule of ten within a second never applies.
        let origin = try #require(ScriptedOrigin { _ in
            Thread.sleep(forTimeInterval: 0.15)
            return .init(status: 200, body: tail)
        })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url, backoffScale: 0.001)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let drained = Self.drain(reader, expectedBytes: tail.count * 100)

        #expect(drained.failure == FFmpegErr.eio)
        #expect(origin.requestCount < 40, "\(origin.requestCount) requests")
    }

    @Test("a dead channel stays reconnecting between the waits, and one that comes back reads as delivering")
    func repeatedAnswersAreNoRecovery() throws {
        let tail = Self.streamBytes(count: 1089)
        let phases = Phases()
        // Fifteen of the same: ten until the rule applies, then a few waits. Then the channel is back.
        let origin = try #require(ScriptedOrigin { index in
            var body = tail
            if index >= 15 { body[1] = 0x55 }
            return .init(status: 200, body: body)
        })
        defer { origin.stop() }
        // Long enough that a busy runner still finds the window empty: only that read reports the outage.
        let reader = Self.makeLiveReader(origin.url, backoffScale: 0.02)
        reader.onNetworkPhaseChanged = { phases.append($0) }
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let drained = Self.drain(reader, expectedBytes: tail.count * 16)

        #expect(drained.failure == nil)
        #expect(phases.all == [.flowing, .reconnecting, .flowing])
    }

    private final class Phases: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [ReaderNetworkPhase] = []
        func append(_ phase: ReaderNetworkPhase) { lock.withLock { seen.append(phase) } }
        var all: [ReaderNetworkPhase] { lock.withLock { seen } }
    }

    @Test("a looped clip longer than a dead channel's tail keeps playing")
    func longerLoopKeepsGoing() throws {
        let clip = Self.streamBytes(count: 3_000)   // 564 KB
        let origin = try #require(ScriptedOrigin { _ in
            Thread.sleep(forTimeInterval: 0.15)
            return .init(status: 200, body: clip)
        })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url, backoffScale: 0.001)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let drained = Self.drain(reader, expectedBytes: clip.count * 40)

        #expect(drained.failure == nil)
        #expect(drained.bytes == clip.count * 40)
    }

    @Test("a source that closes often but sends something new keeps its session")
    func newBytesEveryTimeKeepsGoing() throws {
        let body = Self.streamBytes(count: 400)
        let origin = try #require(ScriptedOrigin { index in
            var fresh = body
            fresh[1] = UInt8(truncatingIfNeeded: index)
            return .init(status: 200, body: fresh)
        })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url, backoffScale: 0.02)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        // Sixty in a row, far more than the ladder has tries.
        let drained = Self.drain(reader, expectedBytes: body.count * 60)

        #expect(drained.failure == nil)
        #expect(drained.bytes == body.count * 60)
    }

    // MARK: - The open

    @Test("a live open the origin refuses fails typed with its status at once")
    func refusedOpenFailsTyped() throws {
        let origin = try #require(ScriptedOrigin { _ in .init(status: 509) })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url)
        defer { reader.markClosed(); reader.close() }

        let failure = #expect(throws: AVIOReaderError.self) { try reader.open() }
        #expect(failure == .httpStatus(509))
        // The one request, not the read loop's ladder on the same one.
        #expect(origin.requestCount == 1)
    }

    @Test("a live open answered with a server error is asked once more and plays when served")
    func serverErrorAtOpenIsAskedOnceMore() throws {
        let body = Self.streamBytes(count: 400)
        let origin = try #require(ScriptedOrigin { index in
            index == 0 ? .init(status: 502) : .init(status: 200, body: body)
        })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let drained = Self.drain(reader, expectedBytes: body.count)
        #expect(drained.failure == nil)
        #expect(drained.bytes >= body.count)
    }

    @Test("a live open answered with a server error twice fails typed with its status")
    func serverErrorTwiceAtOpenFailsTyped() throws {
        let origin = try #require(ScriptedOrigin { _ in .init(status: 500) })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url)
        defer { reader.markClosed(); reader.close() }

        let failure = #expect(throws: AVIOReaderError.self) { try reader.open() }
        #expect(failure == .httpStatus(500))
        #expect(origin.requestCount == 2)
    }

    @Test("a live open answered 403 fails typed too")
    func forbiddenOpenFailsTyped() throws {
        let origin = try #require(ScriptedOrigin { _ in .init(status: 403) })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url)
        defer { reader.markClosed(); reader.close() }

        let failure = #expect(throws: AVIOReaderError.self) { try reader.open() }
        #expect(failure == .httpStatus(403))
        #expect(origin.requestCount == 1)
    }

    // MARK: - A refusal served as text (AE#925)

    private static let capNotice = Data(
        "CONNECTION LIMIT REACHED\nThis account is already streaming on another device.\nStop the other stream and try again.\n".utf8)

    private static func capRefusal() -> ScriptedOrigin.Response {
        .init(status: 200, body: capNotice, contentType: "text/plain; charset=utf-8")
    }

    private static func response(status: Int = 200, _ headers: [String: String]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "http://panel.example/live/u/p/1.ts")!, statusCode: status,
                        httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    /// Reads exactly `count` bytes, or what came before the reader failed.
    private static func readExactly(_ reader: AVIOReader, count: Int) -> Data {
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
        defer { buf.deallocate() }
        var out = Data()
        while out.count < count {
            let n = reader.read(into: buf, size: Int32(min(64 * 1024, count - out.count)))
            if n <= 0 { break }
            out.append(buf, count: Int(n))
        }
        return out
    }

    @Test("only a short text body with a length is a suspect")
    func textSuspectNeedsTypeAndShortLength() {
        #expect(AVIOReader.isLiveTextNoticeCandidate(
            Self.response(["Content-Type": "text/plain; charset=utf-8", "Content-Length": "115"])))
        #expect(AVIOReader.isLiveTextNoticeCandidate(
            Self.response(status: 206, ["Content-Type": "text/html", "Content-Length": "65536"])))
        // A mislabelled endless feed has no length, and nothing that plays fits in 64 KiB.
        #expect(!AVIOReader.isLiveTextNoticeCandidate(Self.response(["Content-Type": "text/plain"])))
        #expect(!AVIOReader.isLiveTextNoticeCandidate(
            Self.response(["Content-Type": "text/plain", "Content-Length": "65537"])))
        #expect(!AVIOReader.isLiveTextNoticeCandidate(
            Self.response(["Content-Type": "video/mp2t", "Content-Length": "115"])))
        #expect(!AVIOReader.isLiveTextNoticeCandidate(
            Self.response(status: 509, ["Content-Type": "text/plain", "Content-Length": "115"])))
    }

    @Test("the body decides: a playlist, a manifest or TS is media, anything else a refusal")
    func bodyDecidesTheSuspect() {
        #expect(AVIOReader.isConnectionRefusalNotice([UInt8](Self.capNotice)))
        #expect(AVIOReader.isConnectionRefusalNotice(Array("<html>Too many connections</html>".utf8)))
        #expect(!AVIOReader.isConnectionRefusalNotice(Array("#EXTM3U\n#EXT-X-VERSION:3\n".utf8)))
        #expect(!AVIOReader.isConnectionRefusalNotice(
            Array("<?xml version=\"1.0\"?><MPD xmlns=\"urn:mpeg:dash:schema:mpd:2011\">".utf8)))
        #expect(!AVIOReader.isConnectionRefusalNotice([UInt8](Self.streamBytes(count: 2))))
        #expect(!AVIOReader.isConnectionRefusalNotice([]))
        #expect(AVIOReader.noticeExcerpt([UInt8](Self.capNotice), limit: 40)
                == "CONNECTION LIMIT REACHED / This account...")
    }

    @Test("a live open answered with a text notice fails typed as the 509 it means")
    func textNoticeAtOpenFailsTyped() throws {
        let origin = try #require(ScriptedOrigin { _ in Self.capRefusal() })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url)
        defer { reader.markClosed(); reader.close() }

        let failure = #expect(throws: AVIOReaderError.self) { try reader.open() }
        #expect(failure == .httpStatus(509))
        #expect(origin.requestCount == 1)
    }

    @Test("text notices mid-stream are refusals: paced, and none of their bytes reach the stream")
    func textNoticesMidStreamAreRidOut() throws {
        let first = Self.streamBytes(count: 400)
        let second = Self.streamBytes(count: 400)
        let refusals = 3
        let origin = try #require(ScriptedOrigin { index in
            switch index {
            case 0: return .init(status: 200, body: first)
            case 1...refusals: return Self.capRefusal()
            default: return .init(status: 200, body: second)
            }
        })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let read = Self.readExactly(reader, count: first.count + second.count)

        #expect(read == first + second)
        #expect(origin.requestCount >= refusals + 2)
    }

    @Test("text notices for longer than the budget end as a read error, not a request storm")
    func textNoticesPastTheBudgetGiveUp() throws {
        let budget: TimeInterval = 1
        let first = Self.streamBytes(count: 400)
        let origin = try #require(ScriptedOrigin { index in
            index == 0 ? .init(status: 200, body: first) : Self.capRefusal()
        })
        defer { origin.stop() }
        // The real wait (one second per refusal), so the count below is the pacing itself.
        let reader = Self.makeLiveReader(origin.url, backoffScale: 1, refusalBudget: budget)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let drained = Self.drain(reader, expectedBytes: first.count + 1)

        #expect(drained.bytes == first.count)
        #expect(drained.failure == FFmpegErr.eio)
        // Unpaced, the reporter's origin saw 436 requests in ten seconds.
        #expect(origin.requestCount - 1 <= 4, "\(origin.requestCount - 1) refused attempts in \(budget) s")
    }

    @Test("a playlist served as short text still reaches the AE#140 reroute")
    func textPlaylistAtOpenIsStillRerouted() throws {
        let playlist = Data("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nseg1.ts\n".utf8)
        let origin = try #require(ScriptedOrigin { _ in
            .init(status: 200, body: playlist, contentType: "text/plain")
        })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url)
        defer { reader.markClosed(); reader.close() }

        let failure = #expect(throws: AVIOReaderError.self) { try reader.open() }
        #expect(failure == .hlsPlaylistOnRawLivePath)
    }

    // MARK: - Short answers that are not refusals

    /// StreamX, 2026-11-19: a channel that is still spinning up answers every request 200 with
    /// "Channel starting.\n". Labelled as TS, or sent without a length, it is no AE#925 suspect, so
    /// its 18 bytes counted as a delivering connection and the reader asked again at once: 46,000
    /// requests in 40 s on loopback, 4,330 in 19 s in their field run.
    private static let startingNotice = Data("Channel starting.\n".utf8)

    @Test("a live source answering every request with a few bytes is paced and given up on")
    func tinyAnswersAreBoundedAndGivenUp() throws {
        let origin = try #require(ScriptedOrigin { _ in .init(status: 200, body: Self.startingNotice) })
        defer { origin.stop() }
        let reader = Self.makeLiveReader(origin.url)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let drained = Self.drain(reader, expectedBytes: 256 * 1024)

        #expect(drained.failure == FFmpegErr.eio, "read \(drained.bytes) B without failing")
        // The never-productive ladder: four paced retries, then out. Slack for the open's own request.
        #expect(origin.requestCount <= 8, "\(origin.requestCount) requests for \(drained.bytes) B")
    }

    /// A healthy source that closes often: new bytes each time, and only as fast as they are broadcast. The
    /// same bytes at once are what a dead channel sends (AE#1520).
    private static func paced(_ chunk: Data, _ index: Int) -> ScriptedOrigin.Response {
        if index > 0 { Thread.sleep(forTimeInterval: 0.12) }
        var fresh = chunk
        fresh[1] = UInt8(truncatingIfNeeded: index)
        return .init(status: 200, body: fresh)
    }

    /// What a charged reconnect writes for this reader. Every rung of the ladder logs one of these,
    /// so their absence is the property itself; a wall-clock bound stood in for it and tripped once
    /// in the full suite at 18 s while the reader logged nothing of the kind (2026-12-05).
    private static func chargedReconnects(_ tap: EngineLogCapture, label: String) -> [String] {
        let marks = ["faulted", "conn ended at", "stall", "exhausted", "gave up", "no delivery for", "trickle"]
        return tap.lines.filter { line in
            line.contains("] \(label) ") && marks.contains { line.contains($0) }
        }
    }

    @Test("a live source that ends every connection after real data keeps playing at full pace")
    func healthyShortConnectionsStayOffTheLadder() throws {
        // 128 KB: past what any notice is, short of minReconnectProgress, the low-bitrate shape.
        let chunk = Self.streamBytes(count: 700)
        let origin = try #require(ScriptedOrigin { Self.paced(chunk, $0) })
        defer { origin.stop() }
        let tap = EngineLogCapture()
        defer { tap.end() }
        let label = "live-\(origin.port)"
        // The real backoff: a charged reconnect would cost seconds, not milliseconds.
        let reader = Self.makeLiveReader(origin.url, label: label, backoffScale: 1)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let drained = Self.drain(reader, expectedBytes: chunk.count * 16)

        // Sixteen connections: past the never-productive cap and past the full twelve, so a charged
        // ladder would have given up, not just slowed down.
        #expect(drained.failure == nil)
        #expect(drained.bytes == chunk.count * 16)
        let charged = Self.chargedReconnects(tap, label: label)
        #expect(charged.isEmpty, "\(charged)")
        // A source closing its own connections is not a drop the producer should hear about.
        #expect(reader.lastUnplannedReconnectAt == nil)
    }

    @Test("a live connection that breaks after real data reconnects at once and is stamped as unplanned")
    func brokenConnectionAfterDataIsStamped() throws {
        // 200 KB of a declared 1 MB, then the socket closes: URLSession ends it with an error. The
        // hold lets the reader drain what came first, so the end lands on an empty window, the
        // free reconnect path.
        let first = Self.streamBytes(count: 5_600)
        let cut = 188 * 1_100
        let next = Self.streamBytes(count: 700)
        let origin = try #require(ScriptedOrigin { index in
            index == 0
                ? .init(status: 200, body: first, cutAfter: cut, holdBeforeCut: 0.3)
                : .init(status: 200, body: next)
        })
        defer { origin.stop() }
        let tap = EngineLogCapture()
        defer { tap.end() }
        let label = "live-\(origin.port)"
        let reader = Self.makeLiveReader(origin.url, label: label, backoffScale: 1)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let drained = Self.drain(reader, expectedBytes: cut + next.count)

        #expect(drained.failure == nil)
        #expect(drained.bytes == cut + next.count)
        // The live producer reads this stamp to tie a backward PTS jump to a transcode respawn.
        #expect(reader.lastUnplannedReconnectAt != nil)
        #expect(origin.requestCount >= 2)
    }

    @Test("a reader that lags a healthy live source does not charge its connection ends")
    func laggingReaderDoesNotChargeHealthyEnds() throws {
        let chunk = Self.streamBytes(count: 700)
        let origin = try #require(ScriptedOrigin { Self.paced(chunk, $0) })
        defer { origin.stop() }
        let tap = EngineLogCapture()
        defer { tap.end() }
        let label = "live-\(origin.port)"
        // The real backoff: a charged reconnect would cost seconds, not milliseconds.
        let reader = Self.makeLiveReader(origin.url, label: label, backoffScale: 1)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        // Small reads with a pause each: every connection ends while the window still holds its
        // bytes, which is the serve path's refill rather than the empty window's. Before, each of
        // those ends was logged as a faulted connection and charged to the unproductive streak.
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 16 * 1024)
        defer { buf.deallocate() }
        var total = 0
        while total < chunk.count * 6 {
            Thread.sleep(forTimeInterval: 0.03)
            let n = reader.read(into: buf, size: Int32(min(16 * 1024, chunk.count * 6 - total)))
            if n <= 0 { break }
            total += Int(n)
        }

        #expect(total == chunk.count * 6)
        // The ends this test is about: the reader was still behind when the source closed.
        let endedAhead = tap.lines.filter { $0.contains("] \(label) live source: connection ended gen=") && !$0.contains("buffered=0KB") }
        #expect(!endedAhead.isEmpty, "every connection ended on an empty window; the serve path was not reached")
        let charged = Self.chargedReconnects(tap, label: label)
        #expect(charged.isEmpty, "\(charged)")
    }
}
