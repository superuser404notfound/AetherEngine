import Foundation
import CoreMedia
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// E-AC-3 JOC on the AVPlayer route while audio shaping runs (AE#923): the stream cannot be stream-copied
/// then, since AVPlayer would decode it and nothing could shape it, and the channel bridge plays only its
/// 5.1 core. So the system's Atmos decoder renders the objects into the session's speaker bed, the bed is
/// shaped at its full width, and it goes into the HLS segments as 24-bit PCM, the form a rendered TrueHD
/// bed takes (`ipcm`), with the Atmos output activator beside it.
///
/// The decode, its timing and the shaping are `SoftwareEAC3AtmosDecoder`'s, the software host's route for
/// the same stream: this bridge only turns its sample buffers into packets on a 48 kHz time base. VOD only.
final class EAC3JOCBedBridge: AudioTranscodingBridge, @unchecked Sendable {

    static let sampleRate = Int32(SoftwareEAC3AtmosDecoder.sampleRate)

    let layout: SpatialSpeakerLayout
    private(set) var encoderCodecpar: UnsafeMutablePointer<AVCodecParameters>?
    let encoderTimeBase = AVRational(num: 1, den: EAC3JOCBedBridge.sampleRate)
    var soundSampleEntryOverride: Data? { nil }
    var servedChannelCount: Int? { nil }
    let peakOutputBitRate: Int64
    let hlsCodecs = AudioBridge.pcmHLSCodecs
    let shapesBed: Bool

    private let decoder: SoftwareEAC3AtmosDecoder
    private let lock = NSLock()
    private var stats = AudioBridge.FeedStats()
    private(set) var outputBytesLifetime: Int64 = 0
    /// Where the last packet ended, on the 48 kHz time base; nil after a restart.
    private var nextPTS: Int64?

    init(stream: UnsafeMutablePointer<AVStream>, entry: SoftwareEAC3Passthrough.Entry,
         layout: SpatialSpeakerLayout, shaping: AudioShaping?) throws {
        decoder = try SoftwareEAC3AtmosDecoder(stream: stream, entry: entry, layout: layout, shaping: shaping)
        guard let cp = PCMBedPacker.makeCodecpar(layout: layout, sampleRate: Int(Self.sampleRate)) else {
            decoder.close()
            throw SoftwareEAC3AtmosDecoder.OpenError.bedFormat
        }
        self.layout = layout
        encoderCodecpar = cp
        shapesBed = decoder.shapesBed
        peakOutputBitRate = Int64(layout.channelCount * PCMBedPacker.bytesPerSample * 8) * Int64(Self.sampleRate)
    }

    deinit {
        if encoderCodecpar != nil { avcodec_parameters_free(&encoderCodecpar) }
    }

    func feed(packet: UnsafePointer<AVPacket>) throws -> [UnsafeMutablePointer<AVPacket>] {
        lock.lock()
        defer { lock.unlock() }
        stats.packetsFed += 1
        stats.packetsFedSinceLastEnqueue += 1
        return packets(from: decoder.decode(packet: UnsafeMutablePointer(mutating: packet)))
    }

    /// Synchronous: every fed packet's audio is already out.
    func settle() -> [UnsafeMutablePointer<AVPacket>] { [] }

    func flush() -> [UnsafeMutablePointer<AVPacket>] {
        lock.withLock { packets(from: decoder.endOfStream()) }
    }

    func startSegment() {
        lock.withLock { nextPTS = nil }
        decoder.flush()
    }

    /// Live only, and this bridge is VOD only. A jump in the source re-anchors inside the decoder.
    func noteTimelineJump(deltaSeconds: Double) {}
    func setFillsSourceGaps(_ on: Bool) {}
    func takeFilledGaps() -> [AudioBridge.FilledGap] { [] }

    func close() { decoder.close() }

    var feedStats: AudioBridge.FeedStats { lock.withLock { stats } }
    var liveBytes: AudioBridge.LiveBytes {
        AudioBridge.LiveBytes(fifoSamples: 0, fifoBytes: 0, swrDelaySamples: 0, swrDelayBytes: 0)
    }
    var fifoSampleCount: Int { 0 }
    var objectAudioActivity: ObjectAudioActivity? { nil }

    /// The decoder's PCM sample buffers as packets on the 48 kHz time base. Caller holds `lock`.
    private func packets(from buffers: [CMSampleBuffer]) -> [UnsafeMutablePointer<AVPacket>] {
        var out: [UnsafeMutablePointer<AVPacket>] = []
        for buffer in buffers {
            let frames = CMSampleBufferGetNumSamples(buffer)
            guard frames > 0, let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length > 0, let packet = trackedPacketAlloc() else { continue }
            guard av_new_packet(packet, Int32(length)) >= 0,
                  CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length,
                                             destination: packet.pointee.data) == kCMBlockBufferNoErr else {
                var p: UnsafeMutablePointer<AVPacket>? = packet
                trackedPacketFree(&p)
                continue
            }
            let seconds = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            let stamped = Int64((seconds * Double(Self.sampleRate)).rounded())
            // A buffer's time comes back from CMTime a frame off now and then; within a couple of frames
            // of where the last one ended it is that, so the packets stay back to back. A real jump
            // (a re-anchor in the decoder) moves further and is kept.
            let pts = nextPTS.map { abs(stamped - $0) <= 2 ? $0 : stamped } ?? stamped
            nextPTS = pts + Int64(frames)
            packet.pointee.pts = pts
            packet.pointee.dts = pts
            packet.pointee.duration = Int64(frames)
            packet.pointee.flags |= AV_PKT_FLAG_KEY
            stats.framesDecoded += 1
            stats.samplesEnqueued += Int64(frames)
            stats.packetsFedSinceLastEnqueue = 0
            stats.packetsEmitted += 1
            outputBytesLifetime += Int64(length)
            out.append(packet)
        }
        return out
    }
}
