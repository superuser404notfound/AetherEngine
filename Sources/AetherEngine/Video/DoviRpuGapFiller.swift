import Foundation
import AetherLibavcodec

/// Gives every Dolby Vision frame an RPU, carrying the last one seen onto frames that arrive without.
///
/// Apple's Dolby Vision decoder drops a frame that has no RPU, and every frame that references it.
/// A remux that lost the RPU (and enhancement layer) on 11 of every 24 frames played as one picture
/// per second on the native route, the GOP's IRAP alone, while the base layer on its own played at
/// full rate (measured on macOS with `play --present-times`: 28 frames in 30 s with the gaps, 696 with
/// them filled by the previous RPU). Carrying the previous RPU keeps the stream in Dolby Vision; a
/// frame right after a cut can show its neighbour's trims for a frame, which is far less visible than
/// a stall.
///
/// Runs after the P7 to 8.1 conversion, so the carried RPU is already in the output profile. Packets
/// before the first RPU stay untouched, as does a framing this cannot rebuild.
struct DoviRpuGapFiller {
    enum Outcome: Equatable {
        /// The packet carries its own RPU, which is now the one carried forward.
        case hasRPU
        /// The packet had none and now carries the previous one.
        case filled
        /// No RPU seen yet, or the packet could not be rebuilt; left as it was.
        case untouched
    }

    private static let nalTypeRPU: UInt8 = 62

    let framing: VideoNALFraming
    private var lastRPU: [UInt8]?
    private(set) var filledCount = 0

    init(framing: VideoNALFraming) {
        self.framing = framing
    }

    /// Clears the carried RPU. A seek or restart reads from an IRAP onward, where nothing older applies.
    mutating func reset() {
        lastRPU = nil
    }

    mutating func process(_ packet: UnsafeMutablePointer<AVPacket>) -> Outcome {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return .untouched }
        let size = Int(packet.pointee.size)

        var found: [UInt8]?
        A53SEIParser.forEachNAL(UnsafePointer(data), size, framing) { nal, len in
            guard len >= 2, (nal[0] >> 1) & 0x3F == Self.nalTypeRPU else { return }
            found = Array(UnsafeBufferPointer(start: nal, count: len))
        }
        if let found {
            lastRPU = found
            return .hasRPU
        }
        guard let rpu = lastRPU, let prefix = Self.prefix(for: rpu.count, framing: framing) else {
            return .untouched
        }

        let extra = prefix.count + rpu.count
        guard av_grow_packet(packet, Int32(extra)) == 0, let grown = packet.pointee.data else {
            return .untouched
        }
        let tail = grown + size
        prefix.withUnsafeBufferPointer { tail.update(from: $0.baseAddress!, count: prefix.count) }
        rpu.withUnsafeBufferPointer { (tail + prefix.count).update(from: $0.baseAddress!, count: rpu.count) }
        filledCount += 1
        return .filled
    }

    /// The start code or length field in front of an appended NAL. Only the framings the RPU rewrite
    /// also writes: a 1/2/3-byte length field would cap or misstate the NAL.
    private static func prefix(for length: Int, framing: VideoNALFraming) -> [UInt8]? {
        switch framing {
        case .annexB:
            return [0, 0, 0, 1]
        case .lengthPrefixed(let lenSize):
            guard lenSize == 4, length <= Int(UInt32.max) else { return nil }
            let n = UInt32(length)
            return [UInt8(n >> 24), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
        }
    }
}
