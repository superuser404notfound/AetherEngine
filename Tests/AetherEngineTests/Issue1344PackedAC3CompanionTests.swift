import Testing
import Foundation
import AetherLibavutil
@testable import AetherEngine

/// AE#1344: a packed AC-3 or E-AC-3 rendition was handed to the ADTS demuxer, which found no audio in it.
@Suite("AE#1344 packed AC-3 companion", .offCooperativePool, .timeLimit(.minutes(3)))
struct Issue1344PackedAC3CompanionTests {

    /// First bytes of a sync frame from Apple's img_bipbop_adv_example_ts, a2 and a3.
    private static let ac3Head: [UInt8] = [0x0B, 0x77, 0xB8, 0xE0, 0x1C, 0x30, 0xE1, 0xDF]
    private static let eac3Head: [UInt8] = [0x0B, 0x77, 0x01, 0x7F, 0x3F, 0x86, 0xFF, 0xE1]
    private static let adtsHead: [UInt8] = [0xFF, 0xF1, 0x4C, 0x80, 0x28, 0x5F, 0xFC, 0x21]

    /// Apple's 73-byte tag: one PRIV frame with the program clock.
    private static func tag(timestamp: UInt32) -> [UInt8] {
        let owner = [UInt8](PackedAudioID3.appleTimestampOwner.utf8) + [0]
        let clock = [0, 0, 0, 0] + (0..<4).map { UInt8(truncatingIfNeeded: timestamp >> (24 - 8 * $0)) }
        let body = owner + clock
        let frame = [UInt8]("PRIV".utf8) + [0, 0, 0, UInt8(body.count), 0, 0] + body
        return [UInt8]("ID3".utf8) + [4, 0, 0, 0, 0, 0, UInt8(frame.count)] + frame
    }

    private static func frames(_ head: [UInt8], marker: UInt8) -> [UInt8] {
        head + [UInt8](repeating: marker, count: 400)
    }

    @Test("the syncword behind the tag names the codec, and anything else stays with the ADTS demuxer")
    func detectsCodec() {
        let tag = Self.tag(timestamp: 900_000)
        #expect(PackedAudioCodec.detect(in: Data(tag + Self.ac3Head)) == .ac3)
        #expect(PackedAudioCodec.detect(in: Data(tag + Self.eac3Head)) == .eac3)
        #expect(PackedAudioCodec.detect(in: Data(tag + tag + Self.eac3Head)) == .eac3)
        #expect(PackedAudioCodec.detect(in: Data(tag + Self.adtsHead)) == .aac)
        #expect(PackedAudioCodec.detect(in: Data(tag)) == .aac)
    }

    @Test("only complete leading tags are stripped")
    func stripsLeadingTags() {
        let tag = Self.tag(timestamp: 1)
        #expect(PackedAudioID3.strippingLeadingTags(from: Data(tag + Self.ac3Head)) == Data(Self.ac3Head))
        #expect(PackedAudioID3.strippingLeadingTags(from: Data(tag)).isEmpty)
        #expect(PackedAudioID3.strippingLeadingTags(from: Data(tag.dropLast())) == Data(tag.dropLast()))
        #expect(PackedAudioID3.strippingLeadingTags(from: Data(Self.ac3Head)) == Data(Self.ac3Head))
        var footed = tag
        footed[5] = 0x10
        footed += [UInt8]("3DI".utf8) + [UInt8](repeating: 0, count: 7)
        #expect(PackedAudioID3.strippingLeadingTags(from: Data(footed + Self.ac3Head)) == Data(Self.ac3Head))
    }

    @Test("the companion names the AC-3 demuxers and keeps every segment's tag out of the stream",
          arguments: ["ac3", "eac3", "aac"])
    func companionStream(codec: String) async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        let head = codec == "ac3" ? Self.ac3Head : codec == "eac3" ? Self.eac3Head : Self.adtsHead
        let audio = (0..<2).map { Self.frames(head, marker: UInt8($0 + 1)) }
        let tagged = audio.enumerated().map { Self.tag(timestamp: 900_000 + UInt32($0.offset) * 360_000) + $0.element }
        let playlist = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:4", "#EXT-X-MEDIA-SEQUENCE:0",
                        "#EXTINF:4.0,", "seg0", "#EXTINF:4.0,", "seg1", "#EXT-X-ENDLIST"].joined(separator: "\n")
        origin.serve("/a/audio.m3u8", Data(playlist.utf8))
        for (k, bytes) in tagged.enumerated() { origin.serve("/a/seg\(k)", Data(bytes), contentType: "audio/\(codec)") }

        let reader = HLSLiveIngestReader(
            playlistURL: try #require(URL(string: origin.baseURL + "/a/audio.m3u8")),
            httpHeaders: [:], role: .companionAudio)
        defer { reader.close() }
        #expect(reader.resolveSegmentFormatHint() == codec)
        #expect(reader.packedAudioTimestampOffset90k == 900_000)
        // The ADTS demuxer handles the tags itself, so that stream is left as the origin sent it.
        #expect(try await Self.drain(reader) == Data((codec == "aac" ? tagged : audio).flatMap { $0 }))
    }

    @Test("44.1 kHz AC-3 stays in step although its frame is no whole number of 90 kHz ticks")
    func clockCountsSamples() {
        var clock = HLSSegmentProducer.PackedAudioSynthClock(
            startPts: 1000, fallbackDurationPts: 3134, timeBase: AVRational(num: 1, den: 90000), sampleRate: 44100)
        // 44100 frames are exactly 1536 s.
        for _ in 0..<44100 { _ = clock.stamp(packetDuration: 3134) }
        #expect(clock.stamp(packetDuration: 3134) == 1000 + 1536 * 90000)
    }

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var data = Data()
        var done = false
    }

    private static func drain(_ reader: any IOReader) async throws -> Data {
        let box = Box()
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 32 * 1024)
            while true {
                let n = buf.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32($0.count)) }
                if n <= 0 { break }
                box.lock.withLock { box.data.append(contentsOf: buf[0..<Int(n)]) }
            }
            box.lock.withLock { box.done = true }
        }
        try await waitFor { box.lock.withLock { box.done } }
        return box.lock.withLock { box.data }
    }
}
