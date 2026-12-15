import AetherLibavcodec
import Foundation
import Testing
@testable import AetherEngine

@Suite("RealMedia RV40 presentation timing")
struct RealVideoTimingTests {
    // A single RealMedia track with six synthetic slice headers, no picture payload.
    // The reference at 160 ms arrives before three B pictures. Their container
    // stamps are 161, 162 and 163 ms, their slice times 40, 80 and 120 ms.
    private func fixture() -> Data {
        func u32(_ n: UInt32) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }
        func chunk(_ id: String, _ body: Data) -> Data {
            Data(id.utf8) + u32(UInt32(body.count + 10)) + Data([0, 0]) + body
        }
        let header = chunk(".RMF", u32(0) + u32(3))
        var codec = u32(34) + Data("VIDORV40".utf8) + Data([1, 64, 0, 240, 0, 12])
        codec += u32(0) + u32(25 << 16) + u32(0) + u32(0x40000000)
        var track = Data([0, 0])
        for value: UInt32 in [100000, 100000, 1200, 1200, 0, 0, 240] { track += u32(value) }
        let mime = Data("video/x-pn-realvideo".utf8)
        track += Data([0, UInt8(mime.count)]) + mime + u32(UInt32(codec.count)) + codec
        let frames: [(UInt32, UInt32, UInt32)] = [
            (0, 0, 0), (160, 2, 160), (161, 3, 40), (162, 3, 80), (163, 3, 120), (200, 2, 200)
        ]
        var packets = u32(UInt32(frames.count)) + u32(0)
        for (i, frame) in frames.enumerated() {
            let (time, kind, display) = frame
            packets += Data([0, 0, 0, 18, 0, 0]) + u32(time)
            packets += Data([0, i == 0 ? 2 : 0, 64, UInt8(i)]) + u32(kind << 29 | display << 6)
        }
        return header + chunk("MDPR", track) + chunk("DATA", packets)
    }

    @Test("Peek and read preserve decode order and place B pictures before their reference")
    func demuxedPresentationTimes() throws {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: fixture()), formatHint: "rm")
        var peek: [Int64] = []
        try demuxer.peekPackets(maxPackets: 4) { peek.append($0.pointee.pts); return false }
        var times: [Int64] = []
        while let packet = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&owned) }
            times.append(packet.pointee.pts)
        }
        #expect(peek == [0, 160, 40, 80])
        #expect(times == [0, 160, 40, 80, 120, 200])
    }

    private func packet(_ kind: UInt8, _ clock: Int, slices: Int = 1) -> [UInt8] {
        var bytes = [UInt8(slices - 1)] + Array(repeating: UInt8(0), count: 8 * slices)
        bytes += [kind << 5, UInt8(clock >> 10), UInt8(truncatingIfNeeded: clock >> 2),
                  UInt8((clock & 3) << 6)]
        return bytes
    }

    @Test("Slice timestamps wrap at 8192 ms and need no fixed frame rate")
    func wrapAndOffset() {
        var timing = RealVideoTiming()
        func read(_ time: Int64, _ bytes: [UInt8]) -> Int64 {
            bytes.withUnsafeBytes { timing.presentationTime(time, packet: $0) }
        }
        #expect(read(9000, packet(1, 8100)) == 9000)
        #expect(read(9120, packet(2, 28)) == 9120)
        #expect(read(9121, packet(3, 8141, slices: 5)) == 9041)
        #expect(read(9122, packet(3, 8183)) == 9083)
        #expect(read(9084, packet(3, 8183)) == 9084)
        #expect(read(9123, packet(3, 28)) == 9123)
        #expect(read(9124, packet(3, 8000)) == 9124)
    }

    @Test("Invalid and untimed input clears the reference")
    func invalidSamples() {
        var timing = RealVideoTiming()
        func read(_ time: Int64, _ bytes: [UInt8]) -> Int64 {
            bytes.withUnsafeBytes { timing.presentationTime(time, packet: $0) }
        }
        for broken in [[], [255, 0], Array(packet(2, 160).dropLast()), packet(4, 160)] {
            #expect(read(160, packet(2, 160)) == 160)
            #expect(read(161, broken) == 161)
            #expect(read(162, packet(3, 40)) == 162)
        }
        #expect(read(160, packet(2, 160)) == 160)
        #expect(read(.min, packet(3, 40)) == Int64.min)
        #expect(read(161, packet(3, 40)) == 161)
        #expect(read(0, packet(0, 0)) == 0)
        #expect(read(1, packet(3, 8191)) == 1)
    }
}
