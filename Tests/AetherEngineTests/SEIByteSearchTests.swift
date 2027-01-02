@testable import AetherEngine
import AetherLibavcodec
import Testing

@Suite("SEI byte search", .timeLimit(.minutes(3)))
struct SEIByteSearchTests {
    private static let needles: [[UInt8]] = [[0xB5, 0x00, 0x3C, 0x00, 0x01, 0x04], [0x47, 0x41, 0x39, 0x34]]

    private static func packet(_ units: [(type: UInt8, body: [UInt8])], isHEVC: Bool, width: Int) -> [UInt8] {
        units.flatMap { type, body in
            let unit = (isHEVC ? [type << 1, 1] : [type]) + body
            return (0..<width).reversed().map { UInt8(truncatingIfNeeded: unit.count >> ($0 * 8)) } + unit
        }
    }

    @Test("Bytes are found in any SEI unit, and not in a slice",
          arguments: [(true, UInt8(39), UInt8(19)), (true, 40, 1), (false, 6, 5)], [1, 2, 4])
    func findsInSEIOnly(_ kinds: (isHEVC: Bool, sei: UInt8, slice: UInt8), width: Int) {
        let plain = [UInt8](repeating: 0x42, count: 90)
        for needle in Self.needles {
            func finds(_ units: [(type: UInt8, body: [UInt8])]) -> Bool {
                let bytes = Self.packet(units, isHEVC: kinds.isHEVC, width: width)
                return SEIByteSearch.finds(needle, in: bytes, size: bytes.count, isHEVC: kinds.isHEVC,
                                           framing: .lengthPrefixed(size: width))
            }
            for place in 0...20 {
                let body = [UInt8](repeating: 0x42, count: place) + needle
                #expect(finds([(kinds.sei, body), (kinds.slice, plain)]))
                #expect(finds([(kinds.slice, plain), (kinds.sei, body)]))
                #expect(!finds([(kinds.sei, plain), (kinds.slice, body)]))
            }
        }
    }

    @Test("Annex B gives no lengths and is searched whole")
    func annexBIsSearchedWhole() {
        let bytes: [UInt8] = [0, 0, 0, 1, 39 << 1, 1] + Self.needles[0]
        #expect(HDR10PlusMetadataScan.mayContainT35Header(
            bytes, size: bytes.count, codecID: AV_CODEC_ID_HEVC, framing: .annexB))
        #expect(!HDR10PlusMetadataScan.mayContainT35Header(
            bytes, size: bytes.count - 1, codecID: AV_CODEC_ID_HEVC, framing: .annexB))
    }

    @Test("A malformed length ends the search without reading past the packet")
    func malformedLengths() {
        let packets: [[UInt8]] = [[], [0], [0, 0, 0, 0], [0, 0, 0, 0, 78, 1],
                                  [0xFF, 0xFF, 0xFF, 0xFF, 78, 1] + Self.needles[0], [0, 0, 0, 9, 78, 1]]
        for bytes in packets {
            #expect(!SEIByteSearch.finds(Self.needles[0], in: bytes, size: bytes.count, isHEVC: true,
                                         framing: .lengthPrefixed(size: 4)))
        }
    }
}
