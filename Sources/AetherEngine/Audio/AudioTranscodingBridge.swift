import Foundation
import AetherLibavcodec
import AetherLibavutil

/// What the segment producer and the engine need from an audio bridge: source packets in,
/// fMP4-legal packets out, plus the restart/EOF/diagnostic surface the producer lifecycle drives.
///
/// Two implementations. `AudioBridge` is libavcodec end to end (decode, resample, E-AC-3 or FLAC).
/// `SpatialAudioBridge` renders TrueHD Atmos objects into a speaker bed and encodes it as APAC,
/// which libavcodec cannot encode or mux, so it also supplies the sample entry the muxer writes.
protocol AudioTranscodingBridge: AnyObject, Sendable {
    /// Parameters of the stream the muxer's audio track is built from. For a bridge that sets
    /// `soundSampleEntryOverride`, these describe a stand-in movenc can write, not the real codec.
    var encoderCodecpar: UnsafeMutablePointer<AVCodecParameters>? { get }
    var encoderTimeBase: AVRational { get }

    /// A complete sample entry box that replaces the one movenc writes for the audio track, or nil
    /// to keep movenc's.
    var soundSampleEntryOverride: Data? { get }

    /// Channels the delivered track really carries, for the master's `CHANNELS`, when the muxer's
    /// codec parameters describe a stand-in instead (the APAC bed behind a 2-channel ALAC stand-in).
    /// Nil reads the count off `encoderCodecpar`.
    var servedChannelCount: Int? { get }

    /// AE#783: the most bits per second the delivered track can carry, which the master's
    /// `BANDWIDTH` has to cover.
    var peakOutputBitRate: Int64 { get }

    /// Decode, transcode and return 0+ packets in `encoderTimeBase`. The caller owns them and frees
    /// them with `trackedPacketFree` after muxing.
    func feed(packet: UnsafePointer<AVPacket>) throws -> [UnsafeMutablePointer<AVPacket>]
    /// Packets for audio already fed that the bridge is still encoding, waited for. The producer
    /// calls it before cutting a segment, so a cut splits the audio where a synchronous encode would.
    func settle() -> [UnsafeMutablePointer<AVPacket>]
    /// Drain at source EOF. The bridge is unusable afterwards until `startSegment`.
    func flush() -> [UnsafeMutablePointer<AVPacket>]
    /// A producer restart boundary: drop buffered audio and rebase timestamps off the next packet.
    func startSegment()
    /// Live splice gap correction, in seconds.
    func noteTimelineJump(deltaSeconds: Double)
    /// AE#1208: fill gaps in the source with silence (VOD). The producer reads what was filled
    /// through `takeFilledGaps`, so a stretch the video lost too still arms the damaged-stretch skip.
    func setFillsSourceGaps(_ on: Bool)
    func takeFilledGaps() -> [AudioBridge.FilledGap]
    func close()

    var feedStats: AudioBridge.FeedStats { get }
    var liveBytes: AudioBridge.LiveBytes { get }
    var fifoSampleCount: Int { get }
    var outputBytesLifetime: Int64 { get }

    /// What the object renderer is doing, for `LiveTelemetry.objectAudio`; nil for a bridge without
    /// one. Read off the pump thread, like `outputBytesLifetime`.
    var objectAudioActivity: ObjectAudioActivity? { get }
}

/// AE#1366: marks an audio packet whose time the producer made up because the source carried none. The mark
/// sits on the packet, so it survives the pre-gate buffer and the held-audio queue between the two. A bridge
/// may place such a packet by its time but never measure a gap with it: a made-up time is a guess of whole
/// ticks, and TrueHD's 0.833 ms units stepped by 1 ms ran 20 % ahead of their own samples.
enum SynthesizedAudioTime {
    nonisolated(unsafe) private static let tag = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

    static func mark(_ packet: UnsafeMutablePointer<AVPacket>) {
        packet.pointee.opaque = tag
    }

    static func isMarked(_ packet: UnsafePointer<AVPacket>) -> Bool {
        packet.pointee.opaque == tag
    }
}

extension AudioBridge: AudioTranscodingBridge {
    var soundSampleEntryOverride: Data? { nil }
    var servedChannelCount: Int? { nil }
    var peakOutputBitRate: Int64 {
        guard let cp = encoderCodecpar else { return 0 }
        return Self.peakBitRate(bitRate: cp.pointee.bit_rate,
                                channels: cp.pointee.ch_layout.nb_channels,
                                sampleRate: cp.pointee.sample_rate,
                                bitsPerRawSample: cp.pointee.bits_per_raw_sample)
    }

    /// A constant-rate encoder (E-AC-3) states its rate. FLAC is variable and never exceeds the PCM
    /// it encodes by more than its frame headers, so its ceiling is the PCM rate.
    static func peakBitRate(bitRate: Int64, channels: Int32, sampleRate: Int32, bitsPerRawSample: Int32) -> Int64 {
        if bitRate > 0 { return bitRate }
        let bits = bitsPerRawSample > 0 ? Int64(bitsPerRawSample) : 32
        return Int64(max(0, channels)) * Int64(max(0, sampleRate)) * bits
    }
    func settle() -> [UnsafeMutablePointer<AVPacket>] { [] }
}

extension AudioTranscodingBridge {
    var objectAudioActivity: ObjectAudioActivity? { nil }
    func setFillsSourceGaps(_ on: Bool) {}
    func takeFilledGaps() -> [AudioBridge.FilledGap] { [] }
}
