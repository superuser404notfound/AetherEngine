import Foundation
import Testing
@testable import AetherEngine

/// A growing recording whose MPEG-TS starts at ffmpeg's 1.4 s, on the software path: the picture stood
/// still without sound until the clock got there, and a seek to the start was published as 1.48 s.
@Suite("A growing HLS recording starts at zero", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct HLSRecordingStartTests {

    @Test("the clock opens on the first sample, and the start is position zero")
    func startsAtZero() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/rec/index.m3u8", Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:32
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-PLAYLIST-TYPE:EVENT
        #EXTINF:32.000,
        s0.ts

        """.utf8), contentType: "application/vnd.apple.mpegurl")
        origin.serve("/rec/s0.ts", try LongGOPTransportStreamFixture.data(), contentType: "video/mp2t")

        let engine = AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        var options = LoadOptions()
        options.preferredDecodePath = .software
        options.autoplay = false
        _ = try await engine.load(url: try #require(URL(string: "\(origin.baseURL)/rec/index.m3u8")), options: options)
        #expect(engine.playbackBackend == .software)
        let zero = engine.softwareClockSessionZero ?? 0
        #expect(zero == 0, "the demuxer took the 1.4 s out: \(zero)")

        engine.play()
        try await waitFor { engine.currentTime > 0.3 }
        #expect(engine.currentTime < 1.3, "no wait for a sample at 1.4 s: \(engine.currentTime)")
        #expect(abs(engine.clock.sourceTime - engine.currentTime) < 0.1, "\(engine.clock.sourceTime)")
        engine.pause()

        await engine.seek(to: 5)
        #expect(abs(engine.currentTime - 5) < 0.2, "\(engine.currentTime)")
        await engine.seek(to: 0)
        try await waitFor { engine.currentTime < 1 }
        #expect(engine.currentTime < 0.2, "\(engine.currentTime)")
        #expect((engine.softwareClockSessionZero ?? 0) == zero, "arming the clock keeps the playlist's zero")
    }
}
