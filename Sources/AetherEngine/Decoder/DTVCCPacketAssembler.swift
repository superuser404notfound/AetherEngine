import Foundation

/// Builds CEA-708 DTVCC packets from `cc_data` triplets in presentation order.
///
/// A packet starts with a triplet of cc_type 3 and continues in triplets of cc_type 2. Its first byte
/// holds a 2-bit sequence number and a 6-bit size code. The packet is complete when the bytes the size
/// code announces have arrived: `CCDataParser` drops triplets without the cc_valid bit, so the invalid
/// triplet that can also end a packet never reaches this type. Not thread-safe; the owning
/// `ClosedCaptionTap` calls it under its lock.
struct DTVCCPacketAssembler {

    struct Packet: Equatable {
        /// The packet's bytes after the header byte: a run of service blocks.
        let data: [UInt8]
        /// True when packets were lost before this one: its sequence number does not follow the
        /// previous packet's, or the previous packet never completed. The window state the decoder
        /// holds can then no longer be trusted.
        let afterSequenceBreak: Bool
    }

    /// Largest packet: size code 0 announces 127 bytes after the header byte.
    static let maximumDataSize = 127

    private var data: [UInt8] = []
    private var expected = 0
    private var breakPending = false
    private var lastSequence: UInt8?

    /// Bytes after the header byte that a size code announces.
    static func dataSize(sizeCode: UInt8) -> Int {
        sizeCode == 0 ? maximumDataSize : Int(sizeCode) * 2 - 1
    }

    /// Feed one valid triplet of cc_type 2 or 3. Returns the packet this triplet completes, if any.
    mutating func push(type: UInt8, _ d0: UInt8, _ d1: UInt8) -> Packet? {
        switch type {
        case 3:
            // A start while a packet is still open means its tail was lost. The open packet is dropped
            // rather than decoded short: half a command would move the pen or a window wrongly. Its
            // commands are lost all the same, so the packet that starts here follows a break even
            // when its sequence number follows on.
            let sequence = d0 >> 6
            breakPending = expected > 0 || (lastSequence.map { (($0 + 1) & 0x03) != sequence } ?? false)
            lastSequence = sequence
            expected = Self.dataSize(sizeCode: d0 & 0x3F)
            data.removeAll(keepingCapacity: true)
            data.append(d1)
        case 2:
            guard expected > 0 else { return nil }   // no start seen yet
            data.append(d0)
            data.append(d1)
        default:
            return nil
        }
        guard data.count >= expected else { return nil }
        let packet = Packet(data: Array(data.prefix(expected)), afterSequenceBreak: breakPending)
        expected = 0
        breakPending = false
        data.removeAll(keepingCapacity: true)
        return packet
    }

    /// Drop the open packet and the sequence memory. Called on a seek discontinuity.
    mutating func reset() {
        data.removeAll(keepingCapacity: true)
        expected = 0
        breakPending = false
        lastSequence = nil
    }
}
