import AetherLibavcodec
import Foundation

/// Times for the packets of an audio stream a live source adds after the open.
///
/// libavformat splits such a stream into frames, but it never probed it and does not know how long a frame is. So only
/// the first frame of each PES packet has a timestamp, one in about 17 for AAC at a low bit rate. The live loops keep
/// a packet by its time, and would drop the others. Demux thread only.
struct LateAudioTimestamps {
    private struct Track {
        let ticksPerSecond: Double
        var last = Int64.min
        var step: Int64 = 0
        var sinceStamped: Int64 = 0
        var stampedAt = Int64.min
    }

    private var tracks: [Int32: Track] = [:]

    mutating func add(_ stream: Int32, timeBaseSeconds: Double) {
        guard timeBaseSeconds > 0 else { return }
        tracks[stream] = Track(ticksPerSecond: 1 / timeBaseSeconds)
    }

    /// Fills in the time of a packet that has none. Packets of other streams are left alone.
    mutating func fill(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard var track = tracks[packet.pointee.stream_index] else { return }
        defer { tracks[packet.pointee.stream_index] = track }
        let bytes = UnsafeBufferPointer(start: packet.pointee.data, count: Int(max(0, packet.pointee.size)))
        let adtsSeconds = Self.adtsFrameSeconds(bytes), isADTS = adtsSeconds != nil
        if let adtsSeconds { track.step = Int64((adtsSeconds * track.ticksPerSecond).rounded()) }
        if packet.pointee.pts == Int64.min { packet.pointee.pts = packet.pointee.dts }
        if packet.pointee.pts != Int64.min {
            // Another codec: the frames between two stamped ones share the time between them.
            // Lost packets make that too long, so the shortest one counts.
            if !isADTS, track.stampedAt != Int64.min, packet.pointee.pts > track.stampedAt {
                let step = (packet.pointee.pts - track.stampedAt) / (track.sinceStamped + 1)
                track.step = track.step == 0 ? step : min(track.step, step)
            }
            track.stampedAt = packet.pointee.pts
            track.sinceStamped = 0
            track.last = packet.pointee.pts
            return
        }
        track.sinceStamped += 1
        guard track.last != Int64.min, track.step > 0 else { return }
        track.last += track.step
        packet.pointee.pts = track.last
        packet.pointee.dts = track.last
    }

    /// How long the AAC frame behind an ADTS header plays. Nil for anything else.
    static func adtsFrameSeconds(_ bytes: UnsafeBufferPointer<UInt8>) -> Double? {
        let rates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]
        guard bytes.count >= 7, bytes[0] == 0xFF, bytes[1] & 0xF6 == 0xF0 else { return nil }
        let index = Int(bytes[2] >> 2 & 0x0F)
        guard index < rates.count else { return nil }
        return 1_024 * Double(bytes[6] & 0x03 + 1) / Double(rates[index])
    }
}
