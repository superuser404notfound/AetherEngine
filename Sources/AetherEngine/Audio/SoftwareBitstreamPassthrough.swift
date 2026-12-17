import Foundation
import CoreMedia
import AudioToolbox
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// AC-3, E-AC-3 and DTS sent to the receiver undecoded (`LoadOptions.audioBitstreamPassthrough`): each
/// frame is wrapped into an IEC 61937 burst (`IEC61937Packer`) and handed to the renderer as stereo
/// 16-bit PCM. tvOS passes PCM to HDMI unchanged, so the receiver finds the sync words and decodes the
/// original stream itself.
///
/// The PCM has to reach HDMI bit for bit. Nothing on the way may touch it: no volume, no shaping, no
/// normalization, no resampling (the session runs at `outputSampleRate`, see `BitstreamOutputPreparer`).
final class SoftwareBitstreamPassthrough: SoftwareAudioProducing, @unchecked Sendable {

    let codec: IEC61937Packer.Codec
    let outputSampleRate: Int

    private let formatDescription: CMAudioFormatDescription
    private let timeBase: AVRational
    private let sourceSampleRate: Int
    private let tap: LazyTapDecoder
    private let lock = NSLock()
    private var packer: IEC61937Packer
    /// Where the next packet sits when the container left its stamps out.
    private var nextSeconds: Double?
    /// The stamp of the first frame an E-AC-3 burst collects, which is where the burst plays.
    private var burstStart: Double?
    /// The output frame the next burst starts on, nil until the first one and after a flush.
    private var nextFrame: Int64?
    private var loggedPackError = false

    /// The codec this route can carry, nil for any other.
    static func codec(for codecID: AVCodecID) -> IEC61937Packer.Codec? {
        switch codecID {
        case AV_CODEC_ID_AC3: return .ac3
        case AV_CODEC_ID_EAC3: return .eac3
        case AV_CODEC_ID_DTS: return .dts
        default: return nil
        }
    }

    init(stream: UnsafeMutablePointer<AVStream>, codec: IEC61937Packer.Codec) throws {
        let rate = Int(stream.pointee.codecpar.pointee.sample_rate)
        guard rate == 48_000 || rate == 44_100 else { throw AudioDecoderError.noCodecParameters }
        self.codec = codec
        self.sourceSampleRate = rate
        self.outputSampleRate = IEC61937Packer.outputSampleRate(codec: codec, sourceSampleRate: rate)
        self.timeBase = stream.pointee.time_base
        self.packer = IEC61937Packer(codec: codec)
        self.tap = LazyTapDecoder(stream: stream)
        guard let description = Self.formatDescription(sampleRate: outputSampleRate) else {
            throw AudioDecoderError.noCodecParameters
        }
        self.formatDescription = description
    }

    static func formatDescription(sampleRate: Int) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    // MARK: - SoftwareAudioProducing

    func decode(packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return [] }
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
        let burst: IEC61937Packer.Burst?
        do {
            burst = try packer.pack(UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
        } catch {
            if !loggedPackError {
                loggedPackError = true
                EngineLog.emit("[Passthrough] \(codec) frame not packed (\(error)), dropped", category: .swPlayback)
            }
            packer.reset()
            burstStart = nil
            nextSeconds = nil
            return []
        }
        guard let burst, let start = burstStart else { return [] }
        burstStart = nil
        // Stamped in output frames, each burst exactly where the last one ended. Stamps rounded from the
        // container's clock land a frame early or late now and then, and the renderer closes such a gap
        // by stretching the audio, which no receiver can parse as a burst any more. Only a real jump
        // (a cut in the stream, over 5 ms) re-anchors.
        let rate = Int64(outputSampleRate)
        let measured = Int64((start * Double(rate)).rounded())
        let frame: Int64
        if let expected = nextFrame, abs(measured - expected) <= rate / 200 {
            frame = expected
        } else {
            frame = measured
        }
        nextFrame = frame + Int64(burst.frames)
        nextSeconds = Double(frame + Int64(burst.frames)) / Double(rate)
        let buffer = burst.bytes.withUnsafeBytes { bytes in
            AudioSampleBuffers.make(
                bytes: bytes, time: CMTime(value: frame, timescale: CMTimeScale(outputSampleRate)),
                formatDescription: formatDescription, sampleCount: burst.frames, compressedPacket: false)
        }
        return buffer.map { [$0] } ?? []
    }

    func flush() {
        lock.lock()
        packer.reset()
        burstStart = nil
        nextSeconds = nil
        nextFrame = nil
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
