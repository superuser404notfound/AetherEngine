import Testing
import Foundation
@testable import AetherEngine

/// `EXT-X-MAP` as the live ingest reads it: which init section each segment needs, and the byte-level
/// pieces that carry an fMP4 stream to the demuxer (segment-sized FIFO reads, the fMP4 sniff).
@Suite("HLS init sections (EXT-X-MAP)")
struct HLSInitSectionParsingTests {

    private func mediaPlaylist(_ lines: [String]) throws -> HLSMediaPlaylist {
        let text = (["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:4"] + lines).joined(separator: "\n")
        guard case .media(let media) = try HLSPlaylistParser.parse(text) else {
            throw HLSIngestError.playlistInvalid(reason: "not a media playlist")
        }
        return media
    }

    @Test("a map applies to every segment after it until the next one; segments before it have none")
    func mapIsSticky() throws {
        let media = try mediaPlaylist([
            "#EXTINF:4,", "a.ts",
            "#EXT-X-MAP:URI=\"init1.mp4\"",
            "#EXTINF:4,", "b.m4s",
            "#EXTINF:4,", "c.m4s",
            "#EXT-X-DISCONTINUITY",
            "#EXT-X-MAP:URI=\"init2.mp4\",BYTERANGE=\"720@100\"",
            "#EXTINF:4,", "d.m4s",
        ])
        #expect(media.hasMap)
        #expect(media.segments.map(\.initSection?.uri) == [nil, "init1.mp4", "init1.mp4", "init2.mp4"])
        #expect(media.segments[3].initSection?.byteRange == HLSByteRange(offset: 100, length: 720))
        #expect(media.segments[1].initSection?.byteRange == nil)
        #expect(media.segments[1].initSection?.crypt == nil)
    }

    @Test("a map BYTERANGE without an offset starts at byte 0")
    func mapByteRangeWithoutOffset() throws {
        let media = try mediaPlaylist(["#EXT-X-MAP:URI=\"s.mp4\",BYTERANGE=\"856\"", "#EXTINF:4,", "#EXT-X-BYTERANGE:900@856", "s.mp4"])
        #expect(media.segments[0].initSection?.byteRange == HLSByteRange(offset: 0, length: 856))
    }

    @Test("a map without a URI or with a malformed BYTERANGE is noted, not a parse failure")
    func malformedMap() throws {
        // The carriage probe reads `hasMap` from the same parse and hands such a stream to AVPlayer, as
        // before maps were parsed; only the live ingest, which needs the init section, fails on it.
        let noURI = try mediaPlaylist(["#EXT-X-MAP:BYTERANGE=\"10@0\"", "#EXTINF:4,", "a.m4s"])
        #expect(noURI.hasMap)
        #expect(noURI.invalidMap == .playlistInvalid(reason: "EXT-X-MAP without URI"))
        #expect(noURI.segments.first?.initSection == nil)
        let badRange = try mediaPlaylist(["#EXT-X-MAP:URI=\"i.mp4\",BYTERANGE=\"0@0\"", "#EXTINF:4,", "a.m4s"])
        #expect(badRange.hasMap)
        #expect(badRange.invalidMap?.diagnosticReason == .invalidByteRange)
        let fine = try mediaPlaylist(["#EXT-X-MAP:URI=\"i.mp4\"", "#EXTINF:4,", "a.m4s"])
        #expect(fine.invalidMap == nil)
    }

    @Test("the AES-128 key in effect at the map covers it with the key's own IV, or with none")
    func mapUnderKey() throws {
        let withIV = try mediaPlaylist([
            "#EXT-X-KEY:METHOD=AES-128,URI=\"k\",IV=0x000102030405060708090A0B0C0D0E0F",
            "#EXT-X-MAP:URI=\"i.mp4\"", "#EXTINF:4,", "a.m4s",
        ])
        #expect(withIV.segments[0].initSection?.crypt == HLSSegmentCrypt(keyURI: "k", iv: Data(0..<16)))
        let withoutIV = try mediaPlaylist([
            "#EXT-X-KEY:METHOD=AES-128,URI=\"k\"", "#EXT-X-MAP:URI=\"i.mp4\"", "#EXTINF:4,", "a.m4s",
        ])
        #expect(withoutIV.segments[0].initSection?.crypt?.iv.isEmpty == true)
        let mapFirst = try mediaPlaylist([
            "#EXT-X-MAP:URI=\"i.mp4\"", "#EXT-X-KEY:METHOD=AES-128,URI=\"k\"", "#EXTINF:4,", "a.m4s",
        ])
        #expect(mapFirst.segments[0].initSection?.crypt == nil, "a key after the map does not cover it")
        #expect(mapFirst.segments[0].crypt != nil)
    }

    @Test("a rejoin keeps the init section of the segment it marks as a seam")
    func rejoinKeepsTheInitSection() throws {
        var tracker = HLSPlaylistTracker()
        func window(from sequence: Int) throws -> HLSMediaPlaylist {
            try mediaPlaylist(["#EXT-X-MEDIA-SEQUENCE:\(sequence)", "#EXT-X-MAP:URI=\"init.mp4\""]
                + (sequence..<(sequence + 3)).flatMap { ["#EXTINF:4,", "s\($0).m4s"] })
        }
        _ = tracker.newSegments(in: try window(from: 0))
        let rejoined = tracker.newSegments(in: try window(from: 10))
        #expect(rejoined.first?.discontinuityBefore == true)
        #expect(rejoined.allSatisfy { $0.initSection?.uri == "init.mp4" })
    }

    // MARK: - Bytes

    @Test("fMP4 is told from MPEG-TS, HTML and short bodies by its leading box")
    func fragmentedMP4Sniff() {
        #expect(LiveSegmentFormat.isFragmentedMP4(FragmentedMP4LiveFixture.initSection(.video)))
        #expect(LiveSegmentFormat.isFragmentedMP4(FragmentedMP4LiveFixture.fragments(.video)[0]))
        #expect(LiveSegmentFormat.isFragmentedMP4(Data([0, 0, 0, 24]) + Data("styp".utf8)))
        #expect(!LiveSegmentFormat.isFragmentedMP4(Data([0x47, 0x40, 0x00, 0x10, 0, 0, 0, 0])))
        #expect(!LiveSegmentFormat.isFragmentedMP4(Data("<html><body>".utf8)))
        #expect(!LiveSegmentFormat.isFragmentedMP4(Data([0, 0, 0, 4]) + Data("moof".utf8)), "a box smaller than its header")
        #expect(!LiveSegmentFormat.isFragmentedMP4(Data("moof".utf8)))
        // The packed-audio classifier is unchanged: an fMP4 body is none of its formats.
        #expect(LiveSegmentFormat.classify(FragmentedMP4LiveFixture.initSection(.video)) == nil)
    }

    @Test("a read never crosses the end of a segment written as one, and says when it stopped there")
    func fifoReadsStopAtSegmentEnds() {
        let fifo = ByteFIFO(capacity: 1 << 20)
        #expect(fifo.write(Data(repeating: 1, count: 10)))          // init, not a segment end
        #expect(fifo.write(Data(repeating: 2, count: 20), endsSegment: true))
        #expect(fifo.write(Data(repeating: 3, count: 5), endsSegment: true))
        #expect(fifo.write(Data(repeating: 4, count: 5)))           // MPEG-TS style, no marks
        fifo.finish()
        var buffer = [UInt8](repeating: 0, count: 100)
        func read(_ size: Int) -> Int { buffer.withUnsafeMutableBufferPointer { fifo.read(into: $0.baseAddress!, maxLength: size) } }

        #expect(read(100) == 30)
        #expect(fifo.lastReadEndedOnSegmentBoundary)
        #expect(read(3) == 3)
        #expect(!fifo.lastReadEndedOnSegmentBoundary)
        #expect(read(100) == 2)
        #expect(fifo.lastReadEndedOnSegmentBoundary)
        #expect(read(100) == 5)
        #expect(!fifo.lastReadEndedOnSegmentBoundary)
        #expect(read(100) == 0)
    }

    @Test("the software route asks for a retune at an init-section seam and ends only at a real end")
    func softwareLiveEndAtSeam() {
        #expect(SoftwarePlaybackHost.liveEndIsSeam(isLive: true, sourceEndedAtSeam: true))
        #expect(!SoftwarePlaybackHost.liveEndIsSeam(isLive: true, sourceEndedAtSeam: false))
        #expect(!SoftwarePlaybackHost.liveEndIsSeam(isLive: false, sourceEndedAtSeam: true))
    }

    @Test("the index is dropped only with every buffered byte consumed, at a segment end, once")
    func trimPoint() {
        #expect(FragmentedLiveIndexTrim.isAtTrimPoint(bufferedBytes: 0, position: 5000, deliveredUpToSegmentBoundary: true))
        #expect(!FragmentedLiveIndexTrim.isAtTrimPoint(bufferedBytes: 27, position: 5000, deliveredUpToSegmentBoundary: true))
        #expect(!FragmentedLiveIndexTrim.isAtTrimPoint(bufferedBytes: 0, position: 5000, deliveredUpToSegmentBoundary: false))
        #expect(!FragmentedLiveIndexTrim.isAtTrimPoint(bufferedBytes: 0, position: 0, deliveredUpToSegmentBoundary: true))
    }
}
