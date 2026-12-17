import Testing
import Foundation
@testable import AetherEngine
import AetherLibavcodec

// MARK: - Synthetic frames

@Suite("IEC 61937 packing", .timeLimit(.minutes(3)))
struct IEC61937PackerTests {

    /// An AC-3 frame is only read for its bitstream mode (byte 5, low three bits); the rest is payload.
    @Test("an AC-3 frame becomes one 6144-byte burst with preamble, swapped payload and zero padding")
    func ac3Burst() throws {
        var packer = IEC61937Packer(codec: .ac3)
        let frame: [UInt8] = [0x0B, 0x77, 0xAA, 0xBB, 0x10, 0x43, 0x01, 0x02, 0x03]
        let burst = try #require(try frame.withUnsafeBytes { try packer.pack($0) })
        #expect(burst.bytes.count == 6144)
        #expect(burst.frames == 1536)
        // Pa Pb, then Pc = AC-3 (1) with bsmod 3, then Pd = length in bits of the even-aligned frame.
        #expect(Array(burst.bytes[0..<8]) == [0x72, 0xF8, 0x1F, 0x4E, 0x01, 0x03, 0x50, 0x00])
        #expect(Array(burst.bytes[8..<16]) == [0x77, 0x0B, 0xBB, 0xAA, 0x43, 0x10, 0x02, 0x01])
        // A last odd byte goes out MSB-aligned in its own word.
        #expect(Array(burst.bytes[16..<18]) == [0x00, 0x03])
        #expect(burst.bytes[18...].allSatisfy { $0 == 0 })
    }

    @Test("E-AC-3 holds frames until they cover six blocks, then sends one 24576-byte burst")
    func eac3CollectsSixBlocks() throws {
        var packer = IEC61937Packer(codec: .eac3)
        // bsid 16, fscod 0, numblkscod 1 (two blocks): three frames make one burst.
        let frame: [UInt8] = [0x0B, 0x77, 0x00, 0x10, 0x10, 0x80, 0x00, 0x00]
        let first = try frame.withUnsafeBytes { try packer.pack($0) }
        let second = try frame.withUnsafeBytes { try packer.pack($0) }
        let third = try #require(try frame.withUnsafeBytes { try packer.pack($0) })
        #expect(first == nil)
        #expect(second == nil)
        #expect(third.bytes.count == 24576)
        // Pc = 21 (E-AC-3), Pd = the collected bytes.
        #expect(Array(third.bytes[4..<8]) == [21, 0, 24, 0])
        #expect(IEC61937Packer.outputSampleRate(codec: .eac3, sourceSampleRate: 48_000) == 192_000)
    }

    @Test("a reset drops a half-collected E-AC-3 burst")
    func eac3ResetDropsHeldFrames() throws {
        var packer = IEC61937Packer(codec: .eac3)
        let twoBlocks: [UInt8] = [0x0B, 0x77, 0x00, 0x10, 0x10, 0x80, 0x00, 0x00]
        _ = try twoBlocks.withUnsafeBytes { try packer.pack($0) }
        packer.reset()
        _ = try twoBlocks.withUnsafeBytes { try packer.pack($0) }
        _ = try twoBlocks.withUnsafeBytes { try packer.pack($0) }
        let burst = try #require(try twoBlocks.withUnsafeBytes { try packer.pack($0) })
        #expect(Array(burst.bytes[6..<8]) == [24, 0])
    }

    @Test("a DTS frame that is not a 16-bit big-endian core is refused")
    func dtsRefusesOtherSync() {
        var packer = IEC61937Packer(codec: .dts)
        let substream: [UInt8] = [0x64, 0x58, 0x20, 0x25, 0, 0, 0, 0, 0]
        #expect(throws: IEC61937Packer.PackError.badSyncWord(0x6458_2025)) {
            _ = try substream.withUnsafeBytes { try packer.pack($0) }
        }
    }
}

// MARK: - Against ffmpeg

/// Local-only, like the other media suites: the inputs and `ffmpeg -c copy -f spdif` output live under
/// `Fixtures/user/iec61937`. Regenerate with:
///
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0" -t 1 -c:a ac3 -b:a 448k tone51.ac3
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=7.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0|SL=c0|SR=c0" -t 1 -c:a eac3 -b:a 768k tone71.eac3
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0" -t 1 -c:a dca -strict -2 tone51.dts
///     ffmpeg -i fate-suite/dts/master_audio_7.1_24bit.dts -c copy -t 1 ma71.dts
///     for f in *.ac3 *.eac3 *.dts *.ec3; do ffmpeg -i $f -c copy -f spdif $f.spdif; done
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

@Suite("IEC 61937 packing matches ffmpeg's spdif muxer", .timeLimit(.minutes(3)),
       .enabled(if: iecFixturesExist(), "generate Fixtures/user/iec61937 (see the comment above)"))
struct IEC61937PackerReferenceTests {

    @Test("byte for byte", arguments: [
        ("tone51.ac3", IEC61937Packer.Codec.ac3),
        ("tone71.eac3", .eac3),
        ("joc.ec3", .eac3),
        ("tone51.dts", .dts),
        ("ma71.dts", .dts),
    ])
    func matches(name: String, codec: IEC61937Packer.Codec) throws {
        let input = iecFixture(name)
        try #require(FileManager.default.fileExists(atPath: input.path), "missing \(name)")
        let expected = try Data(contentsOf: iecFixture(name + ".spdif"))

        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: input)
        let index = demuxer.audioStreamIndex
        var packer = IEC61937Packer(codec: codec)
        var produced = [UInt8]()
        while let pkt = try demuxer.readPacket() {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            defer { trackedPacketFree(&p) }
            guard pkt.pointee.stream_index == index, let data = pkt.pointee.data, pkt.pointee.size > 0 else { continue }
            if let burst = try packer.pack(UnsafeRawBufferPointer(start: data, count: Int(pkt.pointee.size))) {
                produced.append(contentsOf: burst.bytes)
            }
        }
        #expect(produced.count == expected.count)
        let firstDifference = zip(produced, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset
        #expect(firstDifference == nil, "first differing byte at \(firstDifference ?? -1)")
    }
}
