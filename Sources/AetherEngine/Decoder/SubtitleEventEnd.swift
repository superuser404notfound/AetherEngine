import AetherLibavcodec

/// When a decoded subtitle event ends, as an offset from its packet's timestamp.
enum SubtitleEventEnd {
    /// For an event that names no end. A bitmap set is closed by its successor long before this.
    static let openEndedFallbackSeconds = 5.0

    /// AE#1254: an ASS/SSA event's length IS the packet's duration (Matroska's BlockDuration, the
    /// ass demuxer's End minus Start), so 0 means the event lasts no time. Karaoke templates leave
    /// hundreds of those, and libass never draws them; under the 5 s fallback they sat over the
    /// following lines. The offset then equals `startOffset`, which every caller drops.
    static func offset(endDisplayTimeMs: UInt32,
                       packetDuration: Int64,
                       timeBaseSeconds: Double,
                       startOffset: Double,
                       codecID: AVCodecID) -> Double {
        if endDisplayTimeMs > 0 { return Double(endDisplayTimeMs) / 1000.0 }
        if packetDuration > 0 { return Double(packetDuration) * timeBaseSeconds }
        if codecID == AV_CODEC_ID_ASS || codecID == AV_CODEC_ID_SSA { return startOffset }
        return openEndedFallbackSeconds
    }
}
