import Foundation

/// Programs of a live MPEG-TS source with the audio streams a test asks for, made from the long-GOP fixture: its
/// picture on PID 256, its sound on every PID in `audio`, and a table that lists them. 32 s each, with a clock that
/// starts at 1.4 s, so one behind the other is a clock restart.
enum LiveAudioProgramFixture {
    /// `mark` is written into the access unit delimiters. It leaves the picture as it is and makes its bytes differ
    /// from the other programs, or the source would seem to repeat itself. `silent` leaves a stream out for a while,
    /// `later` moves the whole clock ahead by so many seconds, and `soundUntil` ends every sound at a picture's time.
    /// `lag` muxes a stream so many packets of 0.33 s behind the others.
    static func program(audio: [Int], mark: UInt8, silent: (pid: Int, from: Double, to: Double)? = nil,
                        later: Int = 0, soundUntil: Double = .infinity,
                        lag: (pid: Int, packets: Int)? = nil) throws -> [UInt8] {
        let source = [UInt8](try LongGOPTransportStreamFixture.data())
        var out: [UInt8] = []
        var seconds = 0.0
        var held: [[UInt8]] = []
        for at in stride(from: 0, to: source.count - 187, by: 188) {
            var packet = Array(source[at..<(at + 188)])
            let pid = Int(packet[1] & 0x1F) << 8 | Int(packet[2])
            let payload = 4 + (packet[3] & 0x20 != 0 ? 1 + Int(packet[4]) : 0)
            if later > 0 { move(&packet, payload: payload, isMedia: pid == 256 || pid == 257, by: Int64(later) * 90_000) }
            switch pid {
            case 256:
                if packet[1] & 0x40 != 0 {
                    let p = packet[(payload + 9)..<(payload + 14)].map(Int64.init)
                    seconds = Double((p[0] >> 1 & 7) << 30 | p[1] << 22 | (p[2] >> 1) << 15 | p[3] << 7 | p[4] >> 1) / 90_000
                }
                for k in payload..<183 where packet[k..<(k + 5)].elementsEqual([0, 0, 0, 1, 9]) { packet[k + 5] = mark }
                out += packet
            case 257 where seconds >= soundUntil: break
            case 257:
                for stream in audio {
                    if let silent, silent.pid == stream, seconds >= silent.from, seconds < silent.to { continue }
                    packet[1] = packet[1] & 0xE0 | UInt8(stream >> 8)
                    packet[2] = UInt8(stream & 0xFF)
                    if let lag, lag.pid == stream {
                        if packet[1] & 0x40 != 0 { held.append([]) }
                        if held.isEmpty { held.append([]) }
                        held[held.count - 1] += packet
                        if held.count > lag.packets { out += held.removeFirst() }
                        continue
                    }
                    out += packet
                }
            case 4096 where packet[1] & 0x40 != 0:
                out += table(packet, section: payload + 1 + Int(packet[payload]), audio: audio, version: mark >> 4)
            default:
                out += packet
            }
        }
        return out
    }

    private static func move(_ packet: inout [UInt8], payload: Int, isMedia: Bool, by ticks: Int64) {
        if packet[3] & 0x20 != 0, packet[4] >= 7, packet[5] & 0x10 != 0 {
            let base = packet[6..<10].reduce(Int64(0)) { $0 << 8 | Int64($1) } << 1 | Int64(packet[10] >> 7)
            let moved = base + ticks
            for k in 0..<4 { packet[6 + k] = UInt8(truncatingIfNeeded: moved >> Int64(25 - 8 * k)) }
            packet[10] = packet[10] & 0x7F | UInt8(moved & 1) << 7
        }
        guard isMedia, packet[1] & 0x40 != 0 else { return }
        let stamps = packet[payload + 7] >> 6
        for at in stamps == 3 ? [payload + 9, payload + 14] : stamps == 2 ? [payload + 9] : [] {
            let p = packet[at..<(at + 5)].map(Int64.init)
            let moved = ((p[0] >> 1 & 7) << 30 | p[1] << 22 | (p[2] >> 1) << 15 | p[3] << 7 | p[4] >> 1) + ticks
            packet[at] = packet[at] & 0xF1 | UInt8(moved >> 30 & 7) << 1
            packet[at + 1] = UInt8(moved >> 22 & 0xFF)
            packet[at + 2] = UInt8(moved >> 15 & 0x7F) << 1 | 1
            packet[at + 3] = UInt8(moved >> 7 & 0xFF)
            packet[at + 4] = UInt8(moved & 0x7F) << 1 | 1
        }
    }

    private static func table(_ packet: [UInt8], section: Int, audio: [Int], version: UInt8) -> [UInt8] {
        func length(_ at: Int) -> Int { Int(packet[at] & 0x0F) << 8 | Int(packet[at + 1]) }
        let end = section + 3 + length(section + 1) - 4
        var entry = section + 12 + length(section + 10)
        var body = Array(packet[section..<entry])
        while entry < end {
            let next = entry + 5 + length(entry + 3)
            let pid = Int(packet[entry + 1] & 0x1F) << 8 | Int(packet[entry + 2])
            for stream in pid == 257 ? audio : [pid] {
                body += packet[entry..<next]
                body[body.count - (next - entry) + 1] = 0xE0 | UInt8(stream >> 8)
                body[body.count - (next - entry) + 2] = UInt8(stream & 0xFF)
            }
            entry = next
        }
        body[5] = body[5] & 0xC1 | (version & 0x1F) << 1
        body[1] = body[1] & 0xF0 | UInt8((body.count + 1) >> 8)
        body[2] = UInt8((body.count + 1) & 0xFF)
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in body {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? crc << 1 ^ 0x04C1_1DB7 : crc << 1 }
        }
        for shift: UInt32 in [24, 16, 8, 0] { body.append(UInt8(truncatingIfNeeded: crc >> shift)) }
        let whole = Array(packet[0..<section]) + body
        return whole + [UInt8](repeating: 0xFF, count: 188 - whole.count)
    }
}
