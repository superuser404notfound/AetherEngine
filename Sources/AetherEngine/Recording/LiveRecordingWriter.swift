import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Stream-copies live source packets into an MPEG-TS file (AE#560).
///
/// MPEG-TS rather than fragmented MP4 because the stated requirement is that a file cut short by a
/// crash or a kill is still playable: TS is a continuous run of 188 byte packets with periodic
/// PAT/PMT, so a truncated file plays up to the truncation with no repair. It also carries the
/// source codecs without a mapping step.
///
/// The writer never decodes and never encodes. Packets arrive already demuxed, from a tap that sits
/// before the audio bridge, so the file keeps the source's own video and audio codecs even while
/// playback is listening to a bridged FLAC rendition.
/// What a recording from the past replays (AE#1257). It is a cursor over the lookback ring, plus how to get
/// the packets the ring took in meanwhile.
///
/// `chase(after, caughtUp)` answers a cursor over everything appended after sequence `after`, or
/// calls `caughtUp` and answers nil when there is nothing newer. The tap runs both under its own lock,
/// so the packet after the last replayed one is always either in the next cursor or handed to the
/// writer live once `caughtUp` has run. Without `chase`, live packets queue behind the replay.
struct RecordingReplay: @unchecked Sendable {
    let cursor: RecordingLookbackCursor
    var chase: (@Sendable (_ after: UInt64, _ caughtUp: () -> Void) -> RecordingLookbackCursor?)?
}

final class LiveRecordingWriter: LiveRecordingSink, @unchecked Sendable {

    /// source stream index -> output stream index plus the two time bases the rescale needs.
    private struct StreamMapping {
        let out: Int32
        let inTb: AVRational
        var outTb: AVRational
    }

    private let ctxLock = NSLock()
    private var ctx: UnsafeMutablePointer<AVFormatContext>?
    private var mapping: [Int32: StreamMapping] = [:]
    private var _bytesWritten: Int64 = 0
    private var closed = false
    private var sawFirstKeyframe = false
    /// The source stream index the arming keyframe must come from, or nil for an audio-only source.
    private var videoSourceStreamIndex: Int32?
    private var reportedFailure = false
    private var teardownScheduled = false
    /// The failure a scheduled teardown is ending the recording with, kept so whoever else ends the
    /// recording meanwhile (a stop, a zap) can report it instead of calling the file cleanly ended.
    private var pendingFailure: RecordingFailure?
    /// Entered when a teardown is scheduled, left when it has run: `finish(reason:)` joins it.
    private let teardownGroup = DispatchGroup()

    private var queue: LiveRecordingQueue!

    /// SUB-202: the mpegts muxer is not AVFMT_TS_NONSTRICT, so a packet whose dts does not rise
    /// past the stream's last one returns EINVAL. Touched only by `write`, which runs on the drain
    /// queue, so it needs no lock.
    private var lastOutDts: [Int32: Int64] = [:]
    private var repairedDtsCount = 0
    private var droppedPacketCount = 0
    private var consecutiveRejections = 0
    /// A run of rejected packets this long is a broken muxer, not a bad timestamp.
    private static let maxConsecutiveRejections = 64

    /// AE#1257: set by `finish`, read by the replay between packets, so a stop does not wait for a
    /// long lookback to be copied first.
    private var stopReplay = false
    /// A stop cut the replay short, so the live packets queued behind it would follow a hole. They
    /// are dropped instead, and the file ends where the replay stopped.
    private var replayCutShort = false
    /// The replay is still running (`isReplaying`).
    private var replayRunning = false
    /// Live packets are dropped at `accept` because the replay takes them from the ring. Queued
    /// instead, a long replay filled the bounded queue and ended the recording (review finding 1).
    private var liveComesFromRing = false
    private var loggedReplayHole = false
    /// The last ring sequence number the replay wrote before it caught up. A live packet at or below
    /// it is already in the file. Without this, a packet appended before the catch-up but handed to
    /// `accept` after it was written twice (code review).
    private var caughtUpAfterSeq: UInt64?
    private var _lookbackSpanSeconds: Double = 0
    private var replayFirstVideoPts: Int64?
    private var replayLastVideoEnd: Int64?

    private let url: URL
    private let onFailure: @Sendable (RecordingFailure) -> Void

    var bytesWritten: Int64 { ctxLock.lock(); defer { ctxLock.unlock() }; return _bytesWritten }
    var isClosed: Bool { ctxLock.lock(); defer { ctxLock.unlock() }; return closed }

    #if DEBUG
    /// Test-only: runs on the drain queue before each write, so a test can hold the drain and make a
    /// teardown take as long as a slow disk would.
    nonisolated(unsafe) var beforeWriteForTesting: (@Sendable () -> Void)?
    #endif
    var droppedBytes: Int64 { queue.droppedBytes }

    /// True while the writer still takes its packets from the lookback rather than from the tap.
    /// The media the lookback replay covers, measured when it was pinned. Counted once in the
    /// recording's progress, never again for the live packets the replay catches up on.
    var lookbackSpanSeconds: Double { ctxLock.lock(); defer { ctxLock.unlock() }; return _lookbackSpanSeconds }

    var isReplaying: Bool { ctxLock.lock(); defer { ctxLock.unlock() }; return replayRunning }

    /// The video span the lookback replay has written so far, in seconds (AE#1257).
    var replayedMediaSeconds: Double {
        ctxLock.lock()
        defer { ctxLock.unlock() }
        guard let first = replayFirstVideoPts, let end = replayLastVideoEnd,
              let video = videoSourceStreamIndex, let tb = mapping[video]?.inTb, tb.den != 0 else { return 0 }
        return Double(end - first) * Double(tb.num) / Double(tb.den)
    }

    init(url: URL,
         streams: [RecordingStreamDescriptor],
         ceilingBytes: Int,
         replay: RecordingReplay? = nil,
         onFailure: @escaping @Sendable (RecordingFailure) -> Void) throws {
        self.url = url
        self.onFailure = onFailure

        let copyable = streams.filter { $0.codecParameters != nil }
        guard !copyable.isEmpty else { throw RecordingFailure.noStreamsToCopy }

        var allocated: UnsafeMutablePointer<AVFormatContext>?
        let path = url.path
        guard avformat_alloc_output_context2(&allocated, nil, "mpegts", path) >= 0,
              let context = allocated else {
            throw RecordingFailure.cannotCreateFile("could not allocate an mpegts output context")
        }

        // Every failure past this point must free the context, so the whole build runs inside one
        // do/catch with a single cleanup rather than a free at each return.
        do {
            for descriptor in copyable {
                guard let outStream = avformat_new_stream(context, nil) else {
                    throw RecordingFailure.cannotCreateFile("could not allocate an output stream")
                }
                guard avcodec_parameters_copy(outStream.pointee.codecpar,
                                              descriptor.codecParameters) >= 0 else {
                    throw RecordingFailure.cannotCreateFile("could not copy codec parameters")
                }
                // Let the TS muxer pick the tag for the codec. A source container's tag means
                // nothing here, and a stale one makes the muxer refuse the stream.
                outStream.pointee.codecpar.pointee.codec_tag = 0
                if descriptor.isVideo { videoSourceStreamIndex = descriptor.sourceStreamIndex }
                mapping[descriptor.sourceStreamIndex] = StreamMapping(
                    out: outStream.pointee.index,
                    inTb: AVRational(num: descriptor.timeBaseNum, den: descriptor.timeBaseDen),
                    outTb: outStream.pointee.time_base
                )
            }

            guard avio_open(&context.pointee.pb, path, AVIO_FLAG_WRITE) >= 0 else {
                throw RecordingFailure.cannotCreateFile("could not open \(path) for writing")
            }
            // The file starts at zero, not where the broadcast happened to be.
            //
            // A live source's timestamps are whatever its clock had reached, six or seven hours in
            // on a channel that has been up since morning, and copying them verbatim produces a
            // file whose first presentation timestamp lies hours past its own beginning: a
            // duration probe then reports the offset rather than the length (#560, #574).
            //
            // `make_zero` is the muxer's own rebase, and it is the reason this is an option
            // rather than arithmetic on every packet. It peeks into the interleaving queue for
            // the LOWEST timestamp across every stream, latches one offset from it and applies
            // that same offset to all streams for the rest of the file.
            //
            // Taking the origin here instead would take it from the first packet WRITTEN, which
            // is the arming video keyframe, and a TS interleaves the audio that belongs with that
            // picture ahead of it. Those frames are then earlier than the origin, and a negative
            // timestamp has to be clamped: measured on a source whose audio led by 100 ms, four
            // AC-3 frames came out stamped at instant zero while the picture also sat at zero, so
            // the head of the recording lost the very offset this is supposed to preserve.
            var options: OpaquePointer?
            av_dict_set(&options, "avoid_negative_ts", "make_zero", 0)
            defer { av_dict_free(&options) }
            guard avformat_write_header(context, &options) >= 0 else {
                avio_closep(&context.pointee.pb)
                throw RecordingFailure.cannotCreateFile("could not write the mpegts header")
            }
        } catch {
            avformat_free_context(context)
            throw error
        }

        // The muxer may have adjusted the output time bases while writing the header, so the
        // rescale has to read them back rather than trust what the stream carried before.
        for (source, existing) in mapping {
            guard let stream = context.pointee.streams[Int(existing.out)] else { continue }
            mapping[source] = StreamMapping(out: existing.out,
                                            inTb: existing.inTb,
                                            outTb: stream.pointee.time_base)
        }

        self.ctx = context
        self.queue = LiveRecordingQueue(ceilingBytes: ceilingBytes) { [weak self] item in
            self?.write(item)
        }
        if let replay { attachReplay(replay) }
    }

    /// Starts the lookback replay. Called before the writer is installed as the tap's sink, so it
    /// runs ahead of every live packet. The cursor opens on a start point, so the file is armed
    /// from its first packet.
    func attachReplay(_ replay: RecordingReplay) {
        ctxLock.lock()
        sawFirstKeyframe = true
        replayRunning = true
        liveComesFromRing = replay.chase != nil
        _lookbackSpanSeconds = replay.cursor.spanSeconds
        ctxLock.unlock()
        queue.runBeforeDrain { [self] in self.runReplay(replay) }
    }

    /// Closes the file and deletes it, so a recording that could not start leaves nothing behind.
    func discard() {
        finish(reason: .stoppedByHost)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - LiveRecordingSink (demux thread, must not block)

    func accept(packetBytes: UnsafeRawBufferPointer,
                sourceStreamIndex: Int32,
                pts: Int64, dts: Int64, duration: Int64,
                isKeyframe: Bool) {
        accept(packetBytes: packetBytes, sourceStreamIndex: sourceStreamIndex, pts: pts, dts: dts,
               duration: duration, isKeyframe: isKeyframe, ringSeq: nil)
    }

    func accept(packetBytes: UnsafeRawBufferPointer,
                sourceStreamIndex: Int32,
                pts: Int64, dts: Int64, duration: Int64,
                isKeyframe: Bool, ringSeq: UInt64?) {
        ctxLock.lock()
        let known = mapping[sourceStreamIndex] != nil
        let isClosed = closed
        // Open the file on a decodable picture: everything before the first VIDEO keyframe is
        // dropped so the recording does not start mid-GOP. The stream matters, it is not enough to
        // take a keyframe from anywhere: every AAC packet is flagged as one, so an any-stream gate
        // is armed by the first audio packet and the head of the file then references parameter
        // sets that were never written.
        //
        // An audio-only live source has no video keyframe to wait for and arms immediately.
        if isKeyframe, videoSourceStreamIndex == nil || sourceStreamIndex == videoSourceStreamIndex {
            sawFirstKeyframe = true
        }
        let armed = sawFirstKeyframe
        var fromRing = liveComesFromRing
        if let after = caughtUpAfterSeq, let ringSeq, ringSeq <= after { fromRing = true }
        ctxLock.unlock()

        guard known, !isClosed, armed, !fromRing, packetBytes.count > 0 else { return }

        let item = LiveRecordingQueue.QueuedPacket(
            bytes: Data(packetBytes),
            sourceStreamIndex: sourceStreamIndex,
            pts: pts, dts: dts, duration: duration, isKeyframe: isKeyframe
        )
        if !queue.offer(item) {
            // Refused: the drain cannot keep up. Dropping the recording is the deliberate trade;
            // parking this thread would stall the picture, which is the one outcome this whole
            // design exists to prevent. So the teardown is SCHEDULED, never run here: `finish`
            // blocks on the drain, and this is the demux thread.
            scheduleTeardown(failure: .writeTooSlow(bytesWritten: bytesWritten,
                                                    queuedBytesDropped: queue.droppedBytes))
        }
    }

    // MARK: - Writer queue

    private func write(_ item: LiveRecordingQueue.QueuedPacket) {
        #if DEBUG
        beforeWriteForTesting?()
        #endif
        ctxLock.lock()
        // Deliberately NOT gated on `closed`. `finish` stops ACCEPTING first and drains second, so
        // gating the write here would discard everything still queued at the moment of a stop, up
        // to the full ceiling. The context staying alive until after the drain is what makes the
        // tail of a recording survive.
        guard let context = ctx, let map = mapping[item.sourceStreamIndex], !replayCutShort else {
            ctxLock.unlock()
            return
        }
        ctxLock.unlock()

        guard let pkt = av_packet_alloc() else { return }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            av_packet_free(&p)
        }

        guard av_new_packet(pkt, Int32(item.bytes.count)) >= 0 else { return }
        item.bytes.withUnsafeBytes { source in
            if let base = source.baseAddress, let destination = pkt.pointee.data {
                destination.update(from: base.assumingMemoryBound(to: UInt8.self),
                                   count: item.bytes.count)
            }
        }
        pkt.pointee.stream_index = map.out
        pkt.pointee.pts = item.pts
        pkt.pointee.dts = item.dts
        pkt.pointee.duration = item.duration
        if item.isKeyframe { pkt.pointee.flags |= AV_PKT_FLAG_KEY }
        av_packet_rescale_ts(pkt, map.inTb, map.outTb)
        repairNonMonotonicDts(pkt, outStream: map.out)

        let rc = av_interleaved_write_frame(context, pkt)
        if rc == -EINVAL, consecutiveRejections < Self.maxConsecutiveRejections {
            // The muxer refused this one packet and is not corrupted by it. Losing a frame beats
            // ending a multi-hour recording.
            consecutiveRejections += 1
            droppedPacketCount += 1
            if droppedPacketCount == 1 {
                EngineLog.emit("[Recording] muxer rejected a packet (EINVAL), dropped; the recording "
                               + "continues (logged once, url=\(url.lastPathComponent))",
                               category: .session)
            }
            return
        }
        if rc < 0 {
            let failure: RecordingFailure = rc == -ENOSPC
                ? .diskFull(bytesWritten: bytesWritten)
                : .writeFailed("av_interleaved_write_frame: \(rc)")
            // This runs ON the drain queue, and `finish` waits for that queue, so calling it here
            // would deadlock against itself. Schedule it elsewhere.
            scheduleTeardown(failure: failure)
            return
        }
        consecutiveRejections = 0
        ctxLock.lock()
        _bytesWritten += Int64(item.bytes.count)
        ctxLock.unlock()
    }

    /// AE#1257: copies the lookback cursor through the same write path the live packets take.
    /// With a chase it keeps asking the tap for what the ring took in meanwhile, until the tap says
    /// it has caught up and hands the packets after that to `accept`.
    private func runReplay(_ replay: RecordingReplay) {
        defer {
            ctxLock.lock()
            replayRunning = false
            ctxLock.unlock()
        }
        var cursor = replay.cursor
        var last: UInt64?
        while true {
            let finished = drain(cursor)
            last = cursor.lastSeq ?? last
            cursor.release()
            guard finished, let chase = replay.chase, let after = last else { return }
            guard let next = chase(after, { [self] in
                ctxLock.lock()
                liveComesFromRing = false
                caughtUpAfterSeq = after
                ctxLock.unlock()
            }) else { return }
            if let first = next.firstSeq, first != after &+ 1, !loggedReplayHole {
                loggedReplayHole = true
                EngineLog.emit("[Recording] the lookback lost \(first &- after &- 1) packets while the replay "
                               + "caught up (a seam or a stalled disk); the file has a gap there "
                               + "(url=\(url.lastPathComponent))", category: .session)
            }
            cursor = next
        }
    }

    /// Writes one cursor. False when a stop cut it short.
    private func drain(_ cursor: RecordingLookbackCursor) -> Bool {
        while true {
            ctxLock.lock()
            let stop = stopReplay
            ctxLock.unlock()
            guard let packet = cursor.next() else { return true }
            if stop {
                ctxLock.lock()
                replayCutShort = true
                ctxLock.unlock()
                return false
            }
            write(packet)
            guard packet.sourceStreamIndex == videoSourceStreamIndex, packet.pts != Int64.min else { continue }
            ctxLock.lock()
            if replayFirstVideoPts == nil { replayFirstVideoPts = packet.pts }
            replayLastVideoEnd = max(replayLastVideoEnd ?? Int64.min, packet.pts + max(0, packet.duration))
            ctxLock.unlock()
        }
    }

    /// Lifts a dts that does not rise past the stream's previous one to `previous + 1`, and keeps
    /// pts at or above dts. The first repair is logged, the rest are counted.
    private func repairNonMonotonicDts(_ pkt: UnsafeMutablePointer<AVPacket>, outStream: Int32) {
        let dts = pkt.pointee.dts
        guard dts != Int64.min else { return }
        if let last = lastOutDts[outStream], dts <= last {
            pkt.pointee.dts = last + 1
            if pkt.pointee.pts != Int64.min, pkt.pointee.pts < pkt.pointee.dts {
                pkt.pointee.pts = pkt.pointee.dts
            }
            repairedDtsCount += 1
            if repairedDtsCount == 1 {
                EngineLog.emit("[Recording] non-increasing dts on output stream \(outStream) "
                               + "(\(dts) after \(last)), repaired; later ones are not logged "
                               + "(url=\(url.lastPathComponent))",
                               category: .session)
            }
        }
        lastOutDts[outStream] = pkt.pointee.dts
    }

    // MARK: - Teardown

    /// Closes the recording and returns the failure it ended with, if any (audit FEA-105). A stop that
    /// lands while a scheduled teardown is already draining used to see `closed`, return at once, and let
    /// the caller publish `.ended` for a file that was still being written; it now joins that teardown
    /// and hands back the failure the teardown recorded, which its own report can no longer deliver
    /// because the recording has been released by then.
    @discardableResult
    func finish(reason: RecordingEndReason) -> RecordingFailure? {
        finish(reason: reason, failure: nil)
        teardownGroup.wait()
        ctxLock.lock()
        defer { ctxLock.unlock() }
        return pendingFailure
    }

    /// Tears the writer down from somewhere that must not block: the demux thread (a refused
    /// offer) or the drain queue itself (a write error). Runs at most once.
    private func scheduleTeardown(failure: RecordingFailure) {
        ctxLock.lock()
        guard !closed, !teardownScheduled else { ctxLock.unlock(); return }
        teardownScheduled = true
        pendingFailure = failure
        teardownGroup.enter()
        ctxLock.unlock()

        // Strong self: the group is entered, and a group released while entered is a libdispatch trap.
        DispatchQueue.global(qos: .utility).async {
            self.finish(reason: .stoppedByHost, failure: failure)
            self.teardownGroup.leave()
        }
    }

    private func finish(reason: RecordingEndReason, failure: RecordingFailure?) {
        ctxLock.lock()
        guard !closed else { ctxLock.unlock(); return }
        closed = true
        stopReplay = true
        ctxLock.unlock()

        queue.finish()

        ctxLock.lock()
        if let context = ctx {
            av_write_trailer(context)
            avio_closep(&context.pointee.pb)
            avformat_free_context(context)
            ctx = nil
        }
        let written = _bytesWritten
        let shouldReport = failure != nil && !reportedFailure
        if shouldReport { reportedFailure = true }
        ctxLock.unlock()

        EngineLog.emit(
            "[Recording] finished reason=\(reason) bytes=\(written) "
            + "dropped=\(queue.droppedBytes) url=\(url.lastPathComponent)",
            category: .session
        )
        if shouldReport, let failure { onFailure(failure) }
    }
}
