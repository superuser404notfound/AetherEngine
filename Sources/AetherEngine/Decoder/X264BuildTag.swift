import Foundation
import AetherLibavcodec

/// The x264 build an H.264 stream names in its first picture, handed to a decoder that opens past it.
///
/// x264 before build 151 wrote the 8x8 transform of 4:4:4 pictures differently from the standard, and
/// libavcodec decodes such a stream correctly only once it knows the build. It learns the build from
/// the "x264 - core N" text in the first picture's SEI, so a decoder that starts after a seek never
/// sees it and smears every picture, rows dragged down the frame. `x264_build` tells the decoder up front.
enum X264BuildTag {
    static let decoderOptionName = "x264_build"

    /// Packets read from the head of the source to find the first picture.
    static let packetsLookedAt = 64

    private static let signature = Array("x264 - core ".utf8)

    /// High 4:4:4 Predictive (244) and CAVLC 4:4:4 Intra (44), with or without the Intra flag: the
    /// profiles whose decode depends on the build.
    static func matters(codecID: AVCodecID, profile: Int32) -> Bool {
        guard codecID == AV_CODEC_ID_H264, profile >= 0 else { return false }
        switch profile & ~0x800 {
        case 244, 44: return true
        default: return false
        }
    }

    /// The build named in `bytes`, or nil when they carry no x264 text.
    static func build(in bytes: UnsafeRawBufferPointer) -> Int? {
        let count = bytes.count
        guard count >= signature.count else { return nil }
        var at = 0
        while at + signature.count <= count {
            var same = true
            for offset in 0..<signature.count where bytes[at + offset] != signature[offset] {
                same = false
                break
            }
            if same {
                var build = 0
                var digits = 0
                var index = at + signature.count
                while index < count, digits < 9, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                    build = build * 10 + Int(bytes[index] - 0x30)
                    digits += 1
                    index += 1
                }
                return digits == 0 ? nil : build
            }
            at += 1
        }
        return nil
    }

    /// The option value a decoder of `codecID` opens with, or nil for none.
    static func decoderOption(codecID: AVCodecID, build: Int?) -> String? {
        guard codecID == AV_CODEC_ID_H264, let build, build >= 0 else { return nil }
        return String(build)
    }
}

extension Demuxer {
    /// The x264 build of the first picture of `streamIndex`, read without consuming a packet: the packets
    /// looked at stay queued for the next read. Only for the profiles `X264BuildTag.matters` names, so
    /// every other stream reads nothing here.
    func x264BuildOfFirstPicture(streamIndex: Int32) -> Int? {
        // `withStream`, not `stream(at:)`: this runs off the main actor, where a stop() may close the demuxer.
        guard withStream(at: streamIndex, { stream -> Bool in
            guard let codecpar = stream.pointee.codecpar else { return false }
            return X264BuildTag.matters(codecID: codecpar.pointee.codec_id, profile: codecpar.pointee.profile)
        }) == true else { return nil }
        var found: Int?
        try? peekPackets(maxPackets: X264BuildTag.packetsLookedAt) { packet in
            guard packet.pointee.stream_index == streamIndex else { return false }
            if let data = packet.pointee.data, packet.pointee.size > 0 {
                found = X264BuildTag.build(in: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
            }
            return true
        }
        return found
    }
}
