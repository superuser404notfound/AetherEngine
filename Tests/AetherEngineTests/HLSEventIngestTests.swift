import Foundation
import XCTest
@testable import AetherEngine

/// AE#1249: a running recording served as an HLS EVENT playlist (no ENDLIST yet) plays through the VOD
/// ingest on the software path and grows while it plays.
final class HLSEventIngestTests: XCTestCase {
    override func setUp() {
        super.setUp()
        Issue268URLProtocol.reset()
    }

    private let root = URL(string: "https://rec.test/rec.m3u8")!

    // MARK: Acceptance

    func testEventPlaylistWithoutEndListIsAcceptedForSoftware() async throws {
        serve(["a.ts", "b.ts"], streamType: 0x1B)
        let made = try await makeReader(.anyMPEGTS)
        let reader = try XCTUnwrap(made)
        defer { reader.close() }
        XCTAssertTrue(reader.sourceIsGrowing)
        XCTAssertEqual(reader.mediaDuration, 12, accuracy: 0.001)
    }

    func testEventPlaylistWithoutEndListIsRefusedForHEVCAcceptance() async throws {
        serve(["a.ts", "b.ts"], streamType: 0x24)
        let reader = try await makeReader(.hevcInMPEGTS)
        XCTAssertNil(reader)
    }

    func testUntypedPlaylistWithoutEndListIsRefused() async throws {
        serve(["a.ts", "b.ts"], streamType: 0x1B, type: nil)
        let reader = try await makeReader(.anyMPEGTS)
        XCTAssertNil(reader)
    }

    func testFiniteEventPlaylistIsNotGrowing() async throws {
        serve(["a.ts", "b.ts"], streamType: 0x1B, endList: true)
        let made = try await makeReader(.anyMPEGTS)
        let reader = try XCTUnwrap(made)
        defer { reader.close() }
        XCTAssertFalse(reader.sourceIsGrowing)
    }


    // MARK: Growth

    func testRefreshDelayFollowsRFC8216() {
        XCTAssertEqual(HLSVODIngestReader.refreshDelay(targetDuration: 6, addedSegments: true), 6)
        XCTAssertEqual(HLSVODIngestReader.refreshDelay(targetDuration: 6, addedSegments: false), 3)
    }

    func testExtendsAcceptsAppendOnly() throws {
        let known = try media(playlist(["a.ts", "b.ts"])).segments
        func extends(_ next: Data) throws -> Bool {
            HLSVODIngestReader.extends(previousSequence: 0, previousSegments: known, with: try media(next))
        }
        XCTAssertTrue(try extends(playlist(["a.ts", "b.ts", "c.ts"])))
        XCTAssertTrue(try extends(playlist(["a.ts", "b.ts"])))
        XCTAssertFalse(try extends(playlist(["b.ts", "c.ts"], sequence: 1)))
        XCTAssertFalse(try extends(playlist(["a.ts", "x.ts", "c.ts"])))
        XCTAssertFalse(try extends(playlist(["a.ts"])))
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
        XCTAssertFalse(try extends(ranged))
    }

    func testGrowingReaderDeliversAppendedSegmentsInOrder() async throws {
        let reader = try await growingReader(["a.ts", "b.ts"])
        defer { reader.close() }
        XCTAssertEqual(readSegment(reader), 1)
        XCTAssertEqual(readSegment(reader), 2)
        serve(["a.ts", "b.ts", "c.ts"])
        XCTAssertEqual(readSegment(reader), 3)
        XCTAssertEqual(reader.mediaDuration, 18, accuracy: 0.001)
        XCTAssertEqual(reader.segmentStartTimesSeconds, [0, 6, 12])
    }

    func testEndListAfterWaitingFinishesTheReader() async throws {
        let reader = try await growingReader(["a.ts", "b.ts"])
        defer { reader.close() }
        XCTAssertEqual(readSegment(reader), 1)
        XCTAssertEqual(readSegment(reader), 2)
        let waiting = startRead(reader)
        try await Task.sleep(nanoseconds: 200_000_000)
        serve(["a.ts", "b.ts", "c.ts"], endList: true)
        XCTAssertEqual(waiting.wait(), 3)
        XCTAssertEqual(rawRead(reader), 0, "a complete recording ends the stream")
        XCTAssertFalse(reader.sourceIsGrowing)
    }

    func testSeekIntoASegmentThatArrivedAfterStart() async throws {
        let reader = try await growingReader(["a.ts", "b.ts"])
        defer { reader.close() }
        XCTAssertEqual(readSegment(reader), 1)
        serve(["a.ts", "b.ts", "c.ts", "d.ts"])
        XCTAssertTrue(waitUntil { reader.mediaDuration >= 24 })
        XCTAssertTrue(reader.seek(to: 19))
        XCTAssertEqual(readSegment(reader), 3, "19 s sits in segment 3, so the ingest restarts one earlier")
    }

    func testSlidingPlaylistFailsTheReader() async throws {
        let reader = try await growingReader(["a.ts", "b.ts"])
        defer { reader.close() }
        XCTAssertEqual(readSegment(reader), 1)
        XCTAssertEqual(readSegment(reader), 2)
        serve(["b.ts", "c.ts"], sequence: 1)
        XCTAssertEqual(rawRead(reader), -1)
        XCTAssertFalse(reader.seek(to: 0), "a broken recording is not reopened by a seek")
    }

    func testCloseWhileWaitingForGrowthReturns() async throws {
        let reader = try await growingReader(["a.ts"])
        XCTAssertEqual(readSegment(reader), 1)
        let waiting = startRead(reader)
        try await Task.sleep(nanoseconds: 200_000_000)
        reader.close()
        XCTAssertEqual(waiting.wait(timeout: 2), -1)
    }

    func testFiveFailedRefreshesFailTheReader() async throws {
        let reader = try await growingReader(["a.ts"])
        defer { reader.close() }
        XCTAssertEqual(readSegment(reader), 1)
        Issue268URLProtocol.bodyByURL[root.absoluteString] = nil
        XCTAssertEqual(rawRead(reader), -1)
        XCTAssertGreaterThanOrEqual(reader.consecutiveRefreshFailures, HLSVODIngestReader.maximumRefreshFailures)
    }

    func testAFewFailedRefreshesAreRetried() async throws {
        let reader = try await growingReader(["a.ts"])
        defer { reader.close() }
        XCTAssertEqual(readSegment(reader), 1)
        Issue268URLProtocol.bodyByURL[root.absoluteString] = nil
        XCTAssertTrue(waitUntil { reader.consecutiveRefreshFailures >= 1 })
        serve(["a.ts", "b.ts"])
        XCTAssertEqual(readSegment(reader), 2)
        XCTAssertEqual(reader.consecutiveRefreshFailures, 0)
    }

    // MARK: Helpers

    func growingReader(_ names: [String]) async throws -> HLSVODIngestReader {
        serve(names)
        let made = try await makeReader(.anyMPEGTS)
        let reader = try XCTUnwrap(made)
        reader.refreshDelayOverride = 0.05
        return reader
    }

    func media(_ data: Data) throws -> HLSMediaPlaylist {
        guard case .media(let media) = try HLSPlaylistParser.parse(String(decoding: data, as: UTF8.self)) else {
            throw XCTSkip("not a media playlist")
        }
        return media
    }

    /// One whole fixture segment (3 packets); its marker, or the read's result when it ended early.
    func readSegment(_ reader: HLSVODIngestReader) -> Int {
        startRead(reader).wait()
    }

    func rawRead(_ reader: HLSVODIngestReader) -> Int {
        var bytes = [UInt8](repeating: 0, count: 188)
        return Int(bytes.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: 188) })
    }

    final class PendingRead: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var result = Int.min
        func wait(timeout: Double = 10) -> Int {
            done.wait(timeout: .now() + timeout) == .success ? result : Int.min
        }
    }

    func startRead(_ reader: HLSVODIngestReader) -> PendingRead {
        let pending = PendingRead()
        DispatchQueue.global().async {
            var segment = [UInt8]()
            var bytes = [UInt8](repeating: 0, count: 188)
            while segment.count < 188 * 3 {
                let count = Int(bytes.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: 188) })
                guard count > 0 else {
                    pending.result = count
                    pending.done.signal()
                    return
                }
                segment += bytes[0..<count]
            }
            pending.result = Int(segment[Self.markerOffset])
            pending.done.signal()
        }
        return pending
    }

    func waitUntil(timeout: Double = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return condition()
    }

    func makeReader(_ acceptance: HLSVODIngestReader.Acceptance) async throws -> HLSVODIngestReader? {
        try await HLSVODIngestReader.makeIfMPEGTS(
            playlistURL: root, httpHeaders: [:], session: makeSession(), accepting: acceptance)
    }

    /// Serves the playlist and one 3-packet segment per name, each with its index as marker byte.
    func serve(_ names: [String], streamType: UInt8 = 0x1B, type: String? = "EVENT",
               endList: Bool = false, sequence: Int = 0) {
        Issue268URLProtocol.bodyByURL[root.absoluteString] =
            playlist(names, type: type, endList: endList, sequence: sequence)
        for (index, name) in names.enumerated() {
            Issue268URLProtocol.bodyByURL["https://rec.test/\(name)"] =
                transportStream(streamType: streamType, marker: UInt8(index + 1))
        }
    }

    func playlist(_ names: [String], type: String? = "EVENT", endList: Bool = false, sequence: Int = 0) -> Data {
        var text = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:\(sequence)\n"
        if let type { text += "#EXT-X-PLAYLIST-TYPE:\(type)\n" }
        for name in names { text += "#EXTINF:6,\n\(name)\n" }
        if endList { text += "#EXT-X-ENDLIST\n" }
        return Data(text.utf8)
    }

    func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Issue268URLProtocol.self]
        return URLSession(configuration: configuration)
    }

    static let markerOffset = 30

    func transportStream(streamType: UInt8, marker: UInt8) -> Data {
        var bytes = [UInt8](repeating: 0xFF, count: 188 * 3)
        for packet in 0..<3 {
            bytes[packet * 188] = 0x47
            bytes[packet * 188 + 3] = 0x10
        }
        bytes[1] = 0x40
        bytes[2] = 0x64
        bytes[4] = 0
        bytes[5] = 0x02
        bytes[6] = 0xB0
        bytes[7] = 18
        bytes[8] = 0
        bytes[9] = 1
        bytes[10] = 0xC1
        bytes[11] = 0
        bytes[12] = 0
        bytes[13] = 0xE1
        bytes[14] = 0
        bytes[15] = 0xF0
        bytes[16] = 0
        bytes[17] = streamType
        bytes[18] = 0xE1
        bytes[19] = 1
        bytes[20] = 0xF0
        bytes[21] = 0
        bytes[Self.markerOffset] = marker
        return Data(bytes)
    }
}
