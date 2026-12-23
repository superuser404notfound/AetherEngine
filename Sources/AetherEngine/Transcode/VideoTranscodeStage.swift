import Foundation
import CoreMedia
import CoreVideo
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// The transcode route's place in a segment producer: between the demuxer and the pump, like the
/// field pair joiner. Video packets go in as the source's codec and come out as the hardware
/// encoder's, in presentation order with `dts == pts`; every other packet passes through, held back
/// until the video that belongs before it has come out of the encoder, so the pump still reads one
/// stream in timestamp order.
///
/// Any frame can be a keyframe here, so the stage places them itself: the first frame at or after the
/// producer's start, and the first frame that reaches each plan boundary. It decides that with a copy
/// of the producer's own cutter fed the timestamps the producer will see, which is what makes each
/// keyframe open exactly the segment the playlist advertises.
///
/// Pump thread only; `Sendable` so the decoder's frame handler, which runs inside `decode` on that
/// thread, may capture it.
final class VideoTranscodeStage: @unchecked Sendable {

    /// Non-video packets held this long past the newest video out of the encoder are released anyway:
    /// a source whose video stops for a stretch must not hold its audio back with it.
    static let heldPacketSpanMicros: Int64 = 5_000_000
    static let heldPacketLimit = 2048

    private let transcoder: VideoTranscoder
    private let decoder = SoftwareVideoDecoder()
    private let videoStreamIndex: Int32
    private let timeBase: AVRational
    private let timeBaseForStream: (Int32) -> AVRational?
    private let isCancelled: () -> Bool
    private let desiredFirstTfdtPts: Int64
    private let planAnchorPts: Int64
    private let fallbackDurationTicks: Int64
    private let initialCutter: VODSegmentCutter
    private let restartTargetPts: Int64

    private var cutter: VODSegmentCutter
    private var run: UInt64
    private var shiftTicks: Int64?
    private var lastFrameTicks = Int64.min
    private var lastFrameDeltaTicks: Int64 = 0
    private var encodeError: Error?

    private var encoded: [VideoTranscoder.EncodedFrame] = []
    private var encodedHead = 0
    private var held: [UnsafeMutablePointer<AVPacket>] = []
    private var heldHead = 0
    private var lastVideoOutMicros = Int64.min
    private var sourceEnded = false
    private var drained = false

    private var framesIn = 0
    private var keyframesForced = 0
    private let startedAt = DispatchTime.now().uptimeNanoseconds

    init(transcoder: VideoTranscoder,
         stream: UnsafeMutablePointer<AVStream>,
         videoStreamIndex: Int32,
         timeBase: AVRational,
         cutter: VODSegmentCutter,
         desiredFirstTfdtPts: Int64,
         planAnchorPts: Int64,
         restartTargetPts: Int64,
         fallbackDurationTicks: Int64,
         timeBaseForStream: @escaping (Int32) -> AVRational?,
         isCancelled: @escaping () -> Bool) throws {
        self.transcoder = transcoder
        self.videoStreamIndex = videoStreamIndex
        self.timeBase = timeBase
        self.initialCutter = cutter
        self.cutter = cutter
        self.desiredFirstTfdtPts = desiredFirstTfdtPts
        self.planAnchorPts = planAnchorPts
        self.restartTargetPts = restartTargetPts
        self.fallbackDurationTicks = max(1, fallbackDurationTicks)
        self.timeBaseForStream = timeBaseForStream
        self.isCancelled = isCancelled
        self.run = transcoder.beginRun()
        // The host's mode and field rate (AE#1217 review); inverse telecine stays off, since the
        // encoder's rate and the segment grid are not built for a decimated cadence.
        decoder.deinterlaceConfig = DeinterlaceConfig(
            mode: transcoder.deinterlace.mode, fieldRate: transcoder.deinterlace.fieldRate,
            decomb: transcoder.deinterlace.decomb, sourceFrameRate: .init(stream: stream))
        decoder.assumedX264Build = transcoder.sourceX264Build
        // The frame handler runs inside `decode`, on this thread; `unowned` because the decoder is ours.
        try decoder.open(stream: stream) { [unowned self] pixelBuffer, pts, _ in
            self.receive(pixelBuffer, pts: pts)
        }
        armSkip()
    }

    deinit { close() }

    /// The next packet for the pump, or nil at the end of the source.
    func next(_ read: () throws -> UnsafeMutablePointer<AVPacket>?) throws -> UnsafeMutablePointer<AVPacket>? {
        while true {
            encoded.append(contentsOf: try transcoder.takeOutput(run: run))
            if let packet = popReady() { return packet }
            if let encodeError { throw encodeError }
            if sourceEnded {
                if !drained {
                    drained = true
                    decoder.drainForEndOfStream()
                    transcoder.completeFrames()
                    logTotals()
                    continue
                }
                return nil
            }
            guard let packet = try read() else {
                sourceEnded = true
                continue
            }
            if packet.pointee.stream_index == videoStreamIndex {
                framesIn += 1
                decoder.decode(packet: packet, epoch: nil)
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                av_packet_free(&owned)
            } else {
                held.append(packet)
            }
        }
    }

    /// The producer moved the demuxer under the stage (a gate re-aim): everything in flight belongs
    /// to the abandoned position.
    func reset() {
        decoder.flush()
        run = transcoder.beginRun()
        encoded.removeAll(keepingCapacity: true)
        encodedHead = 0
        freeHeld()
        cutter = initialCutter
        shiftTicks = nil
        lastFrameTicks = Int64.min
        lastFrameDeltaTicks = 0
        lastVideoOutMicros = Int64.min
        sourceEnded = false
        drained = false
        armSkip()
    }

    func close() {
        decoder.close()
        freeHeld()
        encoded.removeAll()
        encodedHead = 0
    }

    // MARK: - Decoded frames in

    /// Frames below the producer's start are decoded for reference and dropped, so the first frame
    /// encoded is the first one the segment shows.
    private func armSkip() {
        decoder.skipUntilPTS = restartTargetPts == Int64.min
            ? nil : SourceTimestampBounds.cmTime(ticks: restartTargetPts, timeBase: timeBase)
    }

    private func receive(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard encodeError == nil, let ticks = sourceTicks(pts) else { return }
        // The deinterlacer stamps fields on a time base twice as fine as the stream's; rounded back,
        // two of them may share a tick, and the muxer needs every sample later than the one before.
        let frameTicks = lastFrameTicks != Int64.min && ticks <= lastFrameTicks ? lastFrameTicks &+ 1 : ticks
        if lastFrameTicks != Int64.min { lastFrameDeltaTicks = frameTicks &- lastFrameTicks }
        lastFrameTicks = frameTicks

        let opensSegment: Bool
        if let shiftTicks {
            let itemTicks = frameTicks &- shiftTicks
            opensSegment = cutter.peekIndex(pts: itemTicks, isKeyframe: true) != cutter.current
            if opensSegment { _ = cutter.index(pts: itemTicks, isKeyframe: true) }
        } else {
            // The producer pins its first frame the same way and shifts every later one by the
            // difference, so the two cutters read identical timestamps from here on.
            let pinned = HLSSegmentProducer.pinnedFirstTfdtPts(
                actualFirstDts: frameTicks, desiredTfdtPts: desiredFirstTfdtPts, planAnchorPts: planAnchorPts)
            shiftTicks = SourceTimestampBounds.difference(frameTicks, pinned)
            _ = cutter.index(pts: pinned, isKeyframe: true)
            opensSegment = true
        }
        if opensSegment { keyframesForced += 1 }
        do {
            try transcoder.encode(
                pixelBuffer, ptsTicks: frameTicks,
                durationTicks: lastFrameDeltaTicks > 0 ? lastFrameDeltaTicks : fallbackDurationTicks,
                timeBase: timeBase, forceKeyframe: opensSegment, run: run, isCancelled: isCancelled)
        } catch {
            encodeError = error
        }
    }

    private func sourceTicks(_ time: CMTime) -> Int64? {
        guard time.isValid, timeBase.num > 0, timeBase.den > 0 else { return nil }
        let scaled = CMTimeConvertScale(time, timescale: timeBase.den, method: .roundHalfAwayFromZero)
        guard scaled.isValid else { return nil }
        return scaled.value / Int64(timeBase.num)
    }

    // MARK: - Packets out

    private func popReady() -> UnsafeMutablePointer<AVPacket>? {
        let nextHeld = heldHead < held.count ? held[heldHead] : nil
        if encodedHead < encoded.count {
            let frame = encoded[encodedHead]
            let videoMicros = micros(frame.ptsTicks, timeBase)
            if let nextHeld, let heldMicros = micros(of: nextHeld), heldMicros >= videoMicros {
                // The video comes first.
            } else if nextHeld != nil {
                return popHeld()
            }
            encodedHead += 1
            if encodedHead == encoded.count {
                encoded.removeAll(keepingCapacity: true)
                encodedHead = 0
            }
            lastVideoOutMicros = videoMicros
            guard let packet = makePacket(frame) else {
                encodeError = VideoTranscoderError.encodeFailed(status: -1)
                return nil
            }
            return packet
        }
        guard let nextHeld else { return nil }
        // No video ready. A held packet leaves once the video has passed it, at the end of the source
        // (the encoder is drained by then), or when too much has piled up behind a video gap.
        guard let heldMicros = micros(of: nextHeld) else { return popHeld() }
        if drained || heldMicros <= lastVideoOutMicros { return popHeld() }
        let heldCount = held.count - heldHead
        if heldCount > Self.heldPacketLimit { return popHeld() }
        if let newest = held.last, let newestMicros = micros(of: newest),
           newestMicros &- heldMicros > Self.heldPacketSpanMicros, !transcoder.hasFramesInFlight {
            return popHeld()
        }
        return nil
    }

    private func popHeld() -> UnsafeMutablePointer<AVPacket>? {
        guard heldHead < held.count else { return nil }
        let packet = held[heldHead]
        heldHead += 1
        if heldHead == held.count {
            held.removeAll(keepingCapacity: true)
            heldHead = 0
        }
        return packet
    }

    private func freeHeld() {
        for index in heldHead..<held.count {
            var packet: UnsafeMutablePointer<AVPacket>? = held[index]
            av_packet_free(&packet)
        }
        held.removeAll(keepingCapacity: true)
        heldHead = 0
    }

    private func micros(_ ticks: Int64, _ tb: AVRational) -> Int64 {
        av_rescale_q(ticks, tb, AVRational(num: 1, den: AV_TIME_BASE))
    }

    /// A packet's place in the stream, nil when it carries no timestamp or its stream no time base.
    private func micros(of packet: UnsafeMutablePointer<AVPacket>) -> Int64? {
        let stamp = packet.pointee.dts != Int64.min ? packet.pointee.dts : packet.pointee.pts
        guard stamp != Int64.min, let tb = timeBaseForStream(packet.pointee.stream_index),
              tb.num > 0, tb.den > 0 else { return nil }
        return micros(stamp, tb)
    }

    private func makePacket(_ frame: VideoTranscoder.EncodedFrame) -> UnsafeMutablePointer<AVPacket>? {
        guard let packet = av_packet_alloc() else { return nil }
        guard av_new_packet(packet, Int32(frame.data.count)) >= 0, let data = packet.pointee.data else {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&owned)
            return nil
        }
        frame.data.withUnsafeBufferPointer { data.update(from: $0.baseAddress!, count: frame.data.count) }
        packet.pointee.stream_index = videoStreamIndex
        packet.pointee.pts = frame.ptsTicks
        packet.pointee.dts = frame.ptsTicks
        packet.pointee.duration = frame.durationTicks
        packet.pointee.pos = -1
        if frame.isKeyframe { packet.pointee.flags |= AV_PKT_FLAG_KEY }
        return packet
    }

    private func logTotals() {
        let seconds = Double(DispatchTime.now().uptimeNanoseconds &- startedAt) / 1e9
        let totals = transcoder.totals
        EngineLog.emit(
            "[Transcode] producer run ended: \(framesIn) packets in, \(keyframesForced) keyframes placed, "
            + "encoder totals \(totals.frames) frames / \(totals.bytes / 1024) KiB, "
            + "\(String(format: "%.1f", seconds)) s on this producer",
            category: .session)
    }
}
