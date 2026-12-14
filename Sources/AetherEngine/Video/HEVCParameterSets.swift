import Foundation

/// AE#1269: the in-band VPS, SPS and PPS of an Annex-B HEVC access unit, and the picture size its SPS
/// declares. A live MPEG-TS source can switch from H.264 to HEVC on the same PID, and the versioned init
/// that follows needs a `hvcC` and the dimensions, which only the bitstream carries at that point (the
/// demuxer's codecpar for a stream that changed codec mid-session reads 0x0).
enum HEVCParameterSets {
    struct Config: Equatable {
        let width: Int
        let height: Int
        /// VPS, SPS and PPS as Annex-B with 4-byte start codes, the form movenc turns into `hvcC`.
        let annexBExtradata: [UInt8]
    }

    /// The access unit's parameter sets and picture size, or nil unless it holds a VPS, an SPS that
    /// parses, a PPS, and an IRAP slice, so a decoder can start on it. Only base-layer NALs count.
    static func randomAccessConfig(fromAnnexB data: UnsafeBufferPointer<UInt8>) -> Config? {
        var vps: [UInt8]?
        var sps: [UInt8]?
        var pps: [UInt8]?
        var irap = false
        for range in nalRanges(data) where range.count >= 2 {
            let b0 = data[range.lowerBound], b1 = data[range.lowerBound + 1]
            // forbidden_zero_bit clear, nuh_layer_id 0, nuh_temporal_id_plus1 non-zero.
            guard b0 & 0x81 == 0, b1 & 0xF8 == 0, b1 & 0x07 != 0 else { continue }
            switch (b0 >> 1) & 0x3F {
            case 32: if vps == nil { vps = Array(data[range]) }
            case 33: if sps == nil { sps = Array(data[range]) }
            case 34: if pps == nil { pps = Array(data[range]) }
            case 16...21: irap = true
            default: break
            }
        }
        guard irap, let vps, let sps, let pps, let size = dimensions(fromSPS: sps) else { return nil }
        let startCode: [UInt8] = [0, 0, 0, 1]
        return Config(width: size.width, height: size.height,
                      annexBExtradata: startCode + vps + startCode + sps + startCode + pps)
    }

    /// The displayed picture size of an SPS NAL (header first, emulation prevention in place): the coded
    /// size minus the conformance window.
    static func dimensions(fromSPS nal: [UInt8]) -> (width: Int, height: Int)? {
        guard nal.count > 4, (nal[0] >> 1) & 0x3F == 33 else { return nil }
        let rbsp = A53SEIParser.unescapeRBSP(Array(nal[2...]))
        var reader = H264SPS.BitReader(rbsp)
        guard reader.skip(4), let maxSubLayersMinus1 = reader.u(3), reader.skip(1) else { return nil }
        // general profile_tier_level: 88 bits of profile, 8 of level.
        guard reader.skip(96) else { return nil }
        if maxSubLayersMinus1 > 0 {
            var profilePresent: [Bool] = []
            var levelPresent: [Bool] = []
            for _ in 0..<maxSubLayersMinus1 {
                guard let profile = reader.u(1), let level = reader.u(1) else { return nil }
                profilePresent.append(profile == 1)
                levelPresent.append(level == 1)
            }
            guard reader.skip(2 * (8 - maxSubLayersMinus1)) else { return nil }
            for index in 0..<maxSubLayersMinus1 {
                if profilePresent[index], !reader.skip(88) { return nil }
                if levelPresent[index], !reader.skip(8) { return nil }
            }
        }
        guard reader.ue() != nil, let chromaFormat = reader.ue(), chromaFormat <= 3 else { return nil }
        var separateColourPlanes = false
        if chromaFormat == 3 {
            guard let flag = reader.u(1) else { return nil }
            separateColourPlanes = flag == 1
        }
        guard let codedWidth = reader.ue(), let codedHeight = reader.ue(),
              codedWidth > 0, codedHeight > 0, let windowFlag = reader.u(1) else { return nil }
        var width = codedWidth, height = codedHeight
        if windowFlag == 1 {
            guard let left = reader.ue(), let right = reader.ue(),
                  let top = reader.ue(), let bottom = reader.ue() else { return nil }
            // H.265 Table 6-1: the window counts chroma samples.
            let format = separateColourPlanes ? 0 : chromaFormat
            let subWidth = format == 1 || format == 2 ? 2 : 1
            let subHeight = format == 1 ? 2 : 1
            width -= subWidth * (left + right)
            height -= subHeight * (top + bottom)
        }
        guard width > 0, height > 0 else { return nil }
        return (width, height)
    }

    private static func nalRanges(_ data: UnsafeBufferPointer<UInt8>) -> [Range<Int>] {
        AnnexB.nalRanges(UnsafeRawBufferPointer(data))
    }
}
