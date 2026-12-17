import Testing
import Foundation
@testable import AetherEngine
import AetherLibavcodec

/// Local-only, like the other media suites: the inputs and `ffmpeg -c copy -f spdif` output live under
/// `Fixtures/user/iec61937`. Regenerate with:
///
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0" -t 1 -c:a ac3 -b:a 448k tone51.ac3
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=7.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0|SL=c0|SR=c0" -t 1 -c:a eac3 -b:a 768k tone71.eac3
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0" -t 1 -c:a dca -strict -2 tone51.dts
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0" -t 1 -c:a truehd -strict -2 tone51.thd
///     ffmpeg -i fate-suite/dts/master_audio_7.1_24bit.dts -c copy -t 1 ma71.dts
///     for f in *.ac3 *.eac3 *.dts *.ec3 *.thd; do ffmpeg -i $f -c copy -f spdif $f.spdif; done
///     ffmpeg -i ma71.dts -c copy -f spdif -dtshd_rate 192000 ma71.dts.hd.spdif
///
/// `joc.ec3` is any E-AC-3 JOC elementary stream.
private func iecFixture(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/user/iec61937").appendingPathComponent(name)
}

private func iecFixturesExist() -> Bool {
    FileManager.default.fileExists(atPath: iecFixture("tone51.ac3.spdif").path)
}

@Suite("SpdifMuxer writes what ffmpeg -f spdif writes", .timeLimit(.minutes(3)),
       .enabled(if: iecFixturesExist(), "generate Fixtures/user/iec61937 (see the comment above)"))
struct SpdifMuxerTests {

    @Test("byte for byte", arguments: [
        ("tone51.ac3", "tone51.ac3.spdif", SpdifMuxer.Codec.ac3),
        ("tone71.eac3", "tone71.eac3.spdif", .eac3),
        ("joc.ec3", "joc.ec3.spdif", .eac3),
        ("tone51.dts", "tone51.dts.spdif", .dts),
        ("ma71.dts", "ma71.dts.spdif", .dts),
        ("ma71.dts", "ma71.dts.hd.spdif", .dtsHD),
        ("tone51.thd", "tone51.thd.spdif", .trueHD),
    ])
    func matches(name: String, reference: String, codec: SpdifMuxer.Codec) throws {
        let input = iecFixture(name)
        try #require(FileManager.default.fileExists(atPath: input.path), "missing \(name)")
        let expected = try Data(contentsOf: iecFixture(reference))

        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: input)
        let index = demuxer.audioStreamIndex
        let stream = try #require(demuxer.stream(at: index))
        let muxer = try SpdifMuxer(codec: codec, codecpar: stream.pointee.codecpar)
        var produced = [UInt8]()
        while let pkt = try demuxer.readPacket() {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            defer { trackedPacketFree(&p) }
            guard pkt.pointee.stream_index == index, pkt.pointee.size > 0 else { continue }
            produced.append(contentsOf: try muxer.write(pkt))
        }
        #expect(produced.count % muxer.bytesPerFrame == 0)
        #expect(produced.count == expected.count)
        let firstDifference = zip(produced, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset
        #expect(firstDifference == nil, "first differing byte at \(firstDifference ?? -1)")
    }

    @Test("a reset in the middle leaves only whole E-AC-3 bursts")
    func resetLeavesWholeBursts() throws {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: iecFixture("tone71.eac3"))
        let index = demuxer.audioStreamIndex
        let stream = try #require(demuxer.stream(at: index))
        let muxer = try SpdifMuxer(codec: .eac3, codecpar: stream.pointee.codecpar)
        var outputs: [Int] = []
        while let pkt = try demuxer.readPacket(), outputs.count < 8 {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            defer { trackedPacketFree(&p) }
            guard pkt.pointee.stream_index == index else { continue }
            if outputs.count == 1 { try muxer.reset() }
            outputs.append(try muxer.write(pkt).count)
        }
        #expect(outputs.allSatisfy { $0 == 0 || $0 == 24576 })
    }

    @Test("the passthrough codec follows codec and DTS profile")
    func codecChoice() {
        #expect(SoftwareBitstreamPassthrough.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS) == .dts)
        #expect(SoftwareBitstreamPassthrough.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA) == .dtsHD)
        #expect(SoftwareBitstreamPassthrough.codec(for: AV_CODEC_ID_TRUEHD) == .trueHD)
        #expect(SoftwareBitstreamPassthrough.codec(for: AV_CODEC_ID_AAC) == nil)
        #expect(SpdifMuxer.Codec.eac3.outputSampleRate(sourceSampleRate: 48_000) == 192_000)
        #expect(SpdifMuxer.Codec.trueHD.channels == 8)
    }
}
