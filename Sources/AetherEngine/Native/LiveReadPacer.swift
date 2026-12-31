import Foundation

/// Holds the software ring reader when advancing further would evict unplayed media ahead of the
/// active playback cursor.
///
/// `DirectLiveAudioReadAhead` bounds how far the direct live loop reads; the ring reader otherwise
/// reads as fast as the source delivers. A source served faster than real time (such as a looping
/// clip delivered at download speed) would evict the keyframe the feeder plays from and rewrite the
/// spool without end.
///
/// Holding is tied to the ring's own effective eviction bounds (its time window and byte cap) rather
/// than a fixed wall-clock distance, so:
/// - a large DVR ring meant to hold a recording still in progress (hours of history under
///   `liveDVRByteBudget`) keeps reading at link speed until it nears its own window or byte budget;
/// - a short DVR ring, a cushion-only ring, a strict ring under its startup or playback-cushion cap,
///   or any byte-capped ring holds before evicting unplayed media;
/// - a real panel's connect burst drains freely while the live join is still placing the cursor, a
///   paused live session keeps advancing its live edge for timeshift, and `backgroundAudioOnly`
///   disables the hold (shared with `ringAtHeadroom`) so the video gate does not stall audio when
///   the display layer stops draining in the background.
///
/// While a faster-than-real-time HTTP live source is held long enough, `AVIOReader` stops at its
/// 64 MB `liveWinHighWaterDefault` backstop and reconnects once drained. Three real-time channel
/// edge cases can also engage the hold or that backstop:
/// - Timeshift at the oldest end of a full ring: a viewer playing at the oldest position of a full
///   byte-capped or time-capped ring sits at the hold threshold, pausing the reader as chunks free.
///   The first hold on a full ring can last up to 4 s plus one GOP (waiting for the active GOP's
///   keyframe chunk to pass before chunks free), or up to 2 chunks (8 MB at the default 4 MB chunk
///   target, well below the 64 MB HTTP window).
/// - Playback below 1x: on a real-time source played slower than 1x, the cursor falls behind until
///   the reader reaches the hold and stays there, so an HTTP source fills its 64 MB
///   `liveWinHighWaterDefault` window and drops off/reconnects.
/// - Large connect burst under a tight strict cushion: if a join settles after
///   `maximumSettleSeconds` (1.5 s) while a long connect burst (for example 49 s) is still landing
///   under a small strict cushion (for example 12 s), the remainder buffers in `AVIOReader`'s 64 MB
///   window; if that 64 MB limit is reached, `AVIOReader` ends the connection and reconnects once
///   drained, losing media broadcast during the disconnect.
enum LiveReadPacer {
    /// Target margin kept below the ring's effective time window before holding.
    static let defaultTimeHeadroomSeconds: Double = 4

    /// Fallback absolute ceiling for byte headroom when `chunkTargetBytes` is zero.
    static let defaultMaxByteHeadroom: Int = 8 << 20

    /// How often a held reader rechecks headroom when nothing has broadcast yet.
    static let pollIntervalSeconds: TimeInterval = 0.05

    /// Time headroom kept below `windowSeconds` before holding the reader.
    static func timeHeadroomSeconds(forWindow windowSeconds: Double) -> Double {
        guard windowSeconds.isFinite, windowSeconds > 0 else { return 0 }
        return min(defaultTimeHeadroomSeconds, windowSeconds * 0.25)
    }

    /// Byte headroom kept below `byteCap` before holding the reader.
    ///
    /// Capped at two chunks (8 MiB at the default 4 MiB chunk target, well below `AVIOReader`'s
    /// 64 MiB HTTP window) so timeshift at the oldest end of a full multi-gigabyte ring pauses
    /// only briefly as chunks free.
    static func byteHeadroom(forCap byteCap: Int, chunkTargetBytes: Int) -> Int {
        guard byteCap > 0 else { return 0 }
        let chunk = max(0, chunkTargetBytes)
        let twoChunks = chunk > 0
            ? (chunk <= Int.max / 2 ? chunk * 2 : Int.max)
            : defaultMaxByteHeadroom
        let scaled = min(byteCap / 16, twoChunks)
        return min(byteCap / 2, max(chunk, scaled))
    }

    /// Minimum unplayed media ahead of the cursor required before the byte-cap rule may hold:
    /// `AudioLookaheadPolicy.targetLeadSeconds` (4 s) on a default ring so an oversized single GOP
    /// never starves the audio look-ahead pump down to one packet or suppresses underrun pauses,
    /// and `AudioLookaheadPolicy.rebufferResumeLeadSeconds` (2 s) on a strict-retention ring whose
    /// cap may hold less than 4 s of media (further capped at half a short window).
    static func byteHoldMinimumLeadSeconds(forWindow windowSeconds: Double, strictRetention: Bool) -> Double {
        let base = strictRetention
            ? AudioLookaheadPolicy.rebufferResumeLeadSeconds
            : AudioLookaheadPolicy.targetLeadSeconds
        guard windowSeconds.isFinite, windowSeconds > 0 else { return base }
        return min(base, windowSeconds * 0.5)
    }

    /// Whether advancing the ring reader risks evicting unplayed media at the playback cursor.
    ///
    /// - Parameters:
    ///   - aheadSeconds: `edge - cursorPts` when both are finite, nil otherwise.
    ///   - windowSeconds: Effective retention window matching `PacketRingBuffer.evictLocked`.
    ///   - diskBytesFromCursor: Disk bytes from the active GOP's keyframe chunk through the tail
    ///     chunk (played chunks strictly behind the active GOP's keyframe chunk are evictable for
    ///     free and excluded).
    ///   - byteCap: Effective byte cap matching `PacketRingBuffer.evictLocked`.
    ///   - chunkTargetBytes: The ring's chunk roll target.
    ///   - strictRetention: Whether the ring uses strict capacity-lease retention.
    static func shouldHold(
        aheadSeconds: Double?,
        windowSeconds: Double,
        diskBytesFromCursor: Int,
        byteCap: Int,
        chunkTargetBytes: Int,
        strictRetention: Bool = false
    ) -> Bool {
        guard let aheadSeconds, aheadSeconds.isFinite, aheadSeconds >= 0 else { return false }
        if windowSeconds.isFinite, windowSeconds > 0 {
            let margin = timeHeadroomSeconds(forWindow: windowSeconds)
            if aheadSeconds >= windowSeconds - margin { return true }
        }
        if byteCap > 0 {
            let minLead = byteHoldMinimumLeadSeconds(forWindow: windowSeconds, strictRetention: strictRetention)
            if aheadSeconds >= minLead {
                let margin = byteHeadroom(forCap: byteCap, chunkTargetBytes: chunkTargetBytes)
                if diskBytesFromCursor >= byteCap - margin { return true }
            }
        }
        return false
    }
}
