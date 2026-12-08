import Foundation
import AetherLibavcodec
import AetherLibavutil

/// What the native path does with HDR10+ dynamic metadata in the video stream.
public enum HDR10PlusHandling: String, Sendable, Equatable, CaseIterable {
    /// Pass it through to AVPlayer untouched. The default.
    case keep
    /// Remove it before muxing, so the stream presents (and `videoFormat` reads) as plain HDR10.
    case strip
}

extension HDR10PlusMetadataScan {
    /// Remove HDR10+ from an H.264 / HEVC packet in place: every SEI NAL unit that carries a valid
    /// ST 2094-40 payload, and `AV_PKT_DATA_DYNAMIC_HDR10_PLUS` side data. Dolby Vision RPUs, the static
    /// HDR10 SEI and every other unit stay. Returns the number of bitstream bytes removed.
    @discardableResult
    static func stripHDR10Plus(_ packet: UnsafeMutablePointer<AVPacket>, codecID: AVCodecID,
                               framing: VideoNALFraming) -> Int {
        av_packet_side_data_remove(packet.pointee.side_data, &packet.pointee.side_data_elems, AV_PKT_DATA_DYNAMIC_HDR10_PLUS)
        guard codecID == AV_CODEC_ID_HEVC || codecID == AV_CODEC_ID_H264,
              let data = packet.pointee.data, packet.pointee.size > 0,
              mayContainT35Header(data, size: Int(packet.pointee.size)) else { return 0 }
        let size = Int(packet.pointee.size)
        var drop: [Range<Int>] = []
        VideoNALUnits.forEach(UnsafeBufferPointer(start: data, count: size), framing: framing) { unit, payload in
            // Each unit is judged on its own, with the validator the detection uses.
            if unitCarriesHDR10Plus(data + payload.lowerBound, count: payload.count, codecID: codecID) { drop.append(unit) }
            return true
        }
        guard !drop.isEmpty, av_packet_make_writable(packet) >= 0, let out = packet.pointee.data else { return 0 }
        var write = 0, read = 0
        for range in drop {
            let keep = range.lowerBound - read
            if keep > 0, write != read { memmove(out + write, out + read, keep) }
            write += keep
            read = range.upperBound
        }
        let tail = size - read
        if tail > 0, write != read { memmove(out + write, out + read, tail) }
        write += tail
        av_shrink_packet(packet, Int32(write))
        return size - write
    }

    /// Whether one NAL unit (no prefix) is an SEI that carries a valid HDR10+ payload.
    private static func unitCarriesHDR10Plus(_ nal: UnsafePointer<UInt8>, count: Int, codecID: AVCodecID) -> Bool {
        // Give the unit a 4-byte length prefix so the existing validator can read it.
        var framed = [UInt8](repeating: 0, count: count + 4)
        framed[0] = UInt8((count >> 24) & 0xFF); framed[1] = UInt8((count >> 16) & 0xFF)
        framed[2] = UInt8((count >> 8) & 0xFF); framed[3] = UInt8(count & 0xFF)
        for i in 0..<count { framed[i + 4] = nal[i] }
        return framed.withUnsafeBufferPointer {
            bytesCarryHDR10Plus($0.baseAddress, size: $0.count, codecID: codecID, framing: .lengthPrefixed(size: 4))
        }
    }
}
