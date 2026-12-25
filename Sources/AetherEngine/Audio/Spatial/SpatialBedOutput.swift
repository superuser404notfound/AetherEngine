import Foundation
import CoreMedia
import AudioToolbox
#if os(iOS) || os(tvOS) || os(visionOS)
import AVFoundation
#elseif os(macOS)
import CoreAudio
#endif
import AetherLibavcodec
import AetherLibavutil

/// The form a rendered object-audio bed is handed to the system in.
///
/// Measured 2026-10-28 on an Apple TV 4K (tvOS 27) into a Sonos with Continuous Audio Connection off,
/// with one noise burst per channel: 12 and 16 channels of linear PCM in the `Atmos_7_1_4` /
/// `Atmos_9_1_6` layouts reached the receiver as Dolby Atmos with every channel on its own speaker,
/// over HLS fMP4 (`ipcm`) through AVPlayer and through a sample-buffer renderer with
/// `AtmosOutputActivator` beside it. On an iPhone with AirPods and spatial audio the same streams
/// played with every channel in place, and on a MacBook Air (macOS 27) both through its own speakers
/// and AirPods. Over AirPlay to that Sonos neither PCM nor APAC arrived as more than stereo; APAC to a
/// HomePod pair has played as Atmos (#834), PCM there is unmeasured.
enum SpatialBedFormat: String, Sendable, Equatable {
    /// Apple Positional Audio, lossy, a few Mbit/s.
    case apac
    /// 24-bit linear PCM, the rendered bed bit for bit: 1.15 Mbit/s per channel.
    case lpcm

    /// The form `ObjectAudioRendering.render` takes: PCM unless the current route plays over AirPlay
    /// (an AirPlay port in the session's route, or on macOS an AirPlay default output device).
    /// visionOS follows iOS without a measurement of its own: same session, same AirPods.
    ///
    /// A call to the audio server that can take seconds: off the main actor only. On it, use `resolve`.
    static func forCurrentRoute() -> SpatialBedFormat {
        #if os(iOS) || os(tvOS) || os(visionOS)
        let ports = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        return forRoute(portTypes: ports.map(\.rawValue))
        #elseif os(macOS)
        return defaultOutputIsAirPlay() ? .apac : .lpcm
        #else
        return .apac
        #endif
    }

    /// What `decide` says for the route as it is now. The route is read on
    /// `AudioRouteDescription.decisionQueue`, and only when the two formats lead to different answers
    /// (AE#1287). `decide` runs before the suspension, so it may read a stream the caller has to check again
    /// afterwards.
    static func resolve<T: Equatable>(
        isolation: isolated (any Actor)? = #isolation,
        read: @escaping @Sendable () -> SpatialBedFormat = { forCurrentRoute() },
        _ decide: (SpatialBedFormat) -> T
    ) async -> T {
        let pcm = decide(.lpcm)
        let apac = decide(.apac)
        guard pcm != apac else { return pcm }
        return await AudioRouteDescription.readOffMain(read) == .lpcm ? pcm : apac
    }

    #if os(macOS)
    /// Whether the system's default output device is an AirPlay device, by its CoreAudio transport type.
    /// Unknown counts as not AirPlay: a device the HAL cannot describe is local.
    static func defaultOutputIsAirPlay() -> Bool {
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return false }
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeAirPlay
    }
    #endif

    /// Pure half of `forCurrentRoute`, for the tests.
    static func forRoute(portTypes: [String]) -> SpatialBedFormat {
        portTypes.contains(airPlayPortType) ? .apac : .lpcm
    }

    /// `AVAudioSession.Port.airPlay.rawValue`, spelled out so the rule compiles on every platform.
    static let airPlayPortType = "AirPlay"
}

/// Planar float planes, one per bed channel, that grow on demand. Owned by one side at a time: the
/// bridge between `acquire` and `submit`, the sink until it hands the buffer back.
final class SpatialBedBuffer: @unchecked Sendable {
    private(set) var planes: [UnsafeMutablePointer<Float>]
    private(set) var capacity: Int

    init(channels: Int, capacity: Int) {
        self.capacity = capacity
        planes = (0..<channels).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: capacity) }
    }

    deinit { planes.forEach { $0.deallocate() } }

    /// Room for `frames`, keeping the first `keeping` frames of every plane.
    func ensureCapacity(_ frames: Int, keeping: Int) {
        guard frames > capacity else { return }
        let grown = max(frames, capacity * 2)
        for c in planes.indices {
            let plane = UnsafeMutablePointer<Float>.allocate(capacity: grown)
            plane.update(from: planes[c], count: keeping)
            planes[c].deallocate()
            planes[c] = plane
        }
        capacity = grown
    }
}

/// One packet of the delivered bed, stamped on the output time base (48 kHz frames).
struct SpatialBedPacket {
    let data: Data
    let isSync: Bool
    let pts: Int64
    let frames: Int
}

/// Where `SpatialAudioBridge` hands its rendered bed: the APAC encoder or the PCM packer. The bridge
/// renders into a buffer, submits it with its position and gets the next one back; packets come back
/// through `collect` and the drains.
protocol SpatialBedSink: AnyObject {
    /// Frames a decoder primes with before the first content frame, which the stamping already counts.
    var leadingFrames: Int { get }
    func takeInitialBuffer() -> SpatialBedBuffer
    func submit(_ buffer: SpatialBedBuffer, frames: Int, position: Int64) -> SpatialBedBuffer
    func restart()
    func shift(by frames: Int64)
    func finish() -> (packets: [SpatialBedPacket], errors: [Error])
    func reset()
    func collect() -> (packets: [SpatialBedPacket], errors: [Error])
    func settle() -> (packets: [SpatialBedPacket], errors: [Error])
    func close()
}

/// The bed as interleaved signed 24-bit little-endian PCM, in the bed's own channel order (CoreAudio's
/// for `SpatialSpeakerLayout.channelLayoutTag`), which is what movenc writes as `ipcm` and a sample
/// buffer carries as `lpcm`.
///
/// Packing is a copy and a scale, a fraction of what the render costs, so it runs on the caller's
/// thread and every submit's packets are ready at once. Packets are `framesPerPacket` long, the last
/// one of a submit shorter, each stamped on its own first frame: PCM has no priming and no inter-packet
/// state, so a restart or shift only moves the stamps of what follows.
final class PCMBedPacker: SpatialBedSink, @unchecked Sendable {
    static let framesPerPacket = 1024
    static let bytesPerSample = 3

    let channels: Int
    var leadingFrames: Int { 0 }

    private var buffer: SpatialBedBuffer
    private var ready: [SpatialBedPacket] = []

    init(channels: Int, bufferFrames: Int) {
        self.channels = channels
        buffer = SpatialBedBuffer(channels: channels, capacity: bufferFrames)
    }

    func takeInitialBuffer() -> SpatialBedBuffer { buffer }

    func submit(_ buffer: SpatialBedBuffer, frames: Int, position: Int64) -> SpatialBedBuffer {
        var offset = 0
        while offset < frames {
            let n = min(Self.framesPerPacket, frames - offset)
            ready.append(SpatialBedPacket(
                data: Self.interleave(buffer.planes, from: offset, frames: n),
                isSync: true, pts: position + Int64(offset), frames: n))
            offset += n
        }
        return buffer
    }

    func restart() {}
    func shift(by frames: Int64) {}
    func reset() { ready.removeAll() }
    func close() {}
    func finish() -> (packets: [SpatialBedPacket], errors: [Error]) { collect() }
    func settle() -> (packets: [SpatialBedPacket], errors: [Error]) { collect() }

    func collect() -> (packets: [SpatialBedPacket], errors: [Error]) {
        let out = ready
        ready.removeAll(keepingCapacity: true)
        return (out, [])
    }

    /// `frames` frames from `offset` of every plane, interleaved, rounded to 24 bits and clamped to
    /// full scale (the bridge's limiter keeps the bed under it; a stray sample must not wrap).
    static func interleave(_ planes: [UnsafeMutablePointer<Float>], from offset: Int, frames: Int) -> Data {
        let channels = planes.count
        var data = Data(count: frames * channels * bytesPerSample)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self).baseAddress!
            var i = 0
            for f in 0..<frames {
                for c in 0..<channels {
                    let scaled = (planes[c][offset + f] * 8_388_608).rounded()
                    let v = Int32(max(-8_388_608, min(8_388_607, scaled)))
                    out[i] = UInt8(truncatingIfNeeded: v)
                    out[i + 1] = UInt8(truncatingIfNeeded: v >> 8)
                    out[i + 2] = UInt8(truncatingIfNeeded: v >> 16)
                    i += 3
                }
            }
        }
        return data
    }

    /// The packets' format for a sample-buffer renderer: packed signed 24-bit PCM in the bed's layout.
    static func formatDescription(layout: SpatialSpeakerLayout, sampleRate: Int) -> CMAudioFormatDescription? {
        formatDescription(channels: layout.channelCount, tag: layout.channelLayoutTag, sampleRate: sampleRate)
    }

    /// The same for a binaural bed's two channels.
    static func stereoFormatDescription(sampleRate: Int) -> CMAudioFormatDescription? {
        formatDescription(channels: 2, tag: kAudioChannelLayoutTag_Stereo, sampleRate: sampleRate)
    }

    private static func formatDescription(channels count: Int, tag: AudioChannelLayoutTag,
                                          sampleRate: Int) -> CMAudioFormatDescription? {
        let channels = UInt32(count)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * UInt32(bytesPerSample), mFramesPerPacket: 1,
            mBytesPerFrame: channels * UInt32(bytesPerSample), mChannelsPerFrame: channels,
            mBitsPerChannel: UInt32(bytesPerSample * 8), mReserved: 0)
        var acl = AudioChannelLayout()
        acl.mChannelLayoutTag = tag
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &acl,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    /// Codec parameters movenc writes the bed from: `pcm_s24le` with a custom channel layout in the
    /// bed's order. movenc turns that into a `chnl` box AVFoundation reads back as exactly
    /// `Atmos_7_1_4` / `Atmos_9_1_6` (measured on macOS 27 with FFmpeg 8.1), wides and top-middles
    /// included, so no reordering happens anywhere.
    static func makeCodecpar(layout: SpatialSpeakerLayout, sampleRate: Int) -> UnsafeMutablePointer<AVCodecParameters>? {
        makeCodecpar(speakers: layout.speakers, sampleRate: sampleRate)
    }

    /// `speakers` in sample order; `[.left, .right]` for a binaural bed.
    static func makeCodecpar(speakers: [SpatialSpeaker], sampleRate: Int) -> UnsafeMutablePointer<AVCodecParameters>? {
        let channelCount = speakers.count
        guard let cp = avcodec_parameters_alloc() else { return nil }
        cp.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        cp.pointee.codec_id = AV_CODEC_ID_PCM_S24LE
        cp.pointee.sample_rate = Int32(sampleRate)
        cp.pointee.frame_size = Int32(framesPerPacket)
        cp.pointee.bits_per_raw_sample = 24
        cp.pointee.bits_per_coded_sample = 24
        cp.pointee.block_align = Int32(channelCount * bytesPerSample)
        cp.pointee.bit_rate = Int64(channelCount * bytesPerSample * 8 * sampleRate)
        if speakers == [.left, .right] {
            // Plain stereo, the layout the bridge's own PCM writes for two channels.
            av_channel_layout_default(&cp.pointee.ch_layout, 2)
            return cp
        }
        guard av_channel_layout_custom_init(&cp.pointee.ch_layout, Int32(channelCount)) >= 0 else {
            var p: UnsafeMutablePointer<AVCodecParameters>? = cp
            avcodec_parameters_free(&p)
            return nil
        }
        for (i, speaker) in speakers.enumerated() {
            cp.pointee.ch_layout.u.map[i].id = speaker.avChannel
        }
        return cp
    }
}

extension SpatialSpeaker {
    /// libavutil's channel for this position, in the sense its `chnl` writer maps to ISO 23001-8 and
    /// AVFoundation maps on to the CoreAudio label `channelLabel` names.
    var avChannel: AVChannel {
        switch self {
        case .left: return AV_CHAN_FRONT_LEFT
        case .right: return AV_CHAN_FRONT_RIGHT
        case .center: return AV_CHAN_FRONT_CENTER
        case .lfe: return AV_CHAN_LOW_FREQUENCY
        case .surroundLeft, .sideLeft: return AV_CHAN_SIDE_LEFT
        case .surroundRight, .sideRight: return AV_CHAN_SIDE_RIGHT
        case .rearLeft: return AV_CHAN_BACK_LEFT
        case .rearRight: return AV_CHAN_BACK_RIGHT
        case .wideLeft: return AV_CHAN_WIDE_LEFT
        case .wideRight: return AV_CHAN_WIDE_RIGHT
        case .topFrontLeft: return AV_CHAN_TOP_FRONT_LEFT
        case .topFrontRight: return AV_CHAN_TOP_FRONT_RIGHT
        case .topMiddleLeft: return AV_CHAN_TOP_SIDE_LEFT
        case .topMiddleRight: return AV_CHAN_TOP_SIDE_RIGHT
        case .topRearLeft: return AV_CHAN_TOP_BACK_LEFT
        case .topRearRight: return AV_CHAN_TOP_BACK_RIGHT
        }
    }
}

/// The rendered bed as binaural stereo for headphones (`AudioShaping.binaural`): the bridge renders
/// into a buffer of the bed's own width as always, and on `submit` every bed channel, heights
/// included, goes through `BinauralRenderer` as a virtual speaker. What reaches the packer is two
/// channels of 24-bit PCM, which any output plays, and which no output treats as Atmos.
///
/// Its own `PeakLimiter` sits after the render: the bridge's keeps the bed under full scale, but
/// twelve channels summed onto two ears can still pass it.
final class BinauralBedSink: SpatialBedSink, @unchecked Sendable {
    let bedChannels: Int
    var leadingFrames: Int { 0 }

    private let renderer: BinauralRenderer
    private let packer: PCMBedPacker
    private let bed: SpatialBedBuffer
    private let stereo: SpatialBedBuffer
    private var interleaved: [Float] = []
    private var limiter: PeakLimiter

    /// nil when the spatial mixer is missing or refuses the bed.
    init?(layout: SpatialSpeakerLayout, sampleRate: Int, bufferFrames: Int) {
        guard let renderer = BinauralRenderer(labels: layout.speakers.map(\.channelLabel),
                                              sampleRate: Int32(sampleRate)) else { return nil }
        self.renderer = renderer
        bedChannels = layout.channelCount
        packer = PCMBedPacker(channels: 2, bufferFrames: bufferFrames)
        bed = SpatialBedBuffer(channels: layout.channelCount, capacity: bufferFrames)
        stereo = SpatialBedBuffer(channels: 2, capacity: bufferFrames)
        limiter = PeakLimiter(sampleRate: sampleRate)
    }

    func takeInitialBuffer() -> SpatialBedBuffer { bed }

    func submit(_ buffer: SpatialBedBuffer, frames: Int, position: Int64) -> SpatialBedBuffer {
        guard frames > 0 else { return buffer }
        if interleaved.count < frames * 2 { interleaved = [Float](repeating: 0, count: frames * 2) }
        stereo.ensureCapacity(frames, keeping: 0)
        interleaved.withUnsafeMutableBufferPointer { out in
            renderer.render(.planar(buffer.planes.map { UnsafePointer($0) }), frames: frames, into: out.baseAddress!)
            let l = stereo.planes[0], r = stereo.planes[1]
            for f in 0..<frames {
                l[f] = out[2 * f]
                r[f] = out[2 * f + 1]
            }
        }
        limiter.process(stereo.planes, frameCount: frames)
        _ = packer.submit(stereo, frames: frames, position: position)
        return buffer
    }

    func restart() { renderer.reset(); limiter.reset() }
    func shift(by frames: Int64) {}
    func reset() { renderer.reset(); limiter.reset(); packer.reset() }
    func close() {}
    func finish() -> (packets: [SpatialBedPacket], errors: [Error]) { packer.finish() }
    func settle() -> (packets: [SpatialBedPacket], errors: [Error]) { packer.settle() }
    func collect() -> (packets: [SpatialBedPacket], errors: [Error]) { packer.collect() }
}

/// The rendered bed shaped before it reaches the APAC encoder or the PCM packer (`BedShaper`): night
/// mode, a dialogue lift and a loudness target at the bed's full width, so the heights stay. The bridge
/// renders into this sink's buffer as always; on `submit` the bed goes through the shaper, and every
/// output it has ready goes on to the inner sink at the position the shaper stamped it with.
///
/// Before a jump (`restart`, `shift`) and at the end of input the shaper's held frames are pushed out
/// first, at their old positions, so nothing of the old run lands in the new one.
final class ShapedBedSink: SpatialBedSink, @unchecked Sendable {
    private let inner: SpatialBedSink
    private let shaper: BedShaper
    private let channels: Int
    private let bed: SpatialBedBuffer
    private var innerBuffer: SpatialBedBuffer
    private var interleaved: [Float] = []
    var leadingFrames: Int { inner.leadingFrames }

    init(inner: SpatialBedSink, shaper: BedShaper, bufferFrames: Int) {
        self.inner = inner
        self.shaper = shaper
        channels = shaper.channels
        bed = SpatialBedBuffer(channels: shaper.channels, capacity: bufferFrames)
        innerBuffer = inner.takeInitialBuffer()
    }

    func takeInitialBuffer() -> SpatialBedBuffer { bed }

    func submit(_ buffer: SpatialBedBuffer, frames: Int, position: Int64) -> SpatialBedBuffer {
        guard frames > 0 else { return buffer }
        let count = frames * channels
        if interleaved.count < count { interleaved = [Float](repeating: 0, count: count) }
        interleaved.withUnsafeMutableBufferPointer { out in
            for c in 0..<channels {
                let plane = buffer.planes[c]
                var i = c
                for f in 0..<frames {
                    out[i] = plane[f]
                    i += channels
                }
            }
            shaper.process(UnsafePointer(out.baseAddress!), frames: frames, position: position) { samples, n, pts in
                forward(samples, frames: n, position: pts ?? position)
            }
        }
        return buffer
    }

    private func forward(_ samples: UnsafePointer<Float>, frames: Int, position: Int64) {
        guard frames > 0 else { return }
        innerBuffer.ensureCapacity(frames, keeping: 0)
        for c in 0..<channels {
            let plane = innerBuffer.planes[c]
            var i = c
            for f in 0..<frames {
                plane[f] = samples[i]
                i += channels
            }
        }
        innerBuffer = inner.submit(innerBuffer, frames: frames, position: position)
    }

    /// The shaper's held frames out at their own positions, and the shaper ready for new input.
    private func flushShaper() {
        shaper.drain { samples, n, pts in
            if let pts { forward(samples, frames: n, position: pts) }
        }
        shaper.reset()
    }

    func restart() { flushShaper(); inner.restart() }
    func shift(by frames: Int64) { flushShaper(); inner.shift(by: frames) }
    func reset() { shaper.reset(); inner.reset() }
    func close() { inner.close() }
    func finish() -> (packets: [SpatialBedPacket], errors: [Error]) {
        flushShaper()
        return inner.finish()
    }
    func settle() -> (packets: [SpatialBedPacket], errors: [Error]) { inner.settle() }
    func collect() -> (packets: [SpatialBedPacket], errors: [Error]) { inner.collect() }
}
