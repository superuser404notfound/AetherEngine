import Foundation

/// Sets the dialogue level of AC-3 and E-AC-3 frames to -31, the value at which a decoder attenuates
/// nothing (`LoadOptions.audioBitstreamIgnoresDialnorm`). Field positions and checksums: ATSC A/52,
/// 5.3 and 7.10 for AC-3, E.1.2 for E-AC-3.
///
/// Every frame in the packet changes, dependent substreams too: a decoder that reads the level per
/// substream would otherwise play the channels of a 7.1 track at two levels.
///
/// The checksum is corrected by the difference instead of computed anew, so a frame that arrived damaged
/// still fails its check at the receiver.
enum DolbyDialnorm {

    static let unattenuated = 31

    /// Returns the level the first frame carried (1...31, meaning -1 to -31 dB; 0 is reserved), nil when
    /// the packet does not start with a frame this can read. What follows an unreadable frame stays as it is.
    @discardableResult
    static func neutralize(_ packet: UnsafeMutableBufferPointer<UInt8>) -> Int? {
        var first: Int?
        var offset = 0
        while offset < packet.count {
            let rest = UnsafeMutableBufferPointer(rebasing: packet[offset...])
            guard let (level, size) = neutralizeFrame(rest) else { break }
            if first == nil { first = level }
            offset += size
        }
        return first
    }

    private static func neutralizeFrame(_ frame: UnsafeMutableBufferPointer<UInt8>) -> (level: Int, size: Int)? {
        guard frame.count >= 16, frame[0] == 0x0B, frame[1] == 0x77 else { return nil }
        let bitstreamID = frame[5] >> 3
        let isEnhanced = bitstreamID > 10
        // 9 and 10 are the half and quarter rate variants, which no transport carries.
        guard bitstreamID <= 8 || (11...16).contains(bitstreamID),
              let size = isEnhanced ? enhancedFrameSize(frame) : ac3FrameSize(frame),
              // Room for the bytes changed below and the checksum behind them.
              size >= 18, size <= frame.count else { return nil }

        let codingMode: Int
        var levelBit: Int
        if isEnhanced {
            codingMode = Int(frame[4] >> 1) & 7
            levelBit = 45
        } else {
            codingMode = Int(frame[6] >> 5)
            levelBit = 51
            if codingMode & 1 != 0, codingMode != 1 { levelBit += 2 }
            if codingMode & 4 != 0 { levelBit += 2 }
            if codingMode == 2 { levelBit += 2 }
            levelBit += 1
        }
        let level = bits(frame, at: levelBit, count: 5)

        // Nothing changes behind byte 15: the second level of dual mono ends there at the latest.
        let head = 4..<16
        let before = Array(frame[head])
        setUnattenuated(frame, at: levelBit)
        if codingMode == 0 {
            // Dual mono carries a second level behind the first one's optional fields.
            var bit = levelBit + 5
            bit += bits(frame, at: bit, count: 1) == 1 ? 9 : 1
            if !isEnhanced {
                bit += bits(frame, at: bit, count: 1) == 1 ? 9 : 1
                bit += bits(frame, at: bit, count: 1) == 1 ? 8 : 1
            }
            setUnattenuated(frame, at: bit)
        }
        let change = zip(before, frame[head]).map { $0 ^ $1 }
        guard change.contains(where: { $0 != 0 }) else { return (level, size) }

        var remainder: UInt16 = 0
        for byte in change { remainder = shiftedIn(byte, remainder) }
        let checksumAt: Int
        if isEnhanced {
            // One checksum at the end, over everything behind the sync word.
            checksumAt = size - 2
            for _ in head.upperBound..<checksumAt { remainder = shiftedIn(0, remainder) }
        } else {
            // The first checksum sits in front of what it covers, so the remainder runs backwards to it.
            // With that part back at zero, the second one at the end of the frame still holds.
            checksumAt = 2
            for _ in 0..<(16 + head.count * 8) {
                if remainder & 1 == 1 {
                    remainder = (remainder ^ 0x8005) >> 1 | 0x8000
                } else {
                    remainder >>= 1
                }
            }
        }
        frame[checksumAt] ^= UInt8(remainder >> 8)
        frame[checksumAt + 1] ^= UInt8(remainder & 0xFF)
        return (level, size)
    }

    /// One byte through x^16 + x^15 + x^2 + 1.
    private static func shiftedIn(_ byte: UInt8, _ remainder: UInt16) -> UInt16 {
        var value = remainder ^ UInt16(byte) << 8
        for _ in 0..<8 {
            let carries = value & 0x8000 != 0
            value <<= 1
            if carries { value ^= 0x8005 }
        }
        return value
    }

    private static func bits(_ frame: UnsafeMutableBufferPointer<UInt8>, at position: Int, count: Int) -> Int {
        // Written out in steps, the one-line reduce was too much for Xcode 26's type checker.
        var value = 0
        for bit in position..<position + count {
            let shifted = frame[bit >> 3] >> UInt8(7 - (bit & 7))
            value = value << 1 | Int(shifted & 1)
        }
        return value
    }

    private static func setUnattenuated(_ frame: UnsafeMutableBufferPointer<UInt8>, at position: Int) {
        for bit in position..<position + 5 { frame[bit >> 3] |= 0x80 >> UInt8(bit & 7) }
    }

    private static func enhancedFrameSize(_ frame: UnsafeMutableBufferPointer<UInt8>) -> Int? {
        guard frame[2] >> 6 != 3 else { return nil }
        return ((Int(frame[2] & 7) << 8 | Int(frame[3])) + 1) * 2
    }

    /// A/52 table 5.18.
    private static func ac3FrameSize(_ frame: UnsafeMutableBufferPointer<UInt8>) -> Int? {
        let kilobits = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640]
        let code = Int(frame[4] & 0x3F)
        guard code >> 1 < kilobits.count else { return nil }
        let rate = kilobits[code >> 1]
        switch frame[4] >> 6 {
        case 0: return rate * 4
        case 1: return (rate * 1000 * 1536 / 44_100 / 16 + (code & 1)) * 2
        case 2: return rate * 6
        default: return nil
        }
    }
}
