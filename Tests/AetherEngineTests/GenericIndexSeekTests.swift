import Testing
import Foundation
import AetherLibavcodec
@testable import AetherEngine

/// A raw MP3 or WAV has no timestamps in its packets. libavformat numbers them from the timestamp a seek
/// leaves on the stream, and a second flush after the seek reset that to 0, so the audio-only FFmpeg host
/// took a seek to the middle for the end of the file.
@Suite("A seek in a generic-index file keeps its landing timestamp")
struct GenericIndexSeekTests {

    @Test("only a landed time seek on a generic-index demuxer skips the trailing flush")
    func flushDecision() {
        #expect(Demuxer.keepsLandingTimestamps(landedTimestampSeek: true, genericIndex: true))
        // A failed seek, or a scan the read deadline cut short, may leave packets and parser state behind.
        #expect(!Demuxer.keepsLandingTimestamps(landedTimestampSeek: false, genericIndex: true))
        #expect(!Demuxer.keepsLandingTimestamps(landedTimestampSeek: true, genericIndex: false))
        #expect(!Demuxer.keepsLandingTimestamps(landedTimestampSeek: false, genericIndex: false))
    }

    @Test("the first packet after a seek carries the target's time", .timeLimit(.minutes(3)),
          arguments: ["mp3", "wav"])
    func seekLandsAtTarget(kind: String) async throws {
        let url = kind == "mp3"
            ? try GaplessAudioFixture.writeSilentMP3(seconds: 8)
            : try GaplessAudioFixture.writeWAV(seconds: 8)
        defer { try? FileManager.default.removeItem(at: url) }
        let demuxer = Demuxer()
        try demuxer.open(url: url)
        defer { demuxer.close() }
        let index = demuxer.audioStreamIndex
        let timeBase = try #require(demuxer.stream(at: index)?.pointee.time_base)
        let landed = await demuxer.seekBounded(to: 4, timeout: 5, on: DispatchQueue(label: "generic-index-seek"))
        #expect(landed == .landed)
        let packet = try #require(try demuxer.readPacket())
        defer { var p: UnsafeMutablePointer<AVPacket>? = packet; trackedPacketFree(&p) }
        let seconds = Double(packet.pointee.pts) * Double(timeBase.num) / Double(timeBase.den)
        #expect(abs(seconds - 4) < 0.1, "landed at \(seconds) s")
    }
}
