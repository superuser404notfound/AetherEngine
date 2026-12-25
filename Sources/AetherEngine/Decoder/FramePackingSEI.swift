/// Frame packing arrangement (SEI payload 45). A one-shot hint for a host drawing the two views,
/// not a presentation instruction. Ignore layouts that would need flipping or deinterleaving.
enum FramePackingSEI {
    static let sampleByteLimit = 32 * 1024
    private static let payloadType = 45

    static func layout(in bytes: [UInt8], codec: A53SEIParser.CodecKind,
                       framing: VideoNALFraming) -> VideoStereoLayout? {
        var result: VideoStereoLayout?
        var ambiguous = false
        var sawSlice = false
        bytes.withUnsafeBufferPointer { data in
            guard let base = data.baseAddress else { return }
            // Unlike captions, HEVC frame packing belongs only in a prefix SEI. Inspect the headers
            // here so the shared caption and colour scans still see both prefix and suffix messages.
            A53SEIParser.forEachNAL(base, data.count, framing) { nal, count in
                guard !sawSlice, !ambiguous else { return }
                let headerSize: Int
                switch codec {
                case .h264:
                    sawSlice = (1...5).contains(nal[0] & 0x1f)
                    guard count > 1, nal[0] == 0x06 else { return }
                    headerSize = 1
                case .hevc:
                    sawSlice = ((nal[0] >> 1) & 0x3f) < 32
                    // Prefix (39), base layer, nonzero temporal_id_plus1.
                    guard count > 2, nal[0] == 0x4e, (1...7).contains(nal[1]) else { return }
                    headerSize = 2
                }
                let rbsp = A53SEIParser.unescapeRBSP(nal + headerSize, count - headerSize)
                guard rbsp.last == 0x80 else {
                    ambiguous = true  // missing trailing bits, e.g. a cut-off sample
                    return
                }
                var payloadEnd = 0
                A53SEIParser.forEachSEIPayload(rbsp) { type, offset, size in
                    payloadEnd = offset + size
                    guard type == payloadType else { return false }
                    // A cancellation or conflicting declaration in the same picture is not a hint.
                    // Six bytes at minimum, at most 18 with the longest id and repetition period.
                    guard (6...18).contains(size), payloadEnd < rbsp.count,
                          let layout = layout(payload: Array(rbsp[offset..<(offset + size)]), codec: codec),
                          result == nil || result == layout else {
                        ambiguous = true
                        return true
                    }
                    result = layout
                    return false
                }
                // The walker stops on a short header or payload. Do not keep an earlier positive
                // result when a later message in this NAL could not be read.
                if payloadEnd != rbsp.count - 1 { ambiguous = true }
            }
        }
        return ambiguous ? nil : result
    }

    private static func layout(payload: [UInt8], codec: A53SEIParser.CodecKind) -> VideoStereoLayout? {
        var bits = H264SPS.BitReader(payload)
        guard let id = bits.ue(), id <= Int(Int32.max), bits.flag() == false, // not cancelled
              let kind = bits.u(7), kind == 3 || kind == 4, bits.flag() == false, // no quincunx
              let order = bits.u(6), order == 1 || order == 2,
              bits.u(3) == 0, // no flip or field views
              bits.skip(3 + 16), bits.u(8) == 0 else { return nil } // remaining flags, grid positions, reserved
        switch codec {
        case .h264:
            guard let period = bits.ue(), (1...16384).contains(period), bits.flag() == false else { return nil }
        case .hevc:
            guard bits.flag() == true, bits.flag() == false else { return nil } // persistent, not upsampled
        }
        // An unaligned payload ends with one bit set and zeroes to the byte boundary.
        let padding = payload.count * 8 - bits.position
        guard padding == 0 || (padding < 8 && bits.u(padding) == 1 << (padding - 1)) else { return nil }
        return kind == 3 ? .sideBySide(rightViewFirst: order == 2) : .overUnder(rightViewFirst: order == 2)
    }
}
