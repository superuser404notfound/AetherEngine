import Foundation
import os

/// Writes a real FLAC file without an encoder, so a test can open it with `Demuxer` and drive code that
/// reads a probed stream: a short sine (verbatim subframes), or silence of any length (constant ones).
enum GaplessAudioFixture {
    static let blockSize = 4096

    /// The length is rounded up to whole 4096-sample blocks, so every frame has the STREAMINFO size.
    /// `comments` go into a Vorbis comment block in order ("TITLE=A", "CHAPTER001=00:00:00.000",
    /// "CHAPTER001NAME=Intro"), which FFmpeg reads as tags and chapters.
    /// `silent` writes constant subframes of zero, about 14 bytes a frame, so a long file costs nothing
    /// to build.
    ///
    /// The bytes of each variant are built once per process. Most callers are main-actor tests, and in an
    /// unoptimised build the sine and its checksum held the main thread long enough, over some seventy
    /// calls, for other main-actor tests to run out of their three minutes (AE#1325).
    static func writeFLAC(seconds: Double, sampleRate: Int = 44100, channels: Int = 2,
                          comments: [String] = [], silent: Bool = false) throws -> URL {
        let key = "\(seconds)|\(sampleRate)|\(channels)|\(silent)|\(comments)"
        let bytes: Data
        if let known = flacFiles.withLock({ $0[key] }) {
            bytes = known
        } else {
            bytes = flacBytes(seconds: seconds, sampleRate: sampleRate, channels: channels,
                              comments: comments, silent: silent)
            flacFiles.withLock { $0[key] = bytes }
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gapless-fixture-\(UUID().uuidString).flac")
        try bytes.write(to: url)
        return url
    }

    private static let flacFiles = OSAllocatedUnfairLock(initialState: [String: Data]())

    private static func flacBytes(seconds: Double, sampleRate: Int, channels: Int,
                                  comments: [String], silent: Bool) -> Data {
        let blocks = max(1, Int((seconds * Double(sampleRate) / Double(blockSize)).rounded(.up)))
        precondition(blocks < 0xD800, "frame number is written as a Unicode scalar")
        precondition((1...8).contains(channels))
        let total = blocks * blockSize

        var out = Data("fLaC".utf8)
        out.append(comments.isEmpty ? 0x80 : 0x00)  // STREAMINFO, last block unless comments follow
        out.append(contentsOf: [0, 0, 34])
        out.append(contentsOf: be16(UInt16(blockSize)) + be16(UInt16(blockSize)))
        out.append(contentsOf: [0, 0, 0, 0, 0, 0])  // frame size bounds unknown
        let packed: UInt64 = UInt64(sampleRate) << 44 | UInt64(channels - 1) << 41 | UInt64(15) << 36 | UInt64(total)
        for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((packed >> UInt64(shift)) & 0xFF)) }
        out.append(contentsOf: [UInt8](repeating: 0, count: 16))  // MD5 unset
        if !comments.isEmpty {
            var block = Data(le32(0))  // empty vendor string
            block.append(contentsOf: le32(UInt32(comments.count)))
            for comment in comments {
                let bytes = Data(comment.utf8)
                block.append(contentsOf: le32(UInt32(bytes.count)))
                block.append(bytes)
            }
            out.append(0x84)  // last metadata block, VORBIS_COMMENT
            out.append(contentsOf: [UInt8(block.count >> 16 & 0xFF), UInt8(block.count >> 8 & 0xFF), UInt8(block.count & 0xFF)])
            out.append(block)
        }

        let rateCode: UInt8 = switch sampleRate {
        case 48000: 0b1010
        case 44100: 0b1001
        case 32000: 0b1000
        default: preconditionFailure("unsupported fixture rate \(sampleRate)")
        }
        for block in 0..<blocks {
            var samples: [UInt8] = []
            if !silent {
                samples.reserveCapacity(blockSize * 2)
                for i in 0..<blockSize {
                    let t = Double(block * blockSize + i) / Double(sampleRate)
                    let sample = UInt16(bitPattern: Int16(sin(2 * .pi * 440 * t) * 8000))
                    samples.append(UInt8(sample >> 8))
                    samples.append(UInt8(sample & 0xFF))
                }
            }
            var frame = Data([0xFF, 0xF8, 0b1100_0000 | rateCode, UInt8(channels - 1) << 4 | 0b1000])
            frame.append(contentsOf: String(UnicodeScalar(UInt16(block))!).utf8)  // FLAC codes it like UTF-8
            frame.append(crc8(frame))
            for _ in 0..<channels {
                if silent {
                    frame.append(contentsOf: [0x00, 0, 0])  // constant subframe, one 16-bit zero
                    continue
                }
                frame.append(0x02)  // verbatim subframe
                frame.append(contentsOf: samples)
            }
            frame.append(contentsOf: be16(crc16(frame)))
            out.append(frame)
        }
        return out
    }

    /// Raw MPEG-1 Layer III, mono, 44.1 kHz, 128 kbit/s, no ID3 or Xing header. Every frame is a header and
    /// zeroed side info, which decodes to silence, so no encoder is needed. FFmpeg's demuxer for it, like
    /// raw AAC, AC-3 and WAV, stamps its packets from the stream's running timestamp.
    static func writeSilentMP3(seconds: Double) throws -> URL {
        let frames = max(1, Int((seconds * 44100 / 1152).rounded(.up)))
        // 144 * 128000 / 44100, without the padding byte.
        var frame = Data([0xFF, 0xFB, 0x90, 0xC0])
        frame.append(Data(count: 417 - 4))
        var out = Data()
        for _ in 0..<frames { out.append(frame) }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gapless-fixture-\(UUID().uuidString).mp3")
        try out.write(to: url)
        return url
    }

    /// A PCM WAV of the same sine. A raw FLAC file routes to FFmpeg on its own (CoreMedia misplaces
    /// its seeks), so a test that needs the AVPlayer answer opens this instead. `title` goes into a
    /// LIST INFO chunk ahead of the samples.
    static func writeWAV(seconds: Double, sampleRate: Int = 44100, channels: Int = 2,
                         title: String? = nil) throws -> URL {
        let frames = Int(seconds * Double(sampleRate))
        var pcm = Data()
        for i in 0..<frames {
            let sample = le16(UInt16(bitPattern: Int16(sin(2 * .pi * 440 * Double(i) / Double(sampleRate)) * 8000)))
            for _ in 0..<channels { pcm.append(contentsOf: sample) }
        }
        var info = Data()
        if let title {
            var name = Data(title.utf8)
            name.append(0)
            if name.count % 2 == 1 { name.append(0) }
            info.append(Data("LIST".utf8))
            info.append(contentsOf: le32(UInt32(12 + name.count)))
            info.append(Data("INFOINAM".utf8))
            info.append(contentsOf: le32(UInt32(name.count)))
            info.append(name)
        }
        var out = Data("RIFF".utf8)
        out.append(contentsOf: le32(UInt32(36 + info.count + pcm.count)))
        out.append(Data("WAVEfmt ".utf8))
        out.append(contentsOf: le32(16) + le16(1) + le16(UInt16(channels)) + le32(UInt32(sampleRate))
            + le32(UInt32(sampleRate * channels * 2)) + le16(UInt16(channels * 2)) + le16(16))
        out.append(info)
        out.append(Data("data".utf8))
        out.append(contentsOf: le32(UInt32(pcm.count)))
        out.append(pcm)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gapless-fixture-\(UUID().uuidString).wav")
        try out.write(to: url)
        return url
    }

    private static func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    private static func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24)] }

    private static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }

    private static func crc8(_ data: Data) -> UInt8 {
        var crc: UInt8 = 0
        for byte in data {
            crc ^= byte
            for _ in 0..<8 { crc = crc & 0x80 != 0 ? crc << 1 ^ 0x07 : crc << 1 }
        }
        return crc
    }

    private static let crc16Table: [UInt16] = (0..<256).map { index in
        var crc = UInt16(index) << 8
        for _ in 0..<8 { crc = crc & 0x8000 != 0 ? crc << 1 ^ 0x8005 : crc << 1 }
        return crc
    }

    private static func crc16(_ data: Data) -> UInt16 {
        let table = crc16Table
        var crc: UInt16 = 0
        for byte in data { crc = crc << 8 ^ table[Int(crc >> 8 ^ UInt16(byte))] }
        return crc
    }
}
