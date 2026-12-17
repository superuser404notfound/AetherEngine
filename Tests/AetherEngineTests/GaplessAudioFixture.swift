import Foundation

/// Writes a short sine as a real FLAC file (verbatim subframes, no encoder needed), so a test can
/// open it with `Demuxer` and drive code that reads a probed stream.
enum GaplessAudioFixture {
    static let blockSize = 4096

    /// The length is rounded up to whole 4096-sample blocks, so every frame has the STREAMINFO size.
    static func writeFLAC(seconds: Double, sampleRate: Int = 44100, channels: Int = 2) throws -> URL {
        let blocks = max(1, Int((seconds * Double(sampleRate) / Double(blockSize)).rounded(.up)))
        precondition(blocks < 128, "frame number is written as a single UTF-8 byte")
        precondition((1...8).contains(channels))
        let total = blocks * blockSize

        var out = Data("fLaC".utf8)
        out.append(0x80)  // last metadata block, STREAMINFO
        out.append(contentsOf: [0, 0, 34])
        out.append(contentsOf: be16(UInt16(blockSize)) + be16(UInt16(blockSize)))
        out.append(contentsOf: [0, 0, 0, 0, 0, 0])  // frame size bounds unknown
        let packed: UInt64 = UInt64(sampleRate) << 44 | UInt64(channels - 1) << 41 | UInt64(15) << 36 | UInt64(total)
        for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((packed >> UInt64(shift)) & 0xFF)) }
        out.append(contentsOf: [UInt8](repeating: 0, count: 16))  // MD5 unset

        let rateCode: UInt8 = switch sampleRate {
        case 48000: 0b1010
        case 44100: 0b1001
        case 32000: 0b1000
        default: preconditionFailure("unsupported fixture rate \(sampleRate)")
        }
        for block in 0..<blocks {
            var frame = Data([0xFF, 0xF8, 0b1100_0000 | rateCode, UInt8(channels - 1) << 4 | 0b1000, UInt8(block)])
            frame.append(crc8(frame))
            for _ in 0..<channels {
                frame.append(0x02)  // verbatim subframe
                for i in 0..<blockSize {
                    let t = Double(block * blockSize + i) / Double(sampleRate)
                    frame.append(contentsOf: be16(UInt16(bitPattern: Int16(sin(2 * .pi * 440 * t) * 8000))))
                }
            }
            frame.append(contentsOf: be16(crc16(frame)))
            out.append(frame)
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gapless-fixture-\(UUID().uuidString).flac")
        try out.write(to: url)
        return url
    }

    /// A PCM WAV of the same sine. A raw FLAC file routes to FFmpeg on its own (CoreMedia misplaces
    /// its seeks), so a test that needs the AVPlayer answer opens this instead.
    static func writeWAV(seconds: Double, sampleRate: Int = 44100, channels: Int = 2) throws -> URL {
        let frames = Int(seconds * Double(sampleRate))
        var pcm = Data()
        for i in 0..<frames {
            let sample = le16(UInt16(bitPattern: Int16(sin(2 * .pi * 440 * Double(i) / Double(sampleRate)) * 8000)))
            for _ in 0..<channels { pcm.append(contentsOf: sample) }
        }
        var out = Data("RIFF".utf8)
        out.append(contentsOf: le32(UInt32(36 + pcm.count)))
        out.append(Data("WAVEfmt ".utf8))
        out.append(contentsOf: le32(16) + le16(1) + le16(UInt16(channels)) + le32(UInt32(sampleRate))
            + le32(UInt32(sampleRate * channels * 2)) + le16(UInt16(channels * 2)) + le16(16))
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

    private static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 { crc = crc & 0x8000 != 0 ? crc << 1 ^ 0x8005 : crc << 1 }
        }
        return crc
    }
}
