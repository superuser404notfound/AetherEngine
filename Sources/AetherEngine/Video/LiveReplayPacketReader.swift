import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Demux-thread-only admission before software clock folding, recording, and DVR storage.
/// Owns quarantined packets; the caller owns each returned packet. A single source worker owns
/// every operation; unchecked Sendable permits transferring that ownership to its read closure.
final class LiveReplayPacketReader: @unchecked Sendable {
    enum Failure: LocalizedError {
        case interruptedReplay
        var errorDescription: String? { "Live source ended or diverged during verified replay." }
    }
    private struct Pending {
        let packet: UnsafeMutablePointer<AVPacket>
        let signature: LivePacketReplayGuard.Signature?
        let seconds: Double
        let duplicate: Bool
        var untimedBoundaryVideo = false
    }
    private var guardState = LivePacketReplayGuard()
    private var pending: [Pending] = []
    private var ready: [Pending] = []
    private var readyIndex = 0
    private var pendingBytes = 0
    private var deferredError: Error?
    private var videoFrontier = Int64.min
    private var audioFrontier = Int64.min
    private let videoIndex: Int32
    private var audioIndex: Int32
    private let videoTimeBase: Double
    private let audioTimeBase: Double
    private var videoProgress = VideoPacketProgress()
    /// A channel that airs one recording over and over repeats it to the byte, behind a restart its playlist
    /// announces. Taken for a replay, whole rounds were held back and the picture stood still.
    private let announcedClockRestarts: () -> Int
    private var videoRestarts = AnnouncedRestarts()
    private var audioRestarts = AnnouncedRestarts()
    /// An announced restart whose clock goes on (an ad break) excuses no later step back. It expires once this much
    /// source clock has passed and more was read than the ingest can queue in front of the announced segment. The
    /// queue is bounded by bytes, so on a low bitrate it holds more than this many seconds.
    /// A full queue still takes one whole segment more, hence twice its capacity.
    static let announcementHoldsForSeconds = 60.0
    static let announcementHoldsForBytes = 2 * HLSLiveIngestReader.maximumQueuedBytes
    private let ingestQueueBytes: Int
    private var readBytes = 0

    /// The announcements one stream has met. The ingest counts a restart when it queues the segment, so several can
    /// be known before the first step back is read. Each step spends one, and picture and sound step at different
    /// packets, so each keeps its own count and measures time on its own clock.
    private struct AnnouncedRestarts {
        private(set) var spent = 0
        private var noticed = 0
        private var sinceSeconds = 0.0
        private var sinceBytes = 0
        var isPending: Bool { spent < noticed }

        mutating func note(_ count: Int, at seconds: Double, readBytes: Int, queueBytes: Int) {
            if count != noticed {
                noticed = count
                sinceSeconds = seconds
                sinceBytes = readBytes
            } else if isPending, seconds - sinceSeconds > LiveReplayPacketReader.announcementHoldsForSeconds,
                      readBytes - sinceBytes > queueBytes {
                spent = noticed
            }
        }

        /// What stays pending is measured from here, because the clock before the step is gone.
        mutating func spendOne(at seconds: Double) {
            spent += 1
            sinceSeconds = seconds
        }
    }

    /// In front of the guard: what the source sends again from before a clock restart.
    private let programReplay: LiveProgramReplayFilter<UnsafeMutablePointer<AVPacket>>
    private let reconnectedAt: () -> Date?
    private let context: LiveReplayContext?
    private var seenReconnect: Date?

    /// `reconnectedAt` says when the source's connection was last replaced.
    init(videoIndex: Int32, audioIndex: Int32, videoTimeBase: Double, audioTimeBase: Double,
         reconnectedAt: @escaping () -> Date? = { nil }, context: LiveReplayContext? = nil,
         announcedClockRestarts: @escaping () -> Int = { 0 },
         ingestQueueBytes: Int = announcementHoldsForBytes) {
        self.videoIndex = videoIndex
        self.audioIndex = audioIndex
        self.videoTimeBase = videoTimeBase
        self.audioTimeBase = audioTimeBase
        self.announcedClockRestarts = announcedClockRestarts
        self.ingestQueueBytes = ingestQueueBytes
        self.reconnectedAt = reconnectedAt
        self.context = context
        let main = videoIndex >= 0 ? videoIndex : audioIndex
        programReplay = LiveProgramReplayFilter(
            isTransportClock: abs((videoIndex >= 0 ? videoTimeBase : audioTimeBase) * 90_000 - 1) < 1e-6,
            mainStream: main, packet: { $0 })
    }

    deinit { free(pending); free(Array(ready.dropFirst(readyIndex))) }

    private func free(_ packets: [Pending]) {
        for entry in packets {
            var packet: UnsafeMutablePointer<AVPacket>? = entry.packet
            trackedPacketFree(&packet)
        }
    }

    /// Explicit positioning invalidates source history here, and an announced restart does in `read`.
    /// Transport reconnects retain it.
    func reset() {
        free(pending); free(Array(ready.dropFirst(readyIndex)))
        pending.removeAll(); ready.removeAll(); readyIndex = 0; pendingBytes = 0
        deferredError = nil
        videoFrontier = Int64.min; audioFrontier = Int64.min
        guardState.reset()
        programReplay.reset()
        videoProgress = VideoPacketProgress()
    }

    private func finish(verified: Bool, preserveHistory: Bool = false) throws {
        let preserveHistory = preserveHistory || guardState.isHoldingDamagedBoundary
        if !verified, guardState.confirmedPrefix != nil {
            free(pending); pending.removeAll(); pendingBytes = 0
            throw Failure.interruptedReplay
        }
        if verified {
            let boundary = LivePacketReplayGuard.videoBoundarySummary(pending.map {
                (signature: $0.signature, corrupt: ($0.packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0,
                 duplicate: $0.duplicate, keyframe: ($0.packet.pointee.flags & AV_PKT_FLAG_KEY) != 0)
            })
            EngineLog.emit("[ReplayVideoBoundary] route=software damaged=\(boundary.damaged) replaced=\(boundary.replaced) unreplaced=\(boundary.unreplaced) retained=\(boundary.retained) keyframes=\(boundary.keyframes) superseded=\(boundary.superseded) untimed=\(pending.filter { $0.untimedBoundaryVideo }.count)", category: .swPlayback)
        }
        for entry in pending {
            let corrupt = (entry.packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0
            if verified && (entry.duplicate || corrupt || entry.untimedBoundaryVideo) { free([entry]) }
            else { ready.append(entry) }
        }
        if verified {
            let order = LivePacketReplayGuard.verifiedPacketOrder(ready.map(\.signature))
            let kept = Set(order)
            for index in ready.indices where !kept.contains(index) { free([ready[index]]) }
            ready = order.map { ready[$0] }
            for entry in ready {
                if let signature = entry.signature { guardState.retainForwardedReplayPacket(signature) }
            }
        }
        pending.removeAll(keepingCapacity: true); pendingBytes = 0
        if !verified {
            if preserveHistory {
                guardState.releaseDamagedBoundary()
                EngineLog.emit("[SWHost] live damaged boundary unconfirmed: forwarding retained packets without resetting source history", category: .swPlayback)
            }
            else { guardState.reset() }
        }
    }

    func read(isCurrent: () -> Bool = { true },
              from source: () throws -> UnsafeMutablePointer<AVPacket>?) throws -> UnsafeMutablePointer<AVPacket>? {
        while isCurrent() {
            if readyIndex < ready.count {
                let entry = ready[readyIndex]
                readyIndex += 1
                if readyIndex == ready.count { ready.removeAll(keepingCapacity: true); readyIndex = 0 }
                admit(entry)
                return entry.packet
            }
            if let error = deferredError { deferredError = nil; throw error }
            let packet: UnsafeMutablePointer<AVPacket>?
            do { packet = try readPastRepeatedProgram(source) }
            catch {
                guard !pending.isEmpty else { throw error }
                deferredError = error
                try finish(verified: false)
                continue
            }
            guard let packet else {
                if pending.isEmpty { return nil }
                try finish(verified: false)
                continue
            }
            guard isCurrent() else {
                var stale: UnsafeMutablePointer<AVPacket>? = packet
                trackedPacketFree(&stale)
                reset()
                return nil
            }
            readBytes += max(0, Int(packet.pointee.size))
            let index = packet.pointee.stream_index
            let stream: LivePacketReplayGuard.Stream? = index == videoIndex ? .video
                : (index == audioIndex ? .audio : nil)
            let timeBase = stream == .video ? videoTimeBase : audioTimeBase
            var signature: LivePacketReplayGuard.Signature?
            let seconds = Double(packet.pointee.dts) * timeBase
            if let stream, timeBase > 0, packet.pointee.dts != Int64.min, packet.pointee.pts != Int64.min,
               let data = packet.pointee.data, packet.pointee.size > 0 {
                signature = .init(stream: stream, dts: packet.pointee.dts, pts: packet.pointee.pts,
                    payload: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
            }
            if let stream, let signature,
               beginsAnnouncedRound(stream, dts: signature.dts, seconds: seconds, timeBase: timeBase) {
                if !pending.isEmpty {
                    pending.append(Pending(packet: packet, signature: signature, seconds: seconds, duplicate: false))
                    try finish(verified: false)
                    guardState.reset()
                    continue
                }
                guardState.reset()
            }
            let decision = signature.map {
                guardState.inspect($0, sourceSeconds: seconds, timeBaseSeconds: timeBase,
                    videoFrontier: videoFrontier, audioFrontier: audioFrontier, hasAudio: audioIndex >= 0,
                    isCorrupt: (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0)
            }
            if decision?.drop == true, !guardState.isDroppingReplay, decision?.event == nil {
                var duplicate: UnsafeMutablePointer<AVPacket>? = packet
                trackedPacketFree(&duplicate)
                continue
            }
            let untimedBoundaryVideo = guardState.isHoldingDamagedBoundary && signature == nil && index == videoIndex
            let entry = Pending(packet: packet, signature: signature, seconds: seconds,
                                duplicate: decision?.drop ?? false, untimedBoundaryVideo: untimedBoundaryVideo)
            if guardState.isDroppingReplay || decision?.holdDamagedBoundary == true || decision?.event != nil
                || (!pending.isEmpty && (!guardState.isHoldingDamagedBoundary || untimedBoundaryVideo)) {
                if signature == nil, (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0 {
                    guardState.noteDamagedPacket()
                }
                pending.append(entry); pendingBytes += max(0, Int(packet.pointee.size))
                switch decision?.event {
                case .damagedBoundaryHeld:
                    EngineLog.emit("[SWHost] live damaged boundary held: sourceSeconds=\(String(format: "%.3f", seconds)); waiting for replay evidence before publishing video", category: .swPlayback)
                case .damagedBoundaryForwarded:
                    try finish(verified: false, preserveHistory: true)
                case .finished(let video, let audio, let duration):
                    try finish(verified: true)
                    EngineLog.emit("[SWHost] live source overlap resolved: removed \(video) video + \(audio) audio packets across \(String(format: "%.2f", duration))s; preserving DVR timeline", category: .swPlayback)
                case .mismatch, .interrupted:
                    try finish(verified: false)
                default:
                    if pending.count > LivePacketReplayGuard.maximumPendingPackets
                        || pendingBytes > LivePacketReplayGuard.maximumPendingBytes {
                        try finish(verified: false)
                    }
                }
                continue
            }
            admit(entry)
            return packet
        }
        reset()
        return nil
    }

    private func readPastRepeatedProgram(
        _ source: () throws -> UnsafeMutablePointer<AVPacket>?
    ) throws -> UnsafeMutablePointer<AVPacket>? {
        while true {
            if let ready = programReplay.nextReady() { return ready }
            let read: UnsafeMutablePointer<AVPacket>?
            do { read = try source() } catch {
                // The source fails again on the next read, behind the packets that were held.
                if programReplay.flush() { continue }
                throw error
            }
            guard let read else {
                if programReplay.flush() { continue }
                return nil
            }
            let replacedAt = reconnectedAt()
            if replacedAt != seenReconnect {
                seenReconnect = replacedAt
                context?.noteConnectionReplaced()
            }
            if videoIndex >= 0, audioIndex >= 0, pending.isEmpty, let played = context?.playedAudioStream, played != audioIndex {
                // The session plays another track now, and the one this guard compares may be gone for good. A
                // repeat then never got past it, and every packet was held. The picture proves a repeat
                // alone, and the filter in front takes it out of every audio stream.
                audioIndex = -1
                audioFrontier = Int64.min
            }
            programReplay.guardedStream = audioIndex
            if let passed = programReplay.offer(read, reconnectedAt: replacedAt) { return passed }
        }
    }

    /// Whether this packet is the first behind a restart the playlist announced. The stream that steps back second
    /// spends its announcement too, but the history was already cleared for that restart.
    private func beginsAnnouncedRound(_ stream: LivePacketReplayGuard.Stream, dts: Int64, seconds: Double,
                                      timeBase: Double) -> Bool {
        let frontier = stream == .video ? videoFrontier : audioFrontier
        var restarts = stream == .video ? videoRestarts : audioRestarts
        defer { if stream == .video { videoRestarts = restarts } else { audioRestarts = restarts } }
        restarts.note(announcedClockRestarts(), at: seconds, readBytes: readBytes, queueBytes: ingestQueueBytes)
        guard restarts.isPending, !guardState.isDroppingReplay, frontier != Int64.min,
              (Double(frontier) - Double(dts)) * timeBase >= HLSSegmentProducer.discontinuityBackwardThresholdSeconds
        else { return false }
        restarts.spendOne(at: seconds)
        return restarts.spent > (stream == .video ? audioRestarts : videoRestarts).spent
    }

    private func admit(_ entry: Pending) {
        guard let signature = entry.signature else { return }
        if signature.stream == .video, let gap = videoProgress.observe(entry.seconds) {
            EngineLog.emit("[VideoPacketProgress] event=gap route=software previous=\(String(format: "%.3f", gap.previous)) dts=\(String(format: "%.3f", entry.seconds)) gap=\(String(format: "%.3f", gap.seconds)) cadence=\(String(format: "%.3f", gap.cadence))", category: .swPlayback)
        }
        guardState.record(signature, sourceSeconds: entry.seconds)
        if signature.stream == .video { videoFrontier = signature.dts }
        else { audioFrontier = signature.dts }
    }
}
