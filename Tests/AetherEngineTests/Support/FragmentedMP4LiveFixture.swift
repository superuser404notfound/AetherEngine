import Foundation

/// Live fMP4 (CMAF-shaped) HLS material cut from `DASHFixture`, which is already fragmented: an init
/// section (`ftyp` + `moov`) and six 2 s fragments (`moof` + `mdat`) per track. The video is 16x16
/// H.264 at 4 fps with a sync sample every second, 8 samples per fragment; the audio is mono AAC.
///
/// `fragment(_:index:decodeTime:)` re-stamps a fragment's `tfdt` as a 64-bit (version 1) box, so a
/// test can build an endless stream on a continuous or epoch-sized timeline, the way a live packager
/// stamps it, instead of six fragments that all restart at the same times.
enum FragmentedMP4LiveFixture {
    enum Track { case video, audio }

    /// The video track's media timescale (mdhd) and one fragment's duration in it.
    static let videoTimescale: Int64 = 16_384
    static let videoFragmentTicks: Int64 = 2 * videoTimescale
    static let videoSamplesPerFragment = 8

    static func initSection(_ track: Track) -> Data {
        switch track {
        case .video: DASHFixture.video.prefix(856)
        case .audio: DASHFixture.audio1.prefix(845)
        }
    }

    /// The six fragments of a track, each a `moof` with its `mdat`, as the fixture lists them.
    static func fragments(_ track: Track) -> [Data] {
        let file = track == .video ? DASHFixture.video : DASHFixture.audio1
        var result: [Data] = []
        var position = 0
        var pendingMoof: Data?
        while position + 8 <= file.count {
            let size = Int(readUInt32(file, at: position))
            let type = String(decoding: file[file.startIndex + position + 4..<file.startIndex + position + 8], as: UTF8.self)
            let box = file.subdata(in: file.startIndex + position..<file.startIndex + position + size)
            if type == "moof" { pendingMoof = box }
            if type == "mdat", let moof = pendingMoof {
                result.append(moof + box)
                pendingMoof = nil
            }
            position += size
        }
        return result
    }

    /// Fragment `index` (0..<6) of a track, its `tfdt` replaced by a version 1 box carrying `decodeTime`.
    /// The `moof`, `traf` sizes and the `trun` data offset (relative to the `moof`) follow the 4 bytes.
    static func fragment(_ track: Track, index: Int, decodeTime: Int64) -> Data {
        let original = fragments(track)[index]
        let moofSize = Int(readUInt32(original, at: 0))
        var moof = [UInt8](original.prefix(moofSize))
        let mdat = original.suffix(from: original.startIndex + moofSize)
        var out: [UInt8] = []
        var growth = 0
        // moof children: mfhd, traf
        var position = 8
        var children: [UInt8] = []
        while position + 8 <= moof.count {
            let size = Int(readUInt32(Data(moof), at: position))
            let type = String(decoding: moof[position + 4..<position + 8], as: UTF8.self)
            var box = Array(moof[position..<position + size])
            if type == "traf" {
                var traf: [UInt8] = Array(box[0..<8])
                var inner = 8
                while inner + 8 <= box.count {
                    let childSize = Int(readUInt32(Data(box), at: inner))
                    let childType = String(decoding: box[inner + 4..<inner + 8], as: UTF8.self)
                    if childType == "tfdt" {
                        var tfdt: [UInt8] = [0, 0, 0, 20] + Array("tfdt".utf8) + [1, 0, 0, 0]
                        tfdt += withUnsafeBytes(of: UInt64(decodeTime).bigEndian, Array.init)
                        growth += tfdt.count - childSize
                        traf += tfdt
                    } else {
                        traf += box[inner..<inner + childSize]
                    }
                    inner += childSize
                }
                box = traf
                writeUInt32(&box, at: 0, UInt32(box.count))
            }
            children += box
            position += size
        }
        out = Array(moof[0..<8]) + children
        writeUInt32(&out, at: 0, UInt32(out.count))
        // trun data_offset (flag 0x000001) counts from the moof start, so it moves with the growth.
        if let trun = find("trun", in: out) {
            let flags = UInt32(out[trun + 9]) << 16 | UInt32(out[trun + 10]) << 8 | UInt32(out[trun + 11])
            if flags & 0x1 != 0 {
                let field = trun + 16
                let value = Int32(bitPattern: readUInt32(Data(out), at: field))
                writeUInt32(&out, at: field, UInt32(bitPattern: value + Int32(growth)))
            }
        }
        moof = out
        return Data(moof) + mdat
    }

    /// `count` video fragments on one continuous timeline from `startTicks`, cycling the fixture's
    /// fragments 1..<6 (fragment 0 carries the encoder's SEI and is larger).
    static func continuousVideo(count: Int, startTicks: Int64 = 0) -> [Data] {
        (0..<count).map { fragment(.video, index: 1 + $0 % 5, decodeTime: startTicks + Int64($0) * videoFragmentTicks) }
    }

    private static func find(_ type: String, in bytes: [UInt8]) -> Int? {
        let needle = Array(type.utf8)
        guard bytes.count >= 8 else { return nil }
        for index in 4...(bytes.count - 4) where Array(bytes[index..<index + 4]) == needle {
            return index - 4
        }
        return nil
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base]) << 24 | UInt32(data[base + 1]) << 16 | UInt32(data[base + 2]) << 8 | UInt32(data[base + 3])
    }

    private static func writeUInt32(_ bytes: inout [UInt8], at offset: Int, _ value: UInt32) {
        bytes[offset] = UInt8(value >> 24)
        bytes[offset + 1] = UInt8(value >> 16 & 0xFF)
        bytes[offset + 2] = UInt8(value >> 8 & 0xFF)
        bytes[offset + 3] = UInt8(value & 0xFF)
    }
}
