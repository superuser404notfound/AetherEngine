import Foundation
import Testing
@testable import AetherEngine

/// A running recording served as an HLS EVENT playlist (no ENDLIST yet) plays through the VOD ingest on
/// the software path and grows while it plays (AE#1249).
@Suite(.timeLimit(.minutes(3)))
struct HLSEventIngestTests {
    /// Each test gets its own host, so the shared protocol state never crosses tests.
    let host = "rec-\(UUID().uuidString.lowercased()).test"
    var root: URL { URL(string: "https://\(host)/rec.m3u8")! }

    // MARK: Acceptance

    @Test func eventPlaylistWithoutEndListIsAcceptedForSoftware1249() async throws {
        serve(["a.ts", "b.ts"])
        let reader = try #require(try await makeReader(.anyMPEGTS))
        defer { reader.close() }
        #expect(reader.sourceIsGrowing)
        #expect(abs(reader.mediaDuration - 12) < 0.001)
    }

    @Test func eventPlaylistWithoutEndListIsRefusedForHEVCAcceptance1249() async throws {
        serve(["a.ts", "b.ts"], streamType: 0x24)
        #expect(try await makeReader(.avPlayerCannotPlay) == nil)
        #expect(try await makeReader(.anyFiniteMPEGTS) == nil, "a running recording plays in software only")
    }

    @Test func untypedPlaylistWithoutEndListIsRefused1249() async throws {
        serve(["a.ts", "b.ts"], type: nil)
        #expect(try await makeReader(.anyMPEGTS) == nil)
    }

    @Test func finiteEventPlaylistIsNotGrowing1249() async throws {
        serve(["a.ts", "b.ts"], endList: true)
        let reader = try #require(try await makeReader(.anyMPEGTS))
        defer { reader.close() }
        #expect(!reader.sourceIsGrowing)
    }

    // MARK: Refresh policy

    @Test func refreshDelayFollowsRFC8216WithinTheLiveClamp1249() {
        #expect(HLSVODIngestReader.refreshDelay(targetDuration: 6, addedSegments: true) == 6)
        #expect(HLSVODIngestReader.refreshDelay(targetDuration: 6, addedSegments: false) == 3)
        #expect(HLSVODIngestReader.refreshDelay(targetDuration: 0, addedSegments: true) == 1)
        #expect(HLSVODIngestReader.refreshDelay(targetDuration: -1, addedSegments: false) == 1)
        #expect(HLSVODIngestReader.refreshDelay(targetDuration: 3600, addedSegments: true) == 6)
    }

    @Test func extendsAcceptsAppendOnly1249() throws {
        let known = try media(playlist(["a.ts", "b.ts"])).segments
        func extends(_ next: Data) throws -> Bool {
            HLSVODIngestReader.extends(previousSequence: 0, previousSegments: known, with: try media(next))
        }
        #expect(try extends(playlist(["a.ts", "b.ts", "c.ts"])))
        #expect(try extends(playlist(["a.ts", "b.ts"])))
        #expect(try !extends(playlist(["b.ts", "c.ts"], sequence: 1)))
        #expect(try !extends(playlist(["a.ts", "x.ts", "c.ts"])))
        #expect(try !extends(playlist(["a.ts"])))
        let ranged = Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXT-X-PLAYLIST-TYPE:EVENT
        #EXTINF:6,
        #EXT-X-BYTERANGE:564@0
        a.ts
        #EXTINF:6,
        b.ts
        """.utf8)
        #expect(try !extends(ranged))
    }

    @Test func extendsIgnoresAReSignedQuery1249() throws {
        let known = try media(playlist(["a.ts?sig=1", "b.ts?sig=1"])).segments
        let next = try media(playlist(["a.ts?sig=2", "b.ts?sig=2", "c.ts?sig=2"]))
        #expect(HLSVODIngestReader.extends(previousSequence: 0, previousSegments: known, with: next))
        let moved = try media(playlist(["a.ts?sig=2", "z.ts?sig=2"]))
        #expect(!HLSVODIngestReader.extends(previousSequence: 0, previousSegments: known, with: moved))
    }

    // MARK: Growth

    @Test func growingReaderDeliversAppendedSegmentsInOrder1249() async throws {
        let reader = try await growingReader(["a.ts", "b.ts"])
        defer { reader.close() }
        #expect(await readSegment(reader) == 1)
        #expect(await readSegment(reader) == 2)
        serve(["a.ts", "b.ts", "c.ts"])
        #expect(await readSegment(reader) == 3)
        #expect(abs(reader.mediaDuration - 18) < 0.001)
        #expect(reader.segmentStartTimesSeconds == [0, 6, 12])
    }

    @Test func endListAfterWaitingFinishesTheReader1249() async throws {
        let reader = try await growingReader(["a.ts", "b.ts"])
        defer { reader.close() }
        #expect(await readSegment(reader) == 1)
        #expect(await readSegment(reader) == 2)
        let waiting = Task { await readSegment(reader) }
        try await waitFor { reader.parkedReadsForTesting > 0 }
        serve(["a.ts", "b.ts", "c.ts"], endList: true)
        #expect(await waiting.value == 3)
        #expect(await rawRead(reader) == 0, "a complete recording ends the stream")
        #expect(!reader.sourceIsGrowing)
    }

    @Test func seekIntoASegmentThatArrivedAfterStart1249() async throws {
        let reader = try await growingReader(["a.ts", "b.ts"])
        defer { reader.close() }
        #expect(await readSegment(reader) == 1)
        serve(["a.ts", "b.ts", "c.ts", "d.ts"])
        try await waitFor { reader.mediaDuration >= 24 }
        #expect(reader.seek(to: 19))
        #expect(await readSegment(reader) == 3, "19 s sits in segment 4, so the ingest restarts one earlier")
    }

    @Test func aSeekBeforeTheFirstReadStillFollowsTheRecording1249() async throws {
        let reader = try await growingReader(["a.ts", "b.ts"])
        defer { reader.close() }
        #expect(reader.seek(to: 7))
        #expect(await readSegment(reader) == 1)
        #expect(await readSegment(reader) == 2)
        serve(["a.ts", "b.ts", "c.ts"])
        #expect(await readSegment(reader) == 3)
    }

    @Test func aRepositionWakesAReadParkedAtTheEdge1249() async throws {
        let reader = try await growingReader(["a.ts"])
        defer { reader.close() }
        #expect(await readSegment(reader) == 1)
        let waiting = Task { await rawRead(reader) }
        try await waitFor { reader.parkedReadsForTesting > 0 }
        reader.wakeForReposition()
        #expect(await waiting.value == -1, "the parked read gives way to the coming seek")
        #expect(reader.seek(to: 0))
        #expect(await readSegment(reader) == 1)
    }

    @Test func aSlidingPlaylistFreezesTheRecordingAtWhatWasListed1249() async throws {
        let reader = try await growingReader(["a.ts", "b.ts"])
        defer { reader.close() }
        #expect(await readSegment(reader) == 1)
        #expect(await readSegment(reader) == 2)
        serve(["b.ts", "c.ts"], sequence: 1)
        #expect(await rawRead(reader) == 0, "never stitches the slid window onto the recording")
        #expect(!reader.sourceIsGrowing)
        #expect(abs(reader.mediaDuration - 12) < 0.001)
    }

    @Test func aPlaylistOutageFreezesTheRecordingAndKeepsPlaying1249() async throws {
        let reader = try await growingReader(["a.ts", "b.ts"])
        defer { reader.close() }
        #expect(await readSegment(reader) == 1)
        RecorderURLProtocol.set(root, body: nil)
        try await waitFor { !reader.sourceIsGrowing }
        #expect(reader.consecutiveRefreshFailures >= HLSVODIngestReader.maximumRefreshFailures)
        #expect(await readSegment(reader) == 2, "what is already listed still plays")
        #expect(await rawRead(reader) == 0)
    }

    @Test func aFewFailedRefreshesAreRetried1249() async throws {
        let reader = try await growingReader(["a.ts"])
        defer { reader.close() }
        #expect(await readSegment(reader) == 1)
        // The origin fails exactly twice and then answers. Serving again after a poll for the first miss
        // raced the reader: at 0.05 s per refresh, a starved one-thread pool let all five misses pass first.
        RecorderURLProtocol.failNext(root, times: 2)
        serve(["a.ts", "b.ts"])
        #expect(await readSegment(reader) == 2)
        #expect(RecorderURLProtocol.pendingFailures(root) == 0, "both misses were spent before the success")
        #expect(reader.consecutiveRefreshFailures == 0)
    }

    @Test func refreshesAskThePlaylistURLNotTheRedirectTarget1249() async throws {
        let first = URL(string: "https://\(host)/signed-1/rec.m3u8")!
        let second = URL(string: "https://\(host)/signed-2/rec.m3u8")!
        RecorderURLProtocol.redirect(root, to: first)
        RecorderURLProtocol.set(first, body: playlist(["a.ts"]))
        serveSegments(["a.ts", "b.ts"], under: "signed-1/")
        serveSegments(["a.ts", "b.ts"], under: "signed-2/")
        let reader = try #require(try await makeReader(.anyMPEGTS))
        reader.refreshDelayOverride = 0.05
        defer { reader.close() }
        #expect(await readSegment(reader) == 1)
        RecorderURLProtocol.set(first, body: nil)
        RecorderURLProtocol.redirect(root, to: second)
        RecorderURLProtocol.set(second, body: playlist(["a.ts", "b.ts"]))
        #expect(await readSegment(reader) == 2)
    }

    @Test func closeWhileWaitingForGrowthReturns1249() async throws {
        let reader = try await growingReader(["a.ts"])
        #expect(await readSegment(reader) == 1)
        let waiting = Task { await rawRead(reader) }
        try await waitFor { reader.parkedReadsForTesting > 0 }
        reader.close()
        #expect(await waiting.value == -1)
    }

    // MARK: Helpers

    func makeReader(_ acceptance: HLSVODIngestReader.Acceptance) async throws -> HLSVODIngestReader? {
        try await HLSVODIngestReader.makeIfMPEGTS(
            playlistURL: root, httpHeaders: [:], session: RecorderURLProtocol.session(), accepting: acceptance)
    }

    func growingReader(_ names: [String]) async throws -> HLSVODIngestReader {
        serve(names)
        let reader = try #require(try await makeReader(.anyMPEGTS))
        reader.refreshDelayOverride = 0.05
        return reader
    }

    /// The playlist plus one 3-packet segment per name, each carrying its 1-based index as marker.
    func serve(_ names: [String], streamType: UInt8 = 0x1B, type: String? = "EVENT",
               endList: Bool = false, sequence: Int = 0) {
        RecorderURLProtocol.set(root, body: playlist(names, type: type, endList: endList, sequence: sequence))
        serveSegments(names, streamType: streamType)
    }

    func serveSegments(_ names: [String], under prefix: String = "", streamType: UInt8 = 0x1B) {
        for (index, name) in names.enumerated() {
            RecorderURLProtocol.set(URL(string: "https://\(host)/\(prefix)\(name)")!,
                                    body: transportStream(streamType: streamType, marker: UInt8(index + 1)))
        }
    }

    func playlist(_ names: [String], type: String? = "EVENT", endList: Bool = false, sequence: Int = 0) -> Data {
        var text = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:\(sequence)\n"
        if let type { text += "#EXT-X-PLAYLIST-TYPE:\(type)\n" }
        for name in names { text += "#EXTINF:6,\n\(name)\n" }
        if endList { text += "#EXT-X-ENDLIST\n" }
        return Data(text.utf8)
    }

    func media(_ data: Data) throws -> HLSMediaPlaylist {
        guard case .media(let media) = try HLSPlaylistParser.parse(String(decoding: data, as: UTF8.self)) else {
            throw HLSIngestError.playlistInvalid(reason: "fixture is not a media playlist")
        }
        return media
    }

    /// One whole fixture segment (3 packets) on a thread of its own: its marker, or the read's result
    /// when the stream ended or failed first.
    func readSegment(_ reader: HLSVODIngestReader) async -> Int {
        await onThread(reader) {
            var segment = [UInt8]()
            var bytes = [UInt8](repeating: 0, count: 188)
            while segment.count < 188 * 3 {
                let count = Int(bytes.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: 188) })
                guard count > 0 else { return count }
                segment += bytes[0..<count]
            }
            return Int(segment[Self.markerOffset])
        }
    }

    func rawRead(_ reader: HLSVODIngestReader) async -> Int {
        await onThread(reader) {
            var bytes = [UInt8](repeating: 0, count: 188)
            return Int(bytes.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: 188) })
        }
    }

    /// The time limit cancels the test, and only closing the reader ends a read parked inside it.
    func onThread(_ reader: HLSVODIngestReader, _ work: @escaping @Sendable () -> Int) async -> Int {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread { continuation.resume(returning: work()) }
            }
        } onCancel: {
            reader.close()
        }
    }

    static let markerOffset = 30

    func transportStream(streamType: UInt8, marker: UInt8) -> Data {
        var bytes = [UInt8](repeating: 0xFF, count: 188 * 3)
        for packet in 0..<3 {
            bytes[packet * 188] = 0x47
            bytes[packet * 188 + 3] = 0x10
        }
        // PAT and PMT in the first packet, the one program's stream type at byte 17.
        let header: [UInt8] = [0x47, 0x40, 0x64, 0x10, 0, 0x02, 0xB0, 18, 0, 1, 0xC1, 0, 0, 0xE1, 0, 0xF0, 0,
                               streamType, 0xE1, 1, 0xF0, 0]
        bytes.replaceSubrange(0..<header.count, with: header)
        bytes[Self.markerOffset] = marker
        return Data(bytes)
    }
}

/// In-memory origin for the recording tests: bodies and redirects per URL, behind a lock.
final class RecorderURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bodies: [String: Data] = [:]
    nonisolated(unsafe) private static var redirects: [String: URL] = [:]
    nonisolated(unsafe) private static var failures: [String: Int] = [:]

    static func set(_ url: URL, body: Data?) {
        lock.withLock { bodies[url.absoluteString] = body }
    }

    /// The next `times` requests for `url` fail, whatever body is set.
    static func failNext(_ url: URL, times: Int) {
        lock.withLock { failures[url.absoluteString] = times }
    }

    static func pendingFailures(_ url: URL) -> Int {
        lock.withLock { failures[url.absoluteString] ?? 0 }
    }

    static func redirect(_ url: URL, to target: URL) {
        lock.withLock { redirects[url.absoluteString] = target }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecorderURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let failing = Self.lock.withLock { () -> Bool in
            guard let left = Self.failures[url.absoluteString], left > 0 else { return false }
            Self.failures[url.absoluteString] = left - 1
            return true
        }
        if failing {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let (body, target) = Self.lock.withLock { (Self.bodies[url.absoluteString], Self.redirects[url.absoluteString]) }
        if let target {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        guard let body else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(
            url: url, statusCode: request.value(forHTTPHeaderField: "Range") == nil ? 200 : 206,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Length": String(body.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
