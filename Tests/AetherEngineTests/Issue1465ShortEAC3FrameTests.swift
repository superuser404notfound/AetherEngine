import Foundation
import Testing
@testable import AetherEngine

/// AE#1465: E-AC-3 with fewer than six blocks per syncframe fails on the native path with `-11855`.
@Suite("AE#1465: E-AC-3 with short syncframes", .timeLimit(.minutes(3)))
struct Issue1465ShortEAC3FrameTests {

    /// Heads of real frames from FFmpeg's encoder: 5.1 at 1,344 kbps, and mono at 192 kbps.
    private static let threeBlocks: [UInt8] = [0x0B, 0x77, 0x05, 0x3F, 0x2F, 0x87]
    private static let sixBlocks: [UInt8] = [0x0B, 0x77, 0x01, 0x7F, 0x32, 0x87]

    @Test("the block count comes off the syncframe header")
    func readsTheBlockCount() {
        #expect(EAC3ShortFrames.blocksPerFrame(Self.threeBlocks) == 3)
        #expect(EAC3ShortFrames.blocksPerFrame(Self.sixBlocks) == 6)
        #expect(EAC3ShortFrames.blocksPerFrame([0x0B, 0x77, 0x05, 0x3F, 0x0F, 0x87]) == 1)
        #expect(EAC3ShortFrames.blocksPerFrame([0x0B, 0x77, 0x05, 0x3F, 0x1F, 0x87]) == 2)
    }

    @Test("a halved sample rate has six blocks, its next two bits are the rate")
    func halvedSampleRate() {
        #expect(EAC3ShortFrames.blocksPerFrame([0x0B, 0x77, 0x05, 0x3F, 0xCF, 0x87]) == 6)
    }

    @Test("DD+ from a Blu-ray starts with its AC-3 core, which has six blocks")
    func ac3CoreFirst() {
        // bsid 6, and bits that would read as one block in an E-AC-3 header.
        #expect(EAC3ShortFrames.blocksPerFrame([0x0B, 0x77, 0x05, 0x3F, 0x0F, 0x30]) == 6)
    }

    @Test("anything that is no syncframe gives no answer, so the track stays a stream copy", arguments: [
        [], [0x0B, 0x77, 0x05, 0x3F, 0x2F],
        [0x77, 0x0B, 0x05, 0x3F, 0x2F, 0x87],
        [0x0B, 0x77, 0x05, 0x3F, 0x2F, 0x88],  // bsid 17 does not exist
    ] as [[UInt8]])
    func notASyncframe(bytes: [UInt8]) {
        #expect(EAC3ShortFrames.blocksPerFrame(bytes) == nil)
    }

    @Test("the first syncframe is read without taking it from the producer", arguments: [3, 6])
    func peekLeavesThePackets(blocks: Int) throws {
        let head = blocks == 3 ? Self.threeBlocks : Self.sixBlocks
        let size = ((Int(head[2] & 7) << 8 | Int(head[3])) + 1) * 2
        let frame = Data(head) + Data(count: size - head.count)
        var file = Data()
        for _ in 0..<40 { file.append(frame) }
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: file), formatHint: "eac3")

        #expect(EAC3ShortFrames.firstFrameBlocks(demuxer: demuxer, streamIndex: 0) == blocks)
        #expect(EAC3ShortFrames.firstFrameBlocks(demuxer: demuxer, streamIndex: 7) == nil, "no such stream")
        var packet = try demuxer.readPacket()
        #expect(packet?.pointee.pos == 0, "the first packet is still there")
        trackedPacketFree(&packet)
    }

    private static let clip = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/eac3-short-frames.mkv")

    @Test("a native session bridges the track instead of copying it",
          .enabled(if: FileManager.default.fileExists(atPath: clip.path),
                   "run Scripts/fetch-fixtures.sh to generate the clip"))
    func sessionBridges() throws {
        let session = HLSVideoEngine(url: Self.clip, dvModeAvailable: false)
        defer { session.stop() }
        _ = try session.start()
        #expect(session.audioDelivery == .bridged)
    }
}
