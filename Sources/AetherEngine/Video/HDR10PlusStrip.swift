import Foundation
import AetherLibavcodec
import AetherLibavutil

/// What playback does with HDR10+ dynamic metadata in the video stream.
public enum HDR10PlusHandling: String, Sendable, Equatable, CaseIterable {
    /// Pass it through untouched. The default.
    case keep
    /// Remove it, so the stream presents (and `videoFormat` reads) as plain HDR10. The native path drops the
    /// ST 2094-40 SEI messages of H.264 and HEVC before muxing, and the software host attaches no HDR10+ to
    /// its frames. Two exceptions. On the native path an AV1 source keeps its HDR10+ OBU metadata and still
    /// reads `.hdr10Plus`. A `nativeRemoteHLS` session plays the origin's segments untouched, so nothing
    /// is stripped there.
    case strip
}

extension HDR10PlusMetadataScan {
    /// Remove HDR10+ from an H.264 / HEVC packet in place: the SEI messages that carry a valid ST 2094-40 payload,
    /// and `AV_PKT_DATA_DYNAMIC_HDR10_PLUS` side data. Other messages in the same SEI unit (mastering display,
    /// content light level, A53 captions) stay; a unit left without messages is dropped. Every other unit stays.
    /// Returns how many bytes the packet shrank by (0 when nothing was removed).
    @discardableResult
    static func stripHDR10Plus(_ packet: UnsafeMutablePointer<AVPacket>, codecID: AVCodecID,
                               framing: VideoNALFraming) -> Int {
        av_packet_side_data_remove(packet.pointee.side_data, &packet.pointee.side_data_elems, AV_PKT_DATA_DYNAMIC_HDR10_PLUS)
        guard codecID == AV_CODEC_ID_HEVC || codecID == AV_CODEC_ID_H264,
              let data = packet.pointee.data, packet.pointee.size > 0,
              mayContainT35Header(data, size: Int(packet.pointee.size), codecID: codecID, framing: framing) else { return 0 }
        let size = Int(packet.pointee.size)
        let bytes = UnsafeBufferPointer(start: data, count: size)
        var out: [UInt8] = []
        out.reserveCapacity(size)
        var covered: Int?
        var changed = false, contiguous = true
        VideoNALUnits.forEach(bytes, framing: framing) { unit, payload in
            if covered == nil { out.append(contentsOf: bytes[0..<unit.lowerBound]) }   // any padding before the first unit
            if let covered, unit.lowerBound != covered { contiguous = false; return false }
            covered = unit.upperBound
            let nal = UnsafeBufferPointer(rebasing: bytes[payload])
            switch withoutHDR10Plus(nal, codecID: codecID) {
            case .unchanged:
                out.append(contentsOf: bytes[unit])
            case .drop:
                changed = true
            case .replace(let rewritten):
                changed = true
                if case .lengthPrefixed(let width) = framing {
                    out.append(contentsOf: (0..<width).reversed().map { UInt8(truncatingIfNeeded: rewritten.count >> ($0 * 8)) })
                } else {
                    out.append(contentsOf: bytes[unit.lowerBound..<payload.lowerBound])   // the original start code
                }
                out.append(contentsOf: rewritten)
            }
            return true
        }
        // Only rewrite a packet the walk covered end to end; a malformed one passes unchanged.
        guard changed, contiguous, covered == size, av_packet_make_writable(packet) >= 0 else { return 0 }
        if out.count > size, av_grow_packet(packet, Int32(out.count - size)) < 0 { return 0 }
        guard let target = packet.pointee.data else { return 0 }
        out.withUnsafeBytes { _ = memcpy(target, $0.baseAddress, out.count) }
        if out.count < size { av_shrink_packet(packet, Int32(out.count)) }
        return size - out.count
    }

    enum SEIRewrite: Equatable {
        case unchanged
        case drop
        case replace([UInt8])
    }

    /// One NAL unit (no prefix): an SEI without its ST 2094-40 messages, or `.unchanged` when it has none.
    /// Only the NAL header is read for a unit that is not an SEI.
    static func withoutHDR10Plus(_ nal: UnsafeBufferPointer<UInt8>, codecID: AVCodecID) -> SEIRewrite {
        let hevc = codecID == AV_CODEC_ID_HEVC
        let headerSize = hevc ? 2 : 1
        guard nal.count > headerSize, let base = nal.baseAddress else { return .unchanged }
        let isSEI = hevc ? [39, 40].contains((nal[0] >> 1) & 0x3F) : nal[0] & 0x1F == 6
        guard isSEI, mayContainT35Header(base, size: nal.count) else { return .unchanged }
        var rbsp = unescapeRBSP(nal[headerSize...])
        // A length-prefixed unit can keep trailing_zero_8bits inside its length (Annex B trims them). Read
        // as messages they would come back as empty payloads of type 128 and 0, so they go before the parse.
        while rbsp.last == 0 { rbsp.removeLast() }
        var kept: [UInt8] = []
        var removed = false
        var offset = 0
        func extendedValue() -> Int? {
            var value = 0
            while offset < rbsp.count {
                let byte = rbsp[offset]
                offset += 1
                value += Int(byte)
                if byte != 255 { return value }
            }
            return nil
        }
        while offset < rbsp.count {
            if offset == rbsp.count - 1, rbsp[offset] == 0x80 { break }   // rbsp_trailing_bits
            let start = offset
            guard let type = extendedValue(), let size = extendedValue(), size <= rbsp.count - offset else {
                return .unchanged                                          // malformed: leave the unit alone
            }
            let isHDR10Plus = type == 4 && rbsp.withUnsafeBufferPointer { validT35($0.baseAddress! + offset, size) }
            if isHDR10Plus { removed = true } else { kept.append(contentsOf: rbsp[start..<(offset + size)]) }
            offset += size
        }
        guard removed else { return .unchanged }
        guard !kept.isEmpty else { return .drop }
        return .replace(Array(nal[0..<headerSize]) + escapeRBSP(kept + [0x80]))
    }

    static func unescapeRBSP(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var zeros = 0
        for byte in bytes {
            if zeros >= 2, byte == 3 { zeros = 0; continue }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    static func escapeRBSP(_ rbsp: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(rbsp.count + rbsp.count / 64)
        var zeros = 0
        for byte in rbsp {
            if zeros >= 2, byte <= 3 { out.append(3); zeros = 0 }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }
}
