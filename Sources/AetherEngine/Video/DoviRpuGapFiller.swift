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
/// before the first RPU stay untouched, as does a framing this cannot rebuild. A keyframe without an RPU
/// ends the carry: from there on the stream is not Dolby Vision (a spliced HDR10 or SDR part), and a
/// stale RPU would reshape it.
struct DoviRpuGapFiller {
    enum Outcome: Equatable {
        /// The packet carries its own RPU, which is now the one carried forward.
        case hasRPU
        /// The packet had none and now carries the previous one.
        case filled
        /// No RPU to carry (none seen yet, or a keyframe without one ended the carry), or the packet could
        /// not be rebuilt; left as it was.
        case untouched
    }

    private static let nalTypeRPU: UInt8 = 62

    let framing: VideoNALFraming
    /// The last RPU NAL behind its start code or length field, ready to append. Kept in one buffer that is
    /// overwritten in place, since nearly every frame of a healthy stream carries an RPU.
    private var carried: [UInt8] = []
    private var carrying = false
    /// Frames filled over this filler's life, for the producer's end-of-pump line.
    private(set) var filledCount = 0

    init(framing: VideoNALFraming) {
        self.framing = framing
    }

    /// Clears the carried RPU. A seek or restart reads from an IRAP onward, where nothing older applies.
    mutating func reset() {
        carrying = false
    }

    mutating func process(_ packet: UnsafeMutablePointer<AVPacket>, isKeyframe: Bool) -> Outcome {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return .untouched }

        var found: (UnsafePointer<UInt8>, Int)?
        A53SEIParser.forEachNAL(UnsafePointer(data), Int(packet.pointee.size), framing) { nal, len in
            guard len >= 2, (nal[0] >> 1) & 0x3F == Self.nalTypeRPU else { return }
            found = (nal, len)
        }
        if let (nal, len) = found {
            if let prefix = Self.prefix(for: len, framing: framing) {
                carried.removeAll(keepingCapacity: true)
                carried.append(contentsOf: prefix)
                carried.append(contentsOf: UnsafeBufferPointer(start: nal, count: len))
                carrying = true
            } else {
                carrying = false
            }
            return .hasRPU
        }
        if isKeyframe { carrying = false }
        guard carrying, BluRayDolbyVisionLayers.append(carried, to: packet) else { return .untouched }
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
