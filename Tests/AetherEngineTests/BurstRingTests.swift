import Testing
import Foundation
@testable import AetherEngine

/// AE#1302: the ring behind `RemoteIOBurstOutput`. Two channels of Int16, so one frame is 4 bytes; every
/// frame carries its own index, which makes a skipped, repeated or misplaced frame show up as a number.
@Suite("BurstRing keeps the burst stream contiguous", .timeLimit(.minutes(3)))
struct BurstRingTests {

    private static let idleWord: UInt32 = 0xAAAA_AAAA

    private func makeRing(capacity: Int64 = 1000, tolerance: Int64 = 40) -> BurstRing {
        let idle = [UInt8](repeating: 0xAA, count: 16 * 4)
        return BurstRing(channels: 2, capacityFrames: capacity, idlePattern: idle, toleranceFrames: tolerance)
    }

    /// Frames `start ..< start + count`, each holding its own index.
    private func write(_ ring: inout BurstRing, from start: Int64, count: Int) {
        var words = (0..<count).map { UInt32(truncatingIfNeeded: start + Int64($0)) }
        words.withUnsafeMutableBytes { ring.write(UnsafeRawPointer($0.baseAddress!), at: start, frames: Int64(count)) }
    }

    private func read(_ ring: inout BurstRing, due: Int64, count: Int) -> [UInt32] {
        var out = [UInt32](repeating: 0, count: count)
        out.withUnsafeMutableBytes { ring.read(due: due, frames: count, into: $0.baseAddress!) }
        return out
    }

    private func expected(from start: Int64, count: Int) -> [UInt32] {
        (0..<count).map { UInt32(truncatingIfNeeded: start + Int64($0)) }
    }

    @Test("reads on across cycles while the clock agrees within the tolerance")
    func contiguous() {
        var ring = makeRing()
        write(&ring, from: 100, count: 300)
        #expect(read(&ring, due: 100, count: 50) == expected(from: 100, count: 50))
        // The clock wobbles by up to the tolerance; the stream does not.
        #expect(read(&ring, due: 150 + 30, count: 50) == expected(from: 150, count: 50))
        #expect(read(&ring, due: 200 - 40, count: 50) == expected(from: 200, count: 50))
        #expect(ring.resyncs == 1)
        #expect(ring.framesMissing == 0)
    }

    @Test("a clock jump past the tolerance moves the read to it")
    func jump() {
        var ring = makeRing()
        write(&ring, from: 0, count: 600)
        _ = read(&ring, due: 0, count: 50)
        #expect(read(&ring, due: 400, count: 50) == expected(from: 400, count: 50))
        #expect(ring.resyncs == 2)
    }

    @Test("frames not stored yet play idle and count as missing, then the stored ones follow")
    func beforeData() {
        var ring = makeRing()
        write(&ring, from: 100, count: 100)
        let out = read(&ring, due: 90, count: 20)
        #expect(Array(out.prefix(10)) == [UInt32](repeating: Self.idleWord, count: 10))
        #expect(Array(out.suffix(10)) == expected(from: 100, count: 10))
        #expect(ring.framesMissing == 10)
    }

    @Test("past the newest frame the output idles, and reads on once more arrives")
    func underrun() {
        var ring = makeRing()
        write(&ring, from: 0, count: 50)
        let out = read(&ring, due: 0, count: 60)
        #expect(Array(out.prefix(50)) == expected(from: 0, count: 50))
        #expect(Array(out.suffix(10)) == [UInt32](repeating: Self.idleWord, count: 10))
        write(&ring, from: 50, count: 100)
        #expect(read(&ring, due: 60, count: 20) == expected(from: 60, count: 20))
        #expect(ring.resyncs == 1)
    }

    @Test("a gap between two writes is filled with idle frames")
    func gap() {
        var ring = makeRing()
        write(&ring, from: 0, count: 10)
        write(&ring, from: 20, count: 10)
        let out = read(&ring, due: 0, count: 30)
        #expect(Array(out[0..<10]) == expected(from: 0, count: 10))
        #expect(Array(out[10..<20]) == [UInt32](repeating: Self.idleWord, count: 10))
        #expect(Array(out[20..<30]) == expected(from: 20, count: 10))
        #expect(ring.framesMissing == 0)
    }

    @Test("writes and reads wrap around the end of the storage")
    func wraps() {
        var ring = makeRing(capacity: 100)
        write(&ring, from: 0, count: 90)
        _ = read(&ring, due: 0, count: 80)
        write(&ring, from: 90, count: 60)
        #expect(read(&ring, due: 80, count: 70) == expected(from: 80, count: 70))
    }

    @Test("only the last capacity of frames stays readable")
    func dropsOldest() {
        var ring = makeRing(capacity: 100)
        write(&ring, from: 0, count: 250)
        #expect(ring.validFrom == 150)
        #expect(ring.validTo == 250)
        let out = read(&ring, due: 140, count: 20)
        #expect(Array(out.prefix(10)) == [UInt32](repeating: Self.idleWord, count: 10))
        #expect(Array(out.suffix(10)) == expected(from: 150, count: 10))
    }

    @Test("an overlapping write replaces what it covers")
    func overlap() {
        var ring = makeRing()
        write(&ring, from: 0, count: 100)
        var marked = [UInt32](repeating: 7, count: 20)
        marked.withUnsafeMutableBytes { ring.write(UnsafeRawPointer($0.baseAddress!), at: 40, frames: 20) }
        let out = read(&ring, due: 30, count: 40)
        #expect(Array(out[0..<10]) == expected(from: 30, count: 10))
        #expect(Array(out[10..<30]) == [UInt32](repeating: 7, count: 20))
        #expect(Array(out[30..<40]) == expected(from: 60, count: 10))
        #expect(ring.validTo == 100)
    }

    @Test("a gap longer than the idle pattern starts over instead of filling it")
    func longGapStartsOver() {
        var ring = makeRing()
        write(&ring, from: 0, count: 10)
        write(&ring, from: 200, count: 10)
        #expect(ring.validFrom == 200)
        #expect(read(&ring, due: 200, count: 10) == expected(from: 200, count: 10))
    }

    @Test("a write reaching back past the window lands only inside it, newer frames untouched")
    func straddlingWrite() {
        var ring = makeRing(capacity: 100)
        write(&ring, from: 0, count: 250)
        var marked = [UInt32](repeating: 7, count: 60)
        marked.withUnsafeMutableBytes { ring.write(UnsafeRawPointer($0.baseAddress!), at: 100, frames: 60) }
        let out = read(&ring, due: 150, count: 100)
        #expect(Array(out[0..<10]) == [UInt32](repeating: 7, count: 10))
        #expect(Array(out[10..<100]) == expected(from: 160, count: 90))
    }

    @Test("a forgotten position follows the clock exactly, even inside the tolerance")
    func forgetPosition() {
        var ring = makeRing()
        write(&ring, from: 0, count: 300)
        _ = read(&ring, due: 0, count: 50)
        ring.forgetPosition()
        #expect(read(&ring, due: 70, count: 20) == expected(from: 70, count: 20))
        #expect(ring.resyncs == 2)
    }

    @Test("a clear makes the next read follow the clock again")
    func clear() {
        var ring = makeRing()
        write(&ring, from: 0, count: 100)
        _ = read(&ring, due: 0, count: 50)
        ring.clear()
        write(&ring, from: 500, count: 100)
        #expect(read(&ring, due: 510, count: 20) == expected(from: 510, count: 20))
        #expect(ring.resyncs == 2)
    }

    @Test("idle frames between reads leave the read position where it was")
    func idleKeepsPosition() {
        var ring = makeRing()
        write(&ring, from: 0, count: 200)
        _ = read(&ring, due: 0, count: 50)
        var scratch = [UInt32](repeating: 0, count: 30)
        scratch.withUnsafeMutableBytes { ring.writeIdle(frames: 30, into: $0.baseAddress!) }
        #expect(scratch == [UInt32](repeating: Self.idleWord, count: 30))
        #expect(read(&ring, due: 50, count: 20) == expected(from: 50, count: 20))
        #expect(ring.resyncs == 1)
    }

    @Test("frames before zero land in place, as a renderer axis that starts negative has them")
    func negativeFrames() {
        var ring = makeRing(capacity: 100)
        write(&ring, from: -30, count: 60)
        #expect(read(&ring, due: -30, count: 60) == expected(from: -30, count: 60))
    }

    /// Pa and Pb in the first two channels: an IEC 61937 burst starts on this frame.
    private static let preambleWord: UInt32 = 0x4E1F_F872

    private func writeWithPreamble(_ ring: inout BurstRing, from start: Int64, count: Int, preambleAt: Int64) {
        var words = (0..<count).map { UInt32(truncatingIfNeeded: start + Int64($0)) }
        words[Int(preambleAt - start)] = Self.preambleWord
        words.withUnsafeMutableBytes { ring.write(UnsafeRawPointer($0.baseAddress!), at: start, frames: Int64(count)) }
    }

    @Test("a resync inside a burst plays idle up to the next preamble, on the same timing")
    func resyncAlignsToBurst() {
        var ring = makeRing()
        writeWithPreamble(&ring, from: 100, count: 300, preambleAt: 130)
        let out = read(&ring, due: 100, count: 50)
        #expect(Array(out.prefix(30)) == [UInt32](repeating: Self.idleWord, count: 30))
        #expect(out[30] == Self.preambleWord)
        #expect(Array(out.suffix(19)) == expected(from: 131, count: 19))
        #expect(ring.framesAligned == 30)
        #expect(ring.framesMissing == 0)
        // Reading on is not a resync and skips nothing.
        #expect(read(&ring, due: 150, count: 20) == expected(from: 150, count: 20))
        #expect(ring.framesAligned == 30)
    }

    @Test("a resync with no preamble in reach plays from the frame due")
    func resyncWithoutPreamble() {
        var ring = makeRing()
        write(&ring, from: 0, count: 300)
        #expect(read(&ring, due: 10, count: 20) == expected(from: 10, count: 20))
        #expect(ring.framesAligned == 0)
    }

    @Test("a preamble on the last stored frame is found")
    func preambleOnLastFrame() {
        var ring = makeRing()
        writeWithPreamble(&ring, from: 0, count: 100, preambleAt: 99)
        let out = read(&ring, due: 90, count: 10)
        #expect(Array(out.prefix(9)) == [UInt32](repeating: Self.idleWord, count: 9))
        #expect(out[9] == Self.preambleWord)
    }

    @Test("a seek forgets the alignment, and the next resync looks again")
    func alignmentClearsOnFlush() {
        var ring = makeRing()
        writeWithPreamble(&ring, from: 0, count: 300, preambleAt: 200)
        _ = read(&ring, due: 0, count: 10)
        ring.clear()
        writeWithPreamble(&ring, from: 500, count: 300, preambleAt: 505)
        let out = read(&ring, due: 500, count: 10)
        #expect(Array(out.prefix(5)) == [UInt32](repeating: Self.idleWord, count: 5))
        #expect(out[5] == Self.preambleWord)
        #expect(ring.framesAligned == 10 + 5)
    }
}
