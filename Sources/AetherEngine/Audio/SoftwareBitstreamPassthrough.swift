import Foundation
import CoreMedia
import AudioToolbox
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// AC-3, E-AC-3, DTS and TrueHD sent to the receiver undecoded (`LoadOptions.audioBitstreamPassthrough`):
/// FFmpeg's spdif muxer wraps the frames into IEC 61937 bursts (`SpdifMuxer`), which go to the renderer
/// as 16-bit PCM, stereo or (TrueHD) eight channels. tvOS passes PCM to HDMI unchanged, so the receiver finds the sync words and decodes the
/// original stream itself.
///
/// The PCM has to reach HDMI bit for bit. Nothing on the way may touch it: no volume, no shaping, no
/// normalization, no resampling (the session runs at `outputSampleRate`, see `BitstreamOutputPreparer`).
final class SoftwareBitstreamPassthrough: SoftwareAudioProducing, @unchecked Sendable {

    let codec: SpdifMuxer.Codec
    let outputSampleRate: Int
    private let sourceSampleRate: Int

    private let formatDescription: CMAudioFormatDescription
    private let timeBase: AVRational
    private let tap: LazyTapDecoder
    private let lock = NSLock()
    private let muxer: SpdifMuxer
    /// Where the next packet sits when the container left its stamps out.
    private var nextSeconds: Double?
    /// The stamp of the first frame an E-AC-3 burst collects, which is where the burst plays.
    private var burstStart: Double?
    /// The output frame the next burst starts on, nil until the first one and after a flush.
    private var nextFrame: Int64?
    private var loggedPackError = false
    /// The start of a run goes out as pause bursts: the renderer fades in the first samples it plays,
    /// over more than 100 ms (`AudioOutput.keepsBurstsAcrossPause`), and a faded burst sends the receiver
    /// back to PCM. Counted in output frames.
    private var silentFramesLeft = 0
    private lazy var silentFramesAtStart = Int(AudioOutput.burstResumeSilence * Double(outputSampleRate))

    /// The codec this route sends, nil for any other. DTS goes as its core: every DTS receiver decodes
    /// that, while a DTS-HD burst (type IV) left both Sonos silent, and a lossless DTS:X stream is too
    /// large for the 192 kHz stereo transport anyway. TrueHD stays decoded (the object renderer takes
    /// Atmos): its transport needs eight PCM channels at 192 kHz, which neither test route passed. The
    /// muxer packs both (`SpdifMuxer.Codec.dtsHD`, `.trueHD`) for when a route can be shown to carry them.
    static func codec(for codecID: AVCodecID, profile: Int32 = AV_PROFILE_UNKNOWN) -> SpdifMuxer.Codec? {
        switch codecID {
        case AV_CODEC_ID_AC3: return .ac3
        case AV_CODEC_ID_EAC3: return .eac3
        case AV_CODEC_ID_DTS: return .dts
        default: return nil
        }
    }

    init(stream: UnsafeMutablePointer<AVStream>, codec: SpdifMuxer.Codec) throws {
        let par = stream.pointee.codecpar!
        let rate = Int(par.pointee.sample_rate)
        guard rate == 48_000 || rate == 44_100 || (codec == .trueHD && rate == 96_000) else {
            throw AudioDecoderError.noCodecParameters
        }
        self.codec = codec
        self.muxer = try SpdifMuxer(codec: codec, codecpar: par)
        self.outputSampleRate = muxer.outputSampleRate
        self.sourceSampleRate = rate
        self.timeBase = stream.pointee.time_base
        self.tap = LazyTapDecoder(stream: stream)
        self.silentFramesLeft = Int(AudioOutput.burstResumeSilence * Double(muxer.outputSampleRate))
        guard let description = Self.formatDescription(sampleRate: outputSampleRate, channels: codec.channels) else {
            throw AudioDecoderError.noCodecParameters
        }
        self.formatDescription = description
    }

    static func formatDescription(sampleRate: Int, channels: Int) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 8 ? kAudioChannelLayoutTag_MPEG_7_1_C : kAudioChannelLayoutTag_Stereo
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    // MARK: - SoftwareAudioProducing

    func decode(packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] {
        guard packet.pointee.data != nil, packet.pointee.size > 0 else { return [] }
        let tb = timeBase
        let ticks = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        lock.lock()
        defer { lock.unlock() }
        let seconds: Double
        if ticks != Int64.min, tb.den > 0 {
            seconds = Double(ticks) * Double(tb.num) / Double(tb.den)
        } else if let next = nextSeconds {
            seconds = next
        } else {
            return []
        }
        if burstStart == nil { burstStart = seconds }
        var bytes: [UInt8]
        do {
            bytes = try muxer.write(packet)
        } catch {
            if !loggedPackError {
                loggedPackError = true
                EngineLog.emit("[Passthrough] \(codec) frame not packed (\(error)), dropped", category: .swPlayback)
            }
            try? muxer.reset()
            burstStart = nil
            nextSeconds = nil
            return []
        }
        guard !bytes.isEmpty, let start = burstStart else { return [] }
        burstStart = nil
        let frames = bytes.count / muxer.bytesPerFrame
        if silentFramesLeft > 0 {
            silentFramesLeft -= frames
            // Pause bursts, not zeros: after zeros a Sonos Beam fell back to "PCM 2.0" for seconds,
            // behind pause bursts it stayed on Dolby Digital Plus through a seek.
            if let pause = Self.pauseBursts(frames: frames, channels: codec.channels,
                                            gapSourceSamples: frames * sourceSampleRate / outputSampleRate) {
                bytes = pause
            } else {
                bytes = [UInt8](repeating: 0, count: bytes.count)
            }
        }
        // Stamped in output frames, each burst exactly where the last one ended. Stamps rounded from the
        // container's clock land a frame early or late now and then, and the renderer closes such a gap
        // by stretching the audio, which no receiver can parse as a burst any more. Only a real jump
        // (a cut in the stream, over 5 ms) re-anchors.
        let rate = Int64(outputSampleRate)
        let measured = Int64((start * Double(rate)).rounded())
        var out: [CMSampleBuffer] = []
        let frame: Int64
        if let expected = nextFrame, abs(measured - expected) <= rate / 200 {
            frame = expected
        } else if let expected = nextFrame, measured > expected, measured - expected <= rate,
                  let pause = Self.pauseBursts(frames: Int(measured - expected), channels: codec.channels,
                                               gapSourceSamples: Int((measured - expected) * Int64(sourceSampleRate) / rate)),
                  let filler = makeBuffer(pause, at: expected, frames: Int(measured - expected)) {
            // A hole inside the stream goes out as IEC 61937 pause bursts, which tell the receiver to
            // hold its decoder instead of dropping to PCM and searching for a format again.
            out.append(filler)
            frame = measured
        } else {
            frame = measured
        }
        nextFrame = frame + Int64(frames)
        nextSeconds = Double(frame + Int64(frames)) / Double(rate)
        if let buffer = makeBuffer(bytes, at: frame, frames: frames) { out.append(buffer) }
        return out
    }

    private func makeBuffer(_ bytes: [UInt8], at frame: Int64, frames: Int) -> CMSampleBuffer? {
        bytes.withUnsafeBytes { bytes in
            AudioSampleBuffers.make(
                bytes: bytes, time: CMTime(value: frame, timescale: CMTimeScale(outputSampleRate)),
                formatDescription: formatDescription, sampleCount: frames, compressedPacket: false)
        }
    }

    /// IEC 61937 pause bursts (data type 3) filling `frames` output frames: one burst every three
    /// sampling periods, each Pa Pb Pc Pd plus the gap length in source samples and a zero word, as Kodi
    /// writes them. Stereo only; an eight-channel (HBR) stream gets none and keeps re-anchoring.
    static func pauseBursts(frames: Int, channels: Int, gapSourceSamples: Int) -> [UInt8]? {
        guard channels == 2, frames > 0 else { return nil }
        let period = 3
        var bytes = [UInt8](repeating: 0, count: frames * 4)
        let gap = UInt16(clamping: gapSourceSamples)
        let words: [UInt16] = [0xF872, 0x4E1F, 0x0003, 0x0020, gap, 0]
        var offset = 0
        while offset + period * 4 <= bytes.count {
            for (i, word) in words.enumerated() {
                bytes[offset + 2 * i] = UInt8(word & 0xFF)
                bytes[offset + 2 * i + 1] = UInt8(word >> 8)
            }
            offset += period * 4
        }
        return bytes
    }

    func flush() {
        lock.lock()
        try? muxer.reset()
        burstStart = nil
        nextSeconds = nil
        nextFrame = nil
        silentFramesLeft = silentFramesAtStart
        lock.unlock()
        tap.flush()
    }

    func close() {
        tap.close()
    }

    func tapBuffers(for packet: UnsafeMutablePointer<AVPacket>, produced: [CMSampleBuffer]) -> [CMSampleBuffer] {
        tap.buffers(for: packet)
    }
}
