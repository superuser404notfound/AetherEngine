import XCTest
@testable import AetherEngine

final class HLSPlaylistTests: XCTestCase {

    func testParsesMasterAndPicksHighestBandwidth() throws {
        let text = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1280000,RESOLUTION=640x360
        low/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=5120000,RESOLUTION=1920x1080
        high/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2560000,RESOLUTION=1280x720
        mid/index.m3u8
        """
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        let variants = master.variants
        XCTAssertEqual(variants.count, 3)
        XCTAssertEqual(variants.max(by: { $0.bandwidth < $1.bandwidth })?.uri, "high/index.m3u8")
    }

    func testBandwidthAttributeIgnoresAverageBandwidth() throws {
        // AVERAGE-BANDWIDTH precedes BANDWIDTH on typical STREAM-INF
        // lines; an unanchored substring match used to return the
        // AVERAGE value and could rank variants wrongly.
        let text = """
        #EXTM3U
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=9000000,BANDWIDTH=1280000,RESOLUTION=640x360
        low/index.m3u8
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=4500000,BANDWIDTH=6000000,RESOLUTION=1920x1080
        high/index.m3u8
        """
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        let variants = master.variants
        XCTAssertEqual(variants[0].bandwidth, 1_280_000)
        XCTAssertEqual(variants[1].bandwidth, 6_000_000)
        XCTAssertEqual(variants.max(by: { $0.bandwidth < $1.bandwidth })?.uri, "high/index.m3u8")
    }

    func testBandwidthAttributeIgnoresQuotedContent() throws {
        // A comma+KEY sequence INSIDE a quoted value is content, not an
        // attribute boundary; the parser must skip it.
        let text = """
        #EXTM3U
        #EXT-X-STREAM-INF:CODECS="avc1.64001f,BANDWIDTH=99",BANDWIDTH=100,RESOLUTION=640x360
        low/index.m3u8
        """
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        let variants = master.variants
        XCTAssertEqual(variants[0].bandwidth, 100)
    }

    func testDetectsDemuxedAudioGroups() throws {
        // ARD-style (Das Erste HD): demuxed audio playlist; ingesting without it yields silent video.
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="Deutsch",DEFAULT=YES,URI="audio/index.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=8500800,RESOLUTION=1920x1080,AUDIO="aac"
        video/high.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,AUDIO="aac"
        video/mid.m3u8
        """
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        XCTAssertEqual(master.demuxedAudioGroupIDs, ["aac"])
        XCTAssertEqual(master.variants[0].audioGroupID, "aac")
    }

    func testExtractsAudioRenditions() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="Klare Sprache",DEFAULT=NO,URI="audio/ks/index.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="Deutsch",DEFAULT=YES,URI="audio/de/index.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=8500800,RESOLUTION=1920x1080,AUDIO="aac"
        video/high.m3u8
        """
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        XCTAssertEqual(master.audioRenditions.count, 2)
        XCTAssertEqual(master.audioRenditions[0].groupID, "aac")
        XCTAssertEqual(master.audioRenditions[0].uri, "audio/ks/index.m3u8")
        XCTAssertFalse(master.audioRenditions[0].isDefault)
        XCTAssertEqual(master.audioRenditions[1].uri, "audio/de/index.m3u8")
        XCTAssertTrue(master.audioRenditions[1].isDefault)
        let group = master.audioRenditions.filter { $0.groupID == "aac" }
        XCTAssertEqual(
            (group.first(where: { $0.isDefault }) ?? group.first)?.uri,
            "audio/de/index.m3u8"
        )
    }

    func testAudioRenditionWithoutDefaultFallsBackToFirst() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="Deutsch",URI="audio/de/index.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English",URI="audio/en/index.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,AUDIO="aac"
        video/mid.m3u8
        """
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        XCTAssertEqual(master.audioRenditions.map(\.isDefault), [false, false])
        let group = master.audioRenditions.filter { $0.groupID == "aac" }
        XCTAssertEqual(
            (group.first(where: { $0.isDefault }) ?? group.first)?.uri,
            "audio/de/index.m3u8"
        )
        XCTAssertEqual(master.demuxedAudioGroupIDs, ["aac"])
    }

    func testInBandAudioRenditionIsNotDemuxed() throws {
        // EXT-X-MEDIA without URI = audio muxed into the variant; must not trip the demuxed-audio gate.
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="Deutsch",DEFAULT=YES
        #EXT-X-STREAM-INF:BANDWIDTH=3493377,AUDIO="aac"
        chunks.m3u8
        """
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        XCTAssertTrue(master.demuxedAudioGroupIDs.isEmpty)
        XCTAssertTrue(master.audioRenditions.isEmpty)
        XCTAssertEqual(master.variants[0].audioGroupID, "aac")
    }

    func testParsesMediaPlaylist() throws {
        let text = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:147
        #EXTINF:6.000,
        seg147.ts
        #EXT-X-DISCONTINUITY
        #EXTINF:5.760,
        seg148.ts
        """
        guard case .media(let media) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected media playlist")
        }
        XCTAssertEqual(media.targetDuration, 6.0)
        XCTAssertEqual(media.mediaSequence, 147)
        XCTAssertEqual(media.segments.count, 2)
        XCTAssertEqual(media.segments[0].uri, "seg147.ts")
        XCTAssertFalse(media.segments[0].discontinuityBefore)
        XCTAssertTrue(media.segments[1].discontinuityBefore)
        XCTAssertFalse(media.hasEndList)
        XCTAssertFalse(media.isEncrypted)
        XCTAssertFalse(media.hasMap)
    }

    func testDetectsEncryptionAndMapAndEndlist() throws {
        let text = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin"
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:4.0,
        seg0.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let media) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected media playlist")
        }
        XCTAssertTrue(media.isEncrypted)
        XCTAssertTrue(media.hasMap)
        XCTAssertTrue(media.hasEndList)
    }

    func testKeyMethodNoneIsNotEncrypted() throws {
        let text = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:4.0,
        seg0.ts
        """
        guard case .media(let media) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected media playlist")
        }
        XCTAssertFalse(media.isEncrypted)
    }

    func testRejectsNonPlaylist() {
        XCTAssertThrowsError(try HLSPlaylistParser.parse("<!DOCTYPE html><html></html>")) { error in
            guard case HLSIngestError.playlistInvalid = error else {
                return XCTFail("expected playlistInvalid, got \(error)")
            }
        }
    }

    func testRejectsMediaPlaylistWithoutSegments() {
        XCTAssertThrowsError(try HLSPlaylistParser.parse("#EXTM3U\n#EXT-X-TARGETDURATION:6\n"))
    }

    // audit NET-2 / NAT-3: "\r\n" is one Character in Swift, so `split(separator: "\n")` read a
    // whole CRLF playlist (Windows-hosted IPTV panels, some packagers) as a single line.
    func testParsesCRLFMediaPlaylist() throws {
        let text = "#EXTM3U\r\n#EXT-X-TARGETDURATION:6\r\n#EXT-X-MEDIA-SEQUENCE:147\r\n"
        + "#EXTINF:6.000,\r\nseg147.ts\r\n"
        guard case .media(let media) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected media playlist")
        }
        XCTAssertEqual(media.targetDuration, 6.0)
        XCTAssertEqual(media.mediaSequence, 147)
        XCTAssertEqual(media.segments.map(\.uri), ["seg147.ts"])
    }

    func testParsesCRLFMasterPlaylist() throws {
        let text = "#EXTM3U\r\n#EXT-X-STREAM-INF:BANDWIDTH=1000\r\nv.m3u8\r\n"
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        XCTAssertEqual(master.variants.map(\.uri), ["v.m3u8"])
    }

    // audit NET-3: a hostile or MITM MEDIA-SEQUENCE near Int.max used to reach
    // `mediaSequence + segments.count` unchecked in HLSPlaylistTracker and trap.
    func testRejectsMediaSequenceNearIntMax() {
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:9223372036854775807\n"
        + "#EXTINF:6.000,\nseg.ts\n"
        XCTAssertThrowsError(try HLSPlaylistParser.parse(text)) { error in
            guard case HLSIngestError.playlistInvalid = error else {
                return XCTFail("expected playlistInvalid, got \(error)")
            }
        }
    }

    func testRejectsNegativeMediaSequence() {
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:-1\n#EXTINF:6.000,\nseg.ts\n"
        XCTAssertThrowsError(try HLSPlaylistParser.parse(text)) { error in
            guard case HLSIngestError.playlistInvalid = error else {
                return XCTFail("expected playlistInvalid, got \(error)")
            }
        }
    }

    // AE#359: the master's SUBTITLES group was parsed away, so a live channel that offers WebVTT
    // renditions (every public German broadcaster does) had no subtitle track to select. Fixture is
    // MDR Sachsen's real master, trimmed to one variant and its rendition line.
    func testParsesSubtitleRenditionsAndTheVariantGroup() throws {
        let text = """
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-MEDIA:TYPE=SUBTITLES,NAME="Untertitel",DEFAULT=YES,AUTOSELECT=YES,FORCED=NO,LANGUAGE="de",GROUP-ID="subs",URI="master-subs-1200.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=8500800,CODECS="avc1.64002a,mp4a.40.2",AUDIO="program_audio",SUBTITLES="subs"
        master-1080p-5000.m3u8
        """
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        XCTAssertEqual(master.variants.first?.subtitleGroupID, "subs")
        XCTAssertEqual(master.subtitleRenditions, [
            HLSSubtitleRendition(groupID: "subs", uri: "master-subs-1200.m3u8",
                                 name: "Untertitel", language: "de",
                                 isDefault: true, isForced: false)
        ])
    }

    func testMasterWithoutSubtitlesParsesUnchanged() throws {
        let text = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1000
        v.m3u8
        """
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        XCTAssertTrue(master.subtitleRenditions.isEmpty)
        XCTAssertNil(master.variants.first?.subtitleGroupID)
    }

    // An EXT-X-MEDIA line without a URI describes something muxed into the variant, not a fetchable
    // rendition; taking it would publish a track whose playlist does not exist.
    func testSubtitleRenditionWithoutURIIsIgnored() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=SUBTITLES,NAME="CC",GROUP-ID="subs",LANGUAGE="en"
        #EXT-X-STREAM-INF:BANDWIDTH=1000,SUBTITLES="subs"
        v.m3u8
        """
        guard case .master(let master) = try HLSPlaylistParser.parse(text) else {
            return XCTFail("expected master playlist")
        }
        XCTAssertTrue(master.subtitleRenditions.isEmpty)
    }

    func testResolvesRelativeAndAbsoluteURIs() {
        let base = URL(string: "https://cdn.example.com/live/ch1/index.m3u8")!
        XCTAssertEqual(
            HLSPlaylistParser.resolve(uri: "seg1.ts", against: base)?.absoluteString,
            "https://cdn.example.com/live/ch1/seg1.ts"
        )
        XCTAssertEqual(
            HLSPlaylistParser.resolve(uri: "/abs/seg1.ts", against: base)?.absoluteString,
            "https://cdn.example.com/abs/seg1.ts"
        )
        XCTAssertEqual(
            HLSPlaylistParser.resolve(uri: "https://other.example.com/s.ts", against: base)?.absoluteString,
            "https://other.example.com/s.ts"
        )
    }

    // AE#1249: a growing recording is only taken when it says EVENT.
    private func mediaType(_ line: String?) throws -> HLSPlaylistType? {
        let tag = line.map { "\($0)\n" } ?? ""
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n\(tag)#EXTINF:6,\na.ts\n"
        guard case .media(let media) = try HLSPlaylistParser.parse(text) else {
            XCTFail("expected media playlist")
            return nil
        }
        return media.playlistType
    }

    func testPlaylistTypeEventIsParsed() throws {
        XCTAssertEqual(try mediaType("#EXT-X-PLAYLIST-TYPE:EVENT"), .event)
    }

    func testPlaylistTypeVODIsParsed() throws {
        XCTAssertEqual(try mediaType("#EXT-X-PLAYLIST-TYPE:VOD"), .vod)
    }

    func testPlaylistTypeAbsentOrUnknownIsNil() throws {
        XCTAssertNil(try mediaType(nil))
        XCTAssertNil(try mediaType("#EXT-X-PLAYLIST-TYPE:BOGUS"))
    }
}
