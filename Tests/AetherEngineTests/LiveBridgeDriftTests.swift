import Foundation
import Testing
@testable import AetherEngine

@Suite("Bridged sound of a live source stays with the picture", .timeLimit(.minutes(3)))
struct LiveBridgeDriftTests {
    /// The long-GOP fixture with another byte in its access unit delimiters, or the source would seem to repeat itself.
    /// Its sound ends about a second before its picture, so there is a gap for the bridge to jump over.
    private func program(_ mark: UInt8) throws -> [UInt8] {
        var bytes = [UInt8](try LongGOPTransportStreamFixture.data())
        for k in 0..<(bytes.count - 5) where bytes[k] == 0 && bytes[k + 4] == 9 && bytes[k + 3] == 1 && bytes[k + 1] == 0 && bytes[k + 2] == 0 {
            bytes[k + 5] = mark
        }
        var out: [UInt8] = [], soundEnded = false
        for at in stride(from: 0, to: bytes.count - 187, by: 188) {
            let isSound = Int(bytes[at + 1] & 0x1F) << 8 | Int(bytes[at + 2]) == 257
            if isSound, bytes[at + 1] & 0x40 != 0, at > bytes.count * 31 / 32 { soundEnded = true }
            if !(isSound && soundEnded) { out += bytes[at..<(at + 188)] }
        }
        return out
    }

    @Test("clock restarts in a row do not push the sound back")
    func restarts() async throws {
        let late = try await BridgeClockProbe.drift(over: [0x10, 0x30, 0x50, 0x70].map(program))
        // One AAC frame is 23 ms.
        #expect(late.allSatisfy { abs($0) < 0.012 }, "\(late)")
    }
}
