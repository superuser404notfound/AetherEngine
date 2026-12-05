import Foundation
import AetherLibavcodec
import AetherLibavutil

/// AE#1180: tells a wrong clear-key from a right one by decoding the first samples. CENC carries no
/// key check value, and AES with a wrong key of the right length gives bytes of the right length, so
/// the demuxer cannot tell. The decoder can: from a sync sample, a right key decodes cleanly and a
/// wrong one fails or conceals on every frame.
///
/// Measured on 320x240 H.264 + AAC, encrypted `cenc` (AES-CTR), with a wrong 16-byte key: every H.264
/// frame concealed or failed ("non-existing PPS", "no frame!"), every AAC frame failed
/// ("channel element is not allocated"). Without this check the native route played a black picture
/// to `.ended` and the software route showed noise and stalled, and neither reported an error.
enum DecryptionKeyCheck {

    /// Samples decoded per stream, counted from its first sync sample. Few, because the answer comes
    /// on the first one: a right key decodes it, a wrong one does not.
    static let samplesPerStream = 4

    enum Verdict: Equatable {
        /// At least as many clean frames as failures: the key decrypts this stream.
        case decrypts
        /// More failures than clean frames: the key does not decrypt this stream.
        case wrongKey(failures: Int)
        /// No decoder, no sync sample, or nothing came out. Says nothing about the key.
        case inconclusive
    }

    /// Decodes `packets` (the stream's first sync sample and what follows it, in order) and counts the
    /// frames that came out clean against those that failed or were concealed.
    static func verdict(codecpar: UnsafePointer<AVCodecParameters>,
                        packets: [UnsafeMutablePointer<AVPacket>]) -> Verdict {
        guard !packets.isEmpty, let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else {
            return .inconclusive
        }
        let ctx: UnsafeMutablePointer<AVCodecContext>
        do {
            ctx = try FFmpegDecoderContext.open(
                codec: codec, codecpar: codecpar, maxPixels: FFmpegDecoderContext.maxVideoPixels,
                options: ["hwaccel": "none"]
            ) { ctx in
                ctx.pointee.get_format = FFmpegDecoderContext.softwareOnlyGetFormat
                // One thread: frame threading holds frames back past the few packets sampled here.
                ctx.pointee.thread_count = 1
            }
        } catch {
            return .inconclusive
        }
        var ownedCtx: UnsafeMutablePointer<AVCodecContext>? = ctx
        defer { avcodec_free_context(&ownedCtx) }
        var frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        guard let f = frame else { return .inconclusive }
        defer { av_frame_free(&frame) }

        var clean = 0, failures = 0
        func drain() {
            while true {
                let ret = avcodec_receive_frame(ctx, f)
                if ret == FFmpegErr.eagain || ret == FFmpegErr.eof { return }
                if ret < 0 { failures += 1; return }
                let corrupt = (f.pointee.flags & (1 << 0)) != 0   // AV_FRAME_FLAG_CORRUPT
                if corrupt || f.pointee.decode_error_flags != 0 { failures += 1 } else { clean += 1 }
                av_frame_unref(f)
            }
        }
        for packet in packets {
            var ret = avcodec_send_packet(ctx, packet)
            if ret == FFmpegErr.eagain {
                drain()
                ret = avcodec_send_packet(ctx, packet)
            }
            if ret < 0 && ret != FFmpegErr.eagain { failures += 1 }
            drain()
        }
        _ = avcodec_send_packet(ctx, nil)
        drain()

        if failures > clean { return .wrongKey(failures: failures) }
        return clean > 0 ? .decrypts : .inconclusive
    }
}
