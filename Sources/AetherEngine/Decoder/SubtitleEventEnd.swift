import Foundation
import AetherLibavcodec

/// When a decoded subtitle event ends, as an offset from its packet's timestamp.
enum SubtitleEventEnd {
    /// For an event that names no end. A bitmap set is closed by its successor long before this.
    static let openEndedFallbackSeconds = 5.0

    /// AE#1254: an ASS/SSA event's length IS the packet's duration (Matroska's BlockDuration, the
    /// ass demuxer's End minus Start), so 0 means the event lasts no time. Karaoke templates leave
    /// hundreds of those, and libass never draws them; under the 5 s fallback they sat over the
    /// following lines. A missing BlockDuration also reads 0, but FFmpeg's own Matroska muxer
    /// writes a zero-length ASS event exactly that way, so the two cannot be told apart and mean
    /// the same in practice.
    static func isZeroLengthEvent(endDisplayTimeMs: UInt32, packetDuration: Int64, codecID: AVCodecID) -> Bool {
        endDisplayTimeMs == 0 && packetDuration <= 0
            && (codecID == AV_CODEC_ID_ASS || codecID == AV_CODEC_ID_SSA)
    }

    /// A zero-length event returns `startOffset`, which every caller drops as `endTime <= startTime`.
    static func offset(endDisplayTimeMs: UInt32,
                       packetDuration: Int64,
                       timeBaseSeconds: Double,
                       startOffset: Double,
                       codecID: AVCodecID) -> Double {
        if endDisplayTimeMs > 0 { return Double(endDisplayTimeMs) / 1000.0 }
        if packetDuration > 0 { return Double(packetDuration) * timeBaseSeconds }
        if isZeroLengthEvent(endDisplayTimeMs: endDisplayTimeMs, packetDuration: packetDuration, codecID: codecID) {
            return startOffset
        }
        return openEndedFallbackSeconds
    }

    /// Callers log once per decoder, so a track whose every block lost its duration does not go silent unseen.
    static func logFirstDrop(at seconds: Double, path: String) {
        EngineLog.emit("[AetherEngine] AE#1254: \(path) ASS event at \(String(format: "%.3f", seconds)) s "
                       + "has no duration, dropped as zero-length (logged once per decoder)",
                       category: .engine)
    }
}
