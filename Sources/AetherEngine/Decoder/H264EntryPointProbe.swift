import Foundation
import AetherLibavcodec

/// Whether an H.264 file has keyframes a decoder cannot start on from scratch by the letter of the
/// standard: I pictures that are no IDR (an open GOP, the usual shape of a Blu-ray). They carry a
/// recovery point message, containers list them as keyframes, and most Apple hardware starts on them.
/// The A10X does not, see `VideoRoutingPolicy.nativeNeedsIDREntry`.
enum H264EntryPointProbe {

    enum Verdict: Equatable {
        /// A keyframe without an IDR slice was found, as the n-th keyframe of the sample.
        case openEntry(atKeyframe: Int)
        /// Every keyframe of a full sample was an IDR.
        case idrOnly(keyframes: Int)
        /// The sample ended before it could tell.
        case inconclusive(keyframes: Int)
    }

    /// Keyframes that end a sample with only IDRs. The two Blu-ray samples at hand had an open entry
    /// as their second keyframe, a second into the file.
    static let keyframeTarget = 4
    /// Compressed bytes the sample may read, about four seconds of a Blu-ray.
    static let byteBudget = 12 * 1024 * 1024
    /// Checked between packets, so one read that stalls can take longer.
    static let wallClockBudget: TimeInterval = 2.0

    /// Reads packets from the demuxer's position, so the caller has to reposition it afterwards.
    static func run(
        demuxer: Demuxer,
        streamIndex: Int32,
        keyframeTarget: Int = H264EntryPointProbe.keyframeTarget,
        byteBudget: Int = H264EntryPointProbe.byteBudget,
        wallClockBudget: TimeInterval = H264EntryPointProbe.wallClockBudget
    ) -> Verdict {
        guard streamIndex >= 0, let codecpar = demuxer.stream(at: streamIndex)?.pointee.codecpar,
              codecpar.pointee.codec_id == AV_CODEC_ID_H264 else { return .inconclusive(keyframes: 0) }
        let framing = A53SEIParser.nalFraming(
            codec: .h264, extradata: codecpar.pointee.extradata, size: Int(codecpar.pointee.extradata_size))
        let deadline = Date(timeIntervalSinceNow: wallClockBudget)
        var keyframes = 0
        var bytesRead = 0
        while keyframes < keyframeTarget, bytesRead < byteBudget, Date() < deadline {
            guard let packet = try? demuxer.readPacket() else { break }
            defer {
                av_packet_unref(packet)
                av_packet_free_safe(packet)
            }
            bytesRead += Int(packet.pointee.size)
            guard packet.pointee.stream_index == streamIndex,
                  packet.pointee.flags & AV_PKT_FLAG_KEY != 0,
                  let data = packet.pointee.data, packet.pointee.size > 0,
                  let isIDR = opensWithIDR(
                      UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)), framing: framing)
            else { continue }
            keyframes += 1
            if !isIDR { return .openEntry(atKeyframe: keyframes) }
        }
        return keyframes >= keyframeTarget ? .idrOnly(keyframes: keyframes) : .inconclusive(keyframes: keyframes)
    }

    /// Whether the access unit's first slice is an IDR slice; nil when no slice was found. The first one
    /// decides, because the second field of an IDR frame may be coded as an ordinary picture.
    static func opensWithIDR(_ data: UnsafeBufferPointer<UInt8>, framing: VideoNALFraming) -> Bool? {
        func verdict(_ header: UInt8) -> Bool? {
            switch header & 0x1f {
            case 5: return true
            case 1, 2: return false
            default: return nil
            }
        }
        switch framing {
        case .annexB:
            var index = 0
            while index + 3 < data.count {
                if data[index] == 0, data[index + 1] == 0, data[index + 2] == 1 {
                    if let answer = verdict(data[index + 3]) { return answer }
                    index += 3
                } else {
                    index += 1
                }
            }
        case .lengthPrefixed(let size):
            var index = 0
            while index + size < data.count {
                var length = 0
                for offset in 0..<size { length = length << 8 | Int(data[index + offset]) }
                index += size
                guard length > 0, length <= data.count - index else { return nil }
                if let answer = verdict(data[index]) { return answer }
                index += length
            }
        }
        return nil
    }
}
