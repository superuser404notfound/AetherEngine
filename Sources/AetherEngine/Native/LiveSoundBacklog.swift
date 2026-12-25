import Foundation
import AetherLibavcodec

/// The recent past of every audio track of a software live session without a ring, kept for an in-place switch.
///
/// AE#1100 switches a ring-fed live session's audio in place because the ring stores every track.
/// A live session without a ring (no `dvrWindowSeconds`, no `liveEdgeCushionSeconds`) reads through
/// `DirectLiveAudioReadAhead`: the read loop already receives every track of the source and decodes
/// one, but it has read seconds of audio past the clock, up to `starvedVideoAudioCeilingSeconds`. Without
/// the recent past of the other tracks, a new track could only start that far ahead of the playhead.
/// So the loop keeps the last few seconds of each track here, and a switch starts the new track just
/// past the clock. The playing track is kept too: a switch flushes what was queued of it, and a viewer
/// who switches straight back needs it again. Demux thread only.
final class LiveSoundBacklog {
    /// Longer than the longest audio lead the read loop builds over the clock: after a source stall it reads on
    /// for starved video until the audio is 12 s ahead (AE#1145).
    static let windowSeconds = max(AudioLookaheadPolicy.targetLeadSeconds,
                                   SoftwarePlaybackHost.starvedVideoAudioCeilingSeconds) + 4
    /// How far past the clock the new track starts. Its first buffer has to reach the renderer before
    /// its time, or the renderer drops it as late.
    static let switchLeadSeconds = 0.25

    /// A longer step between two packets of a track is a seam in its timestamps. What was kept before it is
    /// on another timeline, and one packet stamped far ahead would hold every later one, so it goes.
    static let largestStepSeconds = 2.0

    private var kept: [Int32: [(seconds: Double, packet: UnsafeMutablePointer<AVPacket>)]] = [:]

    deinit { clear() }

    var count: Int { kept.values.reduce(0) { $0 + $1.count } }

    /// Keeps a reference to `packet` (the caller still owns `packet`) and lets go of what has fallen
    /// out of the window on that track. `seconds` is the packet's time on the session's timeline and
    /// `offsetTicks` the fold between that timeline and the source's (`LiveTimelineFold`): the kept packet
    /// is moved by it, since a switch decodes it as it is.
    func keep(_ packet: UnsafeMutablePointer<AVPacket>, stream: Int32, seconds: Double, offsetTicks: Int64? = 0) {
        guard seconds.isFinite, let copy = av_packet_clone(packet) else { return }
        if offsetTicks != 0 {
            copy.pointee.pts = SourceTimestampBounds.shifted(copy.pointee.pts, back: offsetTicks)
            copy.pointee.dts = SourceTimestampBounds.shifted(copy.pointee.dts, back: offsetTicks)
        }
        if let last = kept[stream]?.last, abs(seconds - last.seconds) > Self.largestStepSeconds { drop(stream) }
        var packets = kept[stream] ?? []
        packets.append((seconds, copy))
        let floor = seconds - Self.windowSeconds
        var dropped = 0
        while dropped < packets.count, packets[dropped].seconds < floor {
            var old: UnsafeMutablePointer<AVPacket>? = packets[dropped].packet
            av_packet_free(&old)
            dropped += 1
        }
        if dropped > 0 { packets.removeFirst(dropped) }
        kept[stream] = packets
    }

    /// References to the packets of `stream` from `seconds` on, oldest first; the caller frees them. The
    /// track stays kept.
    func packets(of stream: Int32, from seconds: Double) -> [UnsafeMutablePointer<AVPacket>] {
        (kept[stream] ?? []).filter { $0.seconds >= seconds }.compactMap { av_packet_clone($0.packet) }
    }

    func clear() {
        for stream in Array(kept.keys) { drop(stream) }
    }

    private func drop(_ stream: Int32) {
        for entry in kept.removeValue(forKey: stream) ?? [] {
            var old: UnsafeMutablePointer<AVPacket>? = entry.packet
            av_packet_free(&old)
        }
    }
}
