// A remux that lost the RPU on 11 of every 24 frames played as one picture per second on the native
// route: Apple's Dolby Vision decoder drops a frame without an RPU and everything referencing it.
import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

@Suite("Dolby Vision frames without an RPU get the previous one")
struct DoviRpuGapFillerTests {

    // NAL headers: type 1 (TRAIL_R) and type 62 (UNSPEC62, the RPU), layer 0, tid 1.
    private let slice: [UInt8] = [0x02, 0x01, 0xAA, 0xBB, 0xCC]
    private let rpuA: [UInt8] = [0x7C, 0x01, 0x19, 0x08, 0x09, 0x11]
    private let rpuB: [UInt8] = [0x7C, 0x01, 0x19, 0x08, 0x0A, 0x22, 0x33]

    private func annexB(_ nals: [[UInt8]]) -> [UInt8] {
        nals.flatMap { [0, 0, 0, 1] + $0 }
    }

    private func lengthPrefixed(_ nals: [[UInt8]], size: Int = 4) -> [UInt8] {
        nals.flatMap { nal -> [UInt8] in
            let n = nal.count
            return (0..<size).reversed().map { UInt8((n >> (8 * $0)) & 0xFF) } + nal
        }
    }

    private func withPacket<T>(_ bytes: [UInt8], _ body: (UnsafeMutablePointer<AVPacket>) -> T) -> T? {
        var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        defer { av_packet_free(&packet) }
        guard let pkt = packet, av_new_packet(pkt, Int32(bytes.count)) == 0 else { return nil }
        bytes.withUnsafeBytes { _ = memcpy(pkt.pointee.data, $0.baseAddress, bytes.count) }
        return body(pkt)
    }

    private func bytes(of packet: UnsafeMutablePointer<AVPacket>) -> [UInt8] {
        Array(UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size)))
    }

    private func run(_ filler: inout DoviRpuGapFiller, _ input: [UInt8], keyframe: Bool = false) -> (DoviRpuGapFiller.Outcome, [UInt8])? {
        withPacket(input) { pkt in (filler.process(pkt, isKeyframe: keyframe), bytes(of: pkt)) }
    }

    @Test("Annex B: a gap after an RPU gets that RPU appended behind a start code", .timeLimit(.minutes(3)))
    func annexBGapIsFilled() throws {
        var filler = DoviRpuGapFiller(framing: .annexB)
        let first = try #require(run(&filler, annexB([slice, rpuA])))
        #expect(first.0 == .hasRPU)
        #expect(first.1 == annexB([slice, rpuA]))

        let gap = try #require(run(&filler, annexB([slice])))
        #expect(gap.0 == .filled)
        #expect(gap.1 == annexB([slice, rpuA]))
        #expect(filler.filledCount == 1)
    }

    @Test("4-byte length prefixes: the appended RPU walks as its own NAL", .timeLimit(.minutes(3)))
    func lengthPrefixedGapIsFilled() throws {
        var filler = DoviRpuGapFiller(framing: .lengthPrefixed(size: 4))
        _ = try #require(run(&filler, lengthPrefixed([slice, rpuA])))
        let gap = try #require(run(&filler, lengthPrefixed([slice])))
        #expect(gap.0 == .filled)
        #expect(gap.1 == lengthPrefixed([slice, rpuA]))
    }

    @Test("The newest RPU is the one carried", .timeLimit(.minutes(3)))
    func newestRPUWins() throws {
        var filler = DoviRpuGapFiller(framing: .annexB)
        _ = try #require(run(&filler, annexB([slice, rpuA])))
        _ = try #require(run(&filler, annexB([slice, rpuB])))
        let gap = try #require(run(&filler, annexB([slice])))
        #expect(gap.1 == annexB([slice, rpuB]))
    }

    @Test("Nothing is invented before the first RPU or after a reset", .timeLimit(.minutes(3)))
    func noRPUYetLeavesThePacket() throws {
        var filler = DoviRpuGapFiller(framing: .annexB)
        let cold = try #require(run(&filler, annexB([slice])))
        #expect(cold.0 == .untouched)
        #expect(cold.1 == annexB([slice]))

        _ = try #require(run(&filler, annexB([slice, rpuA])))
        filler.reset()
        let afterReset = try #require(run(&filler, annexB([slice])))
        #expect(afterReset.0 == .untouched)
        #expect(afterReset.1 == annexB([slice]))
        #expect(filler.filledCount == 0)
    }

    @Test("A keyframe without an RPU ends the carry, and the next RPU starts it again", .timeLimit(.minutes(3)))
    func keyframeWithoutRPUEndsTheCarry() throws {
        var filler = DoviRpuGapFiller(framing: .annexB)
        _ = try #require(run(&filler, annexB([slice, rpuA]), keyframe: true))
        let splice = try #require(run(&filler, annexB([slice]), keyframe: true))
        #expect(splice.0 == .untouched)
        #expect(splice.1 == annexB([slice]))
        let afterSplice = try #require(run(&filler, annexB([slice])))
        #expect(afterSplice.0 == .untouched)

        _ = try #require(run(&filler, annexB([slice, rpuB]), keyframe: true))
        let gap = try #require(run(&filler, annexB([slice])))
        #expect(gap.1 == annexB([slice, rpuB]))
    }

    @Test("A 2-byte length field is left alone rather than rebuilt", .timeLimit(.minutes(3)))
    func shortLengthFieldIsUntouched() throws {
        var filler = DoviRpuGapFiller(framing: .lengthPrefixed(size: 2))
        _ = try #require(run(&filler, lengthPrefixed([slice, rpuA], size: 2)))
        let gap = try #require(run(&filler, lengthPrefixed([slice], size: 2)))
        #expect(gap.0 == .untouched)
        #expect(gap.1 == lengthPrefixed([slice], size: 2))
    }

    @Test("Filling a packet that shares its buffer leaves the other reference as it was", .timeLimit(.minutes(3)))
    func sharedBufferIsNotWrittenThrough() throws {
        var filler = DoviRpuGapFiller(framing: .annexB)
        _ = try #require(run(&filler, annexB([slice, rpuA])))

        let gapBytes = annexB([slice])
        var source: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        var shared: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        defer { av_packet_free(&source); av_packet_free(&shared) }
        let src = try #require(source)
        let ref = try #require(shared)
        #expect(av_new_packet(src, Int32(gapBytes.count)) == 0)
        gapBytes.withUnsafeBytes { _ = memcpy(src.pointee.data, $0.baseAddress, gapBytes.count) }
        #expect(av_packet_ref(ref, src) == 0)

        #expect(filler.process(ref, isKeyframe: false) == .filled)
        #expect(bytes(of: ref) == annexB([slice, rpuA]))
        #expect(bytes(of: src) == gapBytes)
    }
}
