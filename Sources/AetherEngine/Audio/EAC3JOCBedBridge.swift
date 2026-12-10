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
    private var fillsSourceGaps = false
    private var filledGaps: [AudioBridge.FilledGap] = []
    private var decodedNothingReported = false

    /// AE#641: called once when `silentFeedPacketThreshold` packets in a row produced no audio, so a stream
    /// the system decoder takes but cannot decode surfaces instead of playing the picture over silence.
    var onDecoderProducedNothing: (@Sendable (AudioBridge.FeedStats) -> Void)?
    /// Two seconds of E-AC-3: the converter answers from the first packet.
    static let silentFeedPacketThreshold = 64
    /// The longest gap filled with silence, as on the channel bridge.
    static let maxGapFillSeconds = AudioBridge.maxGapFillSeconds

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
        let out = packets(from: decoder.decode(packet: UnsafeMutablePointer(mutating: packet)))
        if !decodedNothingReported, stats.packetsFedSinceLastEnqueue >= Self.silentFeedPacketThreshold {
            decodedNothingReported = true
            EngineLog.emit("[EAC3JOCBedBridge] ERROR: AE#641 the system decoder has produced nothing: \(stats.summary)",
                           category: .session)
            onDecoderProducedNothing?(stats)
        }
        return out
    }

    /// Synchronous: every fed packet's audio is already out.
    func settle() -> [UnsafeMutablePointer<AVPacket>] { [] }

    func flush() -> [UnsafeMutablePointer<AVPacket>] {
        lock.withLock { packets(from: decoder.endOfStream()) }
    }

    func startSegment() {
        lock.withLock { nextPTS = nil; decodedNothingReported = false }
        decoder.flush()
    }

    /// Live only, and this bridge is VOD only. A jump in the source re-anchors inside the decoder.
    func noteTimelineJump(deltaSeconds: Double) {}

    /// AE#1208: a jump forward in the source, which the decoder re-anchors past, is filled with silence
    /// here, so the packets stay back to back and the producer hears about the stretch.
    func setFillsSourceGaps(_ on: Bool) { lock.withLock { fillsSourceGaps = on } }

    func takeFilledGaps() -> [AudioBridge.FilledGap] {
        lock.withLock {
            let gaps = filledGaps
            filledGaps.removeAll()
            return gaps
        }
    }

    func close() { decoder.close() }

    var feedStats: AudioBridge.FeedStats { lock.withLock { stats } }
    var liveBytes: AudioBridge.LiveBytes {
        AudioBridge.LiveBytes(fifoSamples: 0, fifoBytes: 0, swrDelaySamples: 0, swrDelayBytes: 0)
    }
    var fifoSampleCount: Int { 0 }

    /// Silence from `from` to `to` (48 kHz frames) when gap filling is on and the gap is not longer than the
    /// channel bridge would fill. Caller holds `lock`.
    private func fillGap(from: Int64, to: Int64, into out: inout [UnsafeMutablePointer<AVPacket>]) {
        let gap = to - from
        guard fillsSourceGaps, gap <= Int64(Self.maxGapFillSeconds * Double(Self.sampleRate)) else { return }
        let bytesPerFrame = layout.channelCount * PCMBedPacker.bytesPerSample
        var at = from
        while at < to {
            let n = Int(min(Int64(PCMBedPacker.framesPerPacket), to - at))
            guard let packet = trackedPacketAlloc() else { return }
            guard av_new_packet(packet, Int32(n * bytesPerFrame)) >= 0 else {
                var p: UnsafeMutablePointer<AVPacket>? = packet
                trackedPacketFree(&p)
                return
            }
            packet.pointee.data.update(repeating: 0, count: n * bytesPerFrame)
            packet.pointee.pts = at
            packet.pointee.dts = at
            packet.pointee.duration = Int64(n)
            packet.pointee.flags |= AV_PKT_FLAG_KEY
            outputBytesLifetime += Int64(n * bytesPerFrame)
            stats.packetsEmitted += 1
            out.append(packet)
            at += Int64(n)
        }
        // On the source's timeline: the decoder's stamps sit its lead-in after the packets'.
        let lead = SoftwareEAC3AtmosDecoder.leadingFrameOffset
        filledGaps.append(AudioBridge.FilledGap(from: Double(from - lead) / Double(Self.sampleRate),
                                                to: Double(to - lead) / Double(Self.sampleRate)))
        EngineLog.emit(String(format: "[EAC3JOCBedBridge] AE#1208 filled %.3f s of silence over a gap in the source",
                              Double(gap) / Double(Self.sampleRate)), category: .session)
    }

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
            // The decoder stamps in exact 48 kHz frames.
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
            let pts = time.timescale == Self.sampleRate ? time.value
                : Int64((time.seconds * Double(Self.sampleRate)).rounded())
            if let next = nextPTS, pts > next { fillGap(from: next, to: pts, into: &out) }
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
