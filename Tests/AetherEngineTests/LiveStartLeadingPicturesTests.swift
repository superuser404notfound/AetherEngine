import CoreMedia
import CoreVideo
import Foundation
import Testing
import AetherLibavcodec
import AetherLibavformat
@testable import AetherEngine

/// A live MPEG-2 channel coded as single fields and joined on a later keyframe showed three pictures of grey
/// blocks: the pictures displayed before that keyframe refer to the group of pictures in front of it.
@Suite("Pictures before the first keyframe of a live start", .timeLimit(.minutes(3)))
struct LiveStartLeadingPicturesTests {

    /// Written on the decoding thread, which is the test's own.
    private final class Shown: @unchecked Sendable { var times: [Double] = []; var levels: [UInt8] = [] }

    /// Keyframes at 0.04, 0.28 and 0.52 s, the later two followed in decode order by the two B pictures shown
    /// before them. Every picture is the same two squares, the left one light.
    private func shown(skips: Bool, seekTo target: Double? = nil, flushes: Bool = false) throws -> Shown {
        let data = try #require(Data(base64Encoded: Self.openGroupsOfPictures, options: .ignoreUnknownCharacters))
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "matroska")
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        var packets: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for packet in packets {
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                trackedPacketFree(&owned)
            }
        }
        while let packet = try demuxer.readPacket() { packets.append(packet) }
        let keyframes = packets.indices.filter { packets[$0].pointee.flags & 1 != 0 }
        try #require(keyframes.count == 3)

        let shown = Shown()
        let decoder = SoftwareVideoDecoder()
        decoder.decodesSingleThreaded = true
        decoder.skipsPicturesBeforeFirstKeyframe = skips
        try decoder.open(stream: stream) { picture, pts, _ in
            shown.times.append(pts.seconds)
            CVPixelBufferLockBaseAddress(picture, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
            let luma = CVPixelBufferGetBaseAddressOfPlane(picture, 0)
            shown.levels.append(luma.map { $0.load(fromByteOffset: 4, as: UInt8.self) } ?? 0)
        }
        defer { decoder.close() }
        for packet in packets[keyframes[1]...] { decoder.decode(packet: packet) }
        if flushes {
            decoder.flush()
            shown.times = []
            shown.levels = []
            if let target { decoder.skipUntilPTS = CMTime(seconds: target, preferredTimescale: 90_000) }
            for packet in packets[keyframes[1]...] { decoder.decode(packet: packet) }
        }
        return shown
    }

    @Test("a live decoder starts with its first keyframe, after an open and after a flush")
    func startsWithTheKeyframe() throws {
        for flushes in [false, true] {
            let first = try #require(try shown(skips: true, flushes: flushes).times.first)
            #expect(abs(first - 0.28) < 0.001)
        }
    }

    @Test("nothing behind the keyframe is lost")
    func keepsTheRest() throws {
        let all = try shown(skips: false), started = try shown(skips: true)
        #expect(started.times == all.times.filter { $0 > 0.279 })
        #expect(Set(started.levels).count == 1, "every picture shown is whole")
        #expect(all.times.contains { $0 < 0.279 } && Set(all.levels).count > 1, "the clip shows the fault")
    }

    @Test("a seek target behind the keyframe still decides")
    func seekTargetStays() throws {
        let first = try #require(try shown(skips: true, seekTo: 0.36, flushes: true).times.first)
        #expect(abs(first - 0.36) < 0.001)
    }

    private static let openGroupsOfPictures = """
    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
    94EB8YIBofCCAo8=
    """
}
