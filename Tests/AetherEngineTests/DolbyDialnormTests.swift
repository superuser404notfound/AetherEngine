import Foundation
import Testing
@testable import AetherEngine

/// One 32 kbit/s mono frame per codec from FFmpeg's encoder, coded with `-dialnorm -27` and with -31. The
/// encoder does not read the level for anything else, so the two differ in the level and the checksum only.
private enum Frame {
    static let ac3 = (at27: "C3dFIQBALYQpAOvDhP0qrW5ra37ms+fTnaV+mc0q6ky/ktBxLla7+GyFdsQEdG2WjQCnk7a91yoVdRXNfCBGpQBOQ94Faids694DyyaryQC8jg6pFBkbkbtJcV9oMQBqk16Ll00qqMBsVC7KyQC1m8HT2eVSSJDWI2CmsAAAkUY=",
                      at31: "C3eQXABAL4QpAOvDhP0qrW5ra37ms+fTnaV+mc0q6ky/ktBxLla7+GyFdsQEdG2WjQCnk7a91yoVdRXNfCBGpQBOQ94Faids694DyyaryQC8jg6pFBkbkbtJcV9oMQBqk16Ll00qqMBsVC7KyQC1m8HT2eVSSJDWI2CmsAAAkUY=")
    static let eac3 = (at27: "C3cAPzKGwAAAAggAdeHCfpVWtzW1v3NZ8+nO0r9M5pV1If3aw31iDiI5bkBHRtloxRDt6xKylMRyOBWvhAjUh6zu+6qS3FJKMcjyyaryGHSO4DcVqvFSoaS4r7QYHTm9tI9afqTc2qxULsrIdUkBddQG3rcYY+xGwU1gAAAAjE4=",
                       at31: "C3cAPzKHwAAAAggAdeHCfpVWtzW1v3NZ8+nO0r9M5pV1If3aw31iDiI5bkBHRtloxRDt6xKylMRyOBWvhAjUh6zu+6qS3FJKMcjyyaryGHSO4DcVqvFSoaS4r7QYHTm9tI9afqTc2qxULsrIdUkBddQG3rcYY+xGwU1gAAAACis=")
}

@Suite("Dolby dialogue level goes out as -31", .timeLimit(.minutes(3)))
struct DolbyDialnormTests {

    private func bytes(_ base64: String) throws -> [UInt8] { [UInt8](try #require(Data(base64Encoded: base64))) }

    private func neutralize(_ packet: inout [UInt8]) -> Int? {
        packet.withUnsafeMutableBufferPointer { DolbyDialnorm.neutralize($0) }
    }

    private func remainder(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        bytes.reduce(0) { value, byte in
            (0..<8).reduce(value ^ UInt16(byte) << 8) { crc, _ in crc & 0x8000 != 0 ? crc << 1 ^ 0x8005 : crc << 1 }
        }
    }

    @Test("a frame coded at -27 becomes the frame the encoder writes at -31", arguments: [Frame.ac3, Frame.eac3])
    func matchesEncoder(frame: (at27: String, at31: String)) throws {
        var packet = try bytes(frame.at27)
        #expect(neutralize(&packet) == 27)
        #expect(packet == (try bytes(frame.at31)))
        #expect(neutralize(&packet) == 31)
        #expect(packet == (try bytes(frame.at31)), "nothing left to change")
    }

    @Test("every frame of a packet changes, a dependent substream and a mixed AC-3 core included")
    func wholePacket() throws {
        var dependent = (at27: try bytes(Frame.eac3.at27), at31: try bytes(Frame.eac3.at31))
        // strmtyp 1. The bit sits in front of both checksums, so set it before comparing the change.
        dependent.at27[2] |= 0x40
        dependent.at31[2] |= 0x40
        var packet = try bytes(Frame.ac3.at27) + dependent.at27 + bytes(Frame.eac3.at27)
        #expect(neutralize(&packet) == 27)
        #expect(packet == (try bytes(Frame.ac3.at31)) + dependent.at31 + (try bytes(Frame.eac3.at31)))
    }

    @Test("a damaged frame still fails its check")
    func damageStaysVisible() throws {
        for frame in [Frame.ac3, Frame.eac3] {
            var packet = try bytes(frame.at27)
            packet[60] ^= 0x10
            _ = neutralize(&packet)
            #expect(remainder(packet[2...]) != 0)
        }
    }

    @Test("dual mono has two levels, behind whatever optional fields are there", arguments: [false, true])
    func dualMono(optionalFields: Bool) throws {
        // AC-3: acmod 0, lfe off, level 27, then compr, langcod and audprodinfo, then level 20.
        // E-AC-3: the same with compr alone.
        for enhanced in [false, true] {
            var head = ""
            var levels: [Int] = []
            func add(_ value: Int, _ count: Int) {
                head += String(repeating: "0", count: count - String(value, radix: 2).count) + String(value, radix: 2)
            }
            add(0x0B77, 16)
            if enhanced { add(0, 2); add(0, 3); add(63, 11); add(0, 2); add(3, 2); add(0, 3); add(0, 1); add(16, 5) }
            else { add(0, 16); add(0, 8); add(8, 5); add(0, 3); add(0, 3); add(0, 1) }
            levels.append(head.count)
            add(27, 5)
            for size in enhanced ? [8] : [8, 8, 7] {
                add(optionalFields ? 1 : 0, 1)
                if optionalFields { add(0, size) }
            }
            levels.append(head.count)
            add(20, 5)
            func packed(_ text: String) -> [UInt8] {
                let padded = Array(text + String(repeating: "0", count: 1024 - text.count))
                return stride(from: 0, to: 1024, by: 8).map { UInt8(String(padded[$0..<$0 + 8]), radix: 2)! }
            }
            var packet = packed(head)
            // Not a valid checksum, so the test is that the remainder over what it covers does not move.
            let covered = enhanced ? 2..<128 : 2..<80
            let before = remainder(packet[covered])
            #expect(neutralize(&packet) == 27)
            #expect(remainder(packet[covered]) == before)
            var wanted = Array(head)
            for start in levels { for bit in start..<start + 5 { wanted[bit] = "1" } }
            #expect(Array(packet[4..<16]) == Array(packed(String(wanted))[4..<16]))
        }
    }

    @Test("what is not a whole frame stays as it is")
    func leavesTheRestAlone() throws {
        for untouched in [[], [0x0B, 0x77], [UInt8](repeating: 0, count: 200),
                          Array(try bytes(Frame.ac3.at27).prefix(100)), Array(try bytes(Frame.eac3.at27).prefix(127))] {
            var packet = untouched
            #expect(neutralize(&packet) == nil)
            #expect(packet == untouched)
        }
        // A damaged header can name any size, down to 2 bytes.
        for words in 0..<8 {
            var tiny = try bytes(Frame.eac3.at27)
            tiny[2] = 0
            tiny[3] = UInt8(words)
            let before = tiny
            #expect(neutralize(&tiny) == nil)
            #expect(tiny == before)
        }
        var trailing = try bytes(Frame.eac3.at27) + [1, 2, 3]
        #expect(neutralize(&trailing) == 27)
        #expect(trailing == (try bytes(Frame.eac3.at31)) + [1, 2, 3])
    }

    @Test("files on disk, for a check against another encoder run",
          .enabled(if: ProcessInfo.processInfo.environment["AETHER_DIALNORM_DIR"] != nil))
    func files() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AETHER_DIALNORM_DIR"]!)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("-27.") }
        try #require(!names.isEmpty)
        for name in names {
            var packet = [UInt8](try Data(contentsOf: folder.appendingPathComponent(name)))
            #expect(neutralize(&packet) == 27)
            let wanted = try Data(contentsOf: folder.appendingPathComponent(name.replacingOccurrences(of: "-27.", with: "-31.")))
            #expect(Data(packet) == wanted, "\(name)")
        }
    }
}
