import AetherLibavcodec
import Foundation

/// E-AC-3 whose syncframes carry fewer than six audio blocks (`numblkscod` below 3).
///
/// AE#1465: an fMP4 `ec-3` sample covers six blocks, so such a track puts two, three or six syncframes into
/// one sample, and over HLS Apple's decoder refuses that with `!dat` (the item fails `-11855`). Splitting the packets
/// first does not help: FFmpeg's `handle_eac3` joins them again until a sample holds six blocks. So the
/// track is decoded by libavcodec. A track without dependent substreams is always
/// built this way above 1,024 kbps at 48 kHz, because a syncframe is at most 4,096 bytes.
enum EAC3ShortFrames {
    static let peekPacketBudget = 512
    /// A live tune must not wait for audio that is declared but not sent yet.
    static let livePeekPacketBudget = 64
    /// Peeked packets stay resident until the producer reads them.
    static let peekByteBudget = 24 << 20

    /// Audio blocks in the syncframe `packet` starts with, or nil when it starts with no syncframe.
    /// DD+ from a Blu-ray starts with its AC-3 core and carries the E-AC-3 substream behind it.
    static func blocksPerFrame<C: Collection>(_ packet: C) -> Int? where C.Element == UInt8 {
        let head = Array(packet.prefix(6))
        guard head.count == 6, head[0] == 0x0B, head[1] == 0x77, head[5] >> 3 <= 16 else { return nil }
        // bsid 0...10 is AC-3, which always has six blocks and other fields here.
        guard head[5] >> 3 > 10 else { return 6 }
        // fscod 3 is a halved sample rate: the next two bits are the rate, and the frame has six blocks.
        guard head[4] >> 6 != 3 else { return 6 }
        return [1, 2, 3, 6][Int(head[4] >> 4 & 3)]
    }

    /// The block count of the stream's first syncframe from where the demuxer stands, without consuming it.
    static func firstFrameBlocks(demuxer: Demuxer, streamIndex: Int32, isLive: Bool = false) -> Int? {
        var blocks: Int?
        var heldBytes = 0
        try? demuxer.peekPackets(maxPackets: isLive ? livePeekPacketBudget : peekPacketBudget) { packet in
            heldBytes += Int(max(packet.pointee.size, 0))
            if heldBytes > peekByteBudget { return true }
            guard packet.pointee.stream_index == streamIndex,
                  let data = packet.pointee.data, packet.pointee.size > 0 else { return false }
            blocks = blocksPerFrame(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))
            return blocks != nil
        }
        return blocks
    }
}
