import Foundation
@testable import AetherEngine

/// Builders for synthetic CEA-708 bytes: commands, service blocks, DTVCC packets and the `cc_data`
/// triplets that carry them. Every caption test in the suite is built from these, never from a
/// recording.
enum CEA708TestBytes {

    // MARK: Commands

    /// DefineWindow for window `id`. `anchorVertical` is a percentage (relative positioning).
    static func defineWindow(_ id: Int, visible: Bool, rows: Int, columns: Int = 32,
                             anchorVertical: Int = 80, anchorPoint: Int = 0) -> [UInt8] {
        [0x98 + UInt8(id),
         (visible ? 0x20 : 0x00) | 0x18 | 0x03,          // visible, row lock, column lock, priority 3
         0x80 | UInt8(anchorVertical),                   // relative positioning
         0x00,                                           // anchor horizontal
         UInt8(anchorPoint) << 4 | UInt8(rows - 1),
         UInt8(columns - 1),
         0x11]                                           // window style 2, pen style 1
    }

    static func setCurrentWindow(_ id: Int) -> [UInt8] { [0x80 + UInt8(id)] }
    static func clearWindows(_ bitmap: UInt8) -> [UInt8] { [0x88, bitmap] }
    static func displayWindows(_ bitmap: UInt8) -> [UInt8] { [0x89, bitmap] }
    static func hideWindows(_ bitmap: UInt8) -> [UInt8] { [0x8A, bitmap] }
    static func toggleWindows(_ bitmap: UInt8) -> [UInt8] { [0x8B, bitmap] }
    static func deleteWindows(_ bitmap: UInt8) -> [UInt8] { [0x8C, bitmap] }
    static func setPenLocation(row: Int, column: Int) -> [UInt8] { [0x92, UInt8(row), UInt8(column)] }
    static let carriageReturn: [UInt8] = [0x0D]
    static let endOfText: [UInt8] = [0x03]
    static let reset: [UInt8] = [0x8F]
    /// SetPenAttributes, SetPenColor and SetWindowAttributes with arbitrary parameters: parsed and skipped.
    static let styling: [UInt8] = [0x90, 0x05, 0x00, 0x91, 0x2A, 0x00, 0x00, 0x97, 0x00, 0x00, 0x30, 0x00]

    /// ASCII text as G0 codes.
    static func text(_ s: String) -> [UInt8] { Array(s.utf8) }

    /// One 16-bit character (P16).
    static func wide(_ code: UInt16) -> [UInt8] { [0x18, UInt8(code >> 8), UInt8(code & 0xFF)] }

    // MARK: Framing

    /// One service block: the header (with the extended form above service 6) and its bytes.
    static func serviceBlock(_ service: Int, _ bytes: [UInt8]) -> [UInt8] {
        precondition(bytes.count <= 31)
        if service < 7 { return [UInt8(service) << 5 | UInt8(bytes.count)] + bytes }
        return [0xE0 | UInt8(bytes.count), UInt8(service)] + bytes
    }

    /// Service blocks for `bytes`, split so no block passes the 31-byte limit.
    static func serviceBlocks(_ service: Int, _ bytes: [UInt8], blockSize: Int = 31) -> [UInt8] {
        stride(from: 0, to: bytes.count, by: blockSize).flatMap {
            serviceBlock(service, Array(bytes[$0..<min($0 + blockSize, bytes.count)]))
        }
    }

    /// A DTVCC packet around `data` (service blocks): the header byte, then the data, padded with a
    /// null service block header to the odd length a size code can express.
    static func packet(sequence: Int, _ data: [UInt8]) -> [UInt8] {
        var body = data
        if body.count % 2 == 0 { body.append(0x00) }
        precondition(body.count <= 127)
        let sizeCode = body.count == 127 ? 0 : (body.count + 1) / 2
        return [UInt8(sequence & 0x03) << 6 | UInt8(sizeCode)] + body
    }

    /// The `cc_data` triplets of one packet: a start triplet (type 3), then data triplets (type 2).
    static func triplets(forPacket bytes: [UInt8]) -> [CCDataParser.CCTriplet] {
        stride(from: 0, to: bytes.count, by: 2).map {
            CCDataParser.CCTriplet(type: $0 == 0 ? 3 : 2, data0: bytes[$0], data1: bytes[$0 + 1])
        }
    }

    /// Triplets for service bytes, as consecutive packets starting at `sequence`.
    static func triplets(service: Int, sequence: inout Int, _ bytes: [UInt8]) -> [CCDataParser.CCTriplet] {
        var out: [CCDataParser.CCTriplet] = []
        for start in stride(from: 0, to: bytes.count, by: 93) {   // three full blocks per packet
            let chunk = Array(bytes[start..<min(start + 93, bytes.count)])
            out += triplets(forPacket: packet(sequence: sequence, serviceBlocks(service, chunk)))
            sequence += 1
        }
        return out
    }

    // MARK: CEA-608

    /// Odd-parity-encode a 7-bit value, as line 21 carries it.
    static func parity(_ v: UInt8) -> UInt8 {
        (v & 0x7F).nonzeroBitCount % 2 == 0 ? (v | 0x80) : (v & 0x7F)
    }

    /// A complete 608 pop-on caption on CC1 as field-1 triplets: RCL, ENM, PAC row 1, text, EOC.
    static func popOn608(_ text: String) -> [CCDataParser.CCTriplet] {
        var pairs: [(UInt8, UInt8)] = [(0x14, 0x20), (0x14, 0x2E), (0x11, 0x40)]
        let bytes = Array(text.utf8)
        for i in stride(from: 0, to: bytes.count, by: 2) {
            pairs.append((bytes[i], i + 1 < bytes.count ? bytes[i + 1] : 0x00))
        }
        pairs.append((0x14, 0x2F))
        return pairs.map { CCDataParser.CCTriplet(type: 0, data0: parity($0.0), data1: parity($0.1)) }
    }

    /// Erase Displayed Memory on CC1: takes the 608 caption on screen down.
    static let erase608 = [CCDataParser.CCTriplet(type: 0, data0: parity(0x14), data1: parity(0x2C))]

    /// The null pair real encoders send on field 1 in every frame without caption data.
    static let nullPair608 = CCDataParser.CCTriplet(type: 0, data0: 0x80, data1: 0x80)

    // MARK: SEI

    /// An H.264 Annex B access unit: a delimiter NAL, then an SEI NAL whose
    /// `user_data_registered_itu_t_t35` message carries `triplets` as A/53 `cc_data`.
    static func h264AccessUnit(_ triplets: [CCDataParser.CCTriplet]) -> [UInt8] {
        precondition(triplets.count <= 31)
        var payload: [UInt8] = [0xB5, 0x00, 0x31, 0x47, 0x41, 0x39, 0x34, 0x03,
                                0x40 | UInt8(triplets.count), 0xFF]
        for t in triplets { payload += [0xFC | t.type, t.data0, t.data1] }
        payload.append(0xFF)
        var rbsp: [UInt8] = [0x04]                       // payload_type
        var size = payload.count
        while size >= 255 { rbsp.append(0xFF); size -= 255 }
        rbsp.append(UInt8(size))
        rbsp += payload
        rbsp.append(0x80)                                // rbsp_trailing_bits
        var escaped: [UInt8] = []
        var zeros = 0
        for byte in rbsp {                               // emulation prevention
            if zeros >= 2, byte <= 0x03 { escaped.append(0x03); zeros = 0 }
            escaped.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return [0x00, 0x00, 0x00, 0x01, 0x09, 0xF0, 0x00, 0x00, 0x00, 0x01, 0x06] + escaped
    }
}
