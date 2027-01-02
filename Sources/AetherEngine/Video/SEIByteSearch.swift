import AetherLibavcodec
import Darwin

/// Whether the SEI NAL units of an H.264 / HEVC packet hold some bytes. With length-prefixed framing (MP4, Matroska)
/// every unit says how long it is, so the slices, nearly all of the packet, are stepped over instead of read through.
/// Annex B gives no lengths and is searched whole. Only for bytes that no emulation-prevention byte can split.
enum SEIByteSearch {
    static func finds(_ needle: [UInt8], in data: UnsafePointer<UInt8>, size: Int, isHEVC: Bool, framing: VideoNALFraming) -> Bool {
        guard case .lengthPrefixed(let width) = framing, (1...4).contains(width) else { return holds(needle, data, size) }
        var offset = 0
        while size - offset > width {
            var length = 0
            for index in offset..<(offset + width) { length = length << 8 | Int(data[index]) }
            offset += width
            guard length > 0, length <= size - offset else { return false }
            let type = isHEVC ? (data[offset] >> 1) & 0x3F : data[offset] & 0x1F
            if isHEVC ? type == 39 || type == 40 : type == 6, holds(needle, data + offset, length) { return true }
            offset += length
        }
        return false
    }

    private static func holds(_ needle: [UInt8], _ data: UnsafePointer<UInt8>, _ size: Int) -> Bool {
        size >= needle.count && memmem(data, size, needle, needle.count) != nil
    }
}
