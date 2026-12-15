import AetherLibavcodec
import Foundation
import Testing
@testable import AetherEngine

@Suite("RealMedia RV40 presentation timing")
struct RealMediaBPictureTimingTests {
    // A single RealMedia track with six synthetic slice headers, no picture payload.
    // The reference at 160 ms arrives before three B pictures. Their container
    // stamps are 161, 162 and 163 ms, their slice times 40, 80 and 120 ms.
    // Without the rv34 parser (FFmpegBuild before 4.1.4) they keep 161 to 163 ms.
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

    @Test("Peek and read preserve decode order and place B pictures before their reference",
          .timeLimit(.minutes(3)))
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
}
