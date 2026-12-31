import Foundation

struct SoftwarePacketCacheTimingRecord: Sendable {
    let pts: Int64
    let duration: Int64
    let key: Bool
    let cursor: SoftwarePacketDiskFIFO.Cursor
}
struct SoftwarePacketCacheTimingBatch: Sendable {
    let invalid: Bool
    let records: [SoftwarePacketCacheTimingRecord]
    var oldestUsableChunk: UInt64? = nil
    var calibrationPressure = false
}
/// Foundation-only seam keeps the existing standalone cache tests independent of FFmpeg.
protocol SoftwarePacketCacheTimingSource: AnyObject, Sendable {
    func append(_ packet: SoftwareStoredPacket, cursor: SoftwarePacketDiskFIFO.Cursor, epoch: UInt64)
    func drain(epoch: UInt64) -> SoftwarePacketCacheTimingBatch
    func seconds(position: Int64, epoch: UInt64) -> Double?
    func evict(before chunk: UInt64, epoch: UInt64)
}

/// Compressed VOD packet prefetch, independent of renderer pacing. The producer owns source reads;
/// the consumer gets byte-identical packet envelopes from a bounded disk FIFO. No main-thread I/O.
/// Cached seeks move only the consumer cursor. A source reposition has a separate epoch, so an
/// in-flight producer packet is neither lost nor duplicated when replaying retained data.
final class SoftwarePacketReadAhead: @unchecked Sendable {
    struct Stream: Sendable {
        let index: Int32
        let numerator: Int32
        let denominator: Int32
        var audioTiming: SoftwareAudioPacketTiming? = nil
    }
    struct Snapshot: Sendable {
        let packetCount: Int
        let bytes: Int
        let residentBytes: Int
        /// The published buffer position: bridges audio timestamp jitter (AE#1202), so it is not a
        /// cached-seek answer. `prepareSeek` keeps the strict coverage.
        let frontier: Double?
        let generation: UInt64
        let seeking: Bool
        let sourceEnded: Bool
        let sourceEpoch: UInt64
        let cacheSeekHits: UInt64
        let cacheSeekMisses: UInt64
    }
    enum ReadError: Error {
        case interrupted, closed, corruptFIFO
        /// The optional wait expired without consuming a packet; the source is still open.
        case idle
    }

    private let condition = NSCondition()
    /// Never acquired by a main-thread API. Serializes reset with append/pop, including the
    /// generation check, so an old consumer cannot pop and discard the first NEW-generation packet.
    private let operations = NSLock()
    private let fifo: any SoftwarePacketStore
    private let readSource: @Sendable (@Sendable () -> Bool) throws -> SoftwareStoredPacket?
    private let beforeConsumerOperation: (@Sendable () -> Void)?
    private let video: Stream
    private let audio: Stream?
    private let byteBudget: Int
    private let forwardSeconds: Double
    /// Live forwarding keeps only reservoir timing, without seek anchors or retained coverage.
    private let forwardOnly: Bool
    /// Producer thread only. See `start()` for why this is a class the producer moves itself.
    private var producerQoS: qos_class_t = QOS_CLASS_USER_INITIATED
    /// Mirror of `producerQoS` for the consumer's diagnostics, under `condition`.
    private var reportedProducerQoS: qos_class_t = QOS_CLASS_USER_INITIATED
    /// Consumer threads currently parked in `read()`. Producer-visible, under `condition`.
    private var waitingConsumers = 0
    /// True while the producer sits in its park wait, under `condition`. A reader on another thread
    /// only gets the lock while the producer is inside `wait()`, so a true read PROVES the park; a
    /// counter that stopped moving for a while only suggests it, and a loaded machine breaks that.
    private var producerParked = false
    var producerParkedForTesting: Bool {
        condition.lock(); defer { condition.unlock() }
        return producerParked
    }
    private var consumerWaitEvents: UInt64 = 0
    #if DEBUG
    /// Captures active waits and completed wakeups under the source condition for idle-loop tests.
    var consumerWaitStateForTesting: (waiting: Int, completed: UInt64) {
        condition.lock(); defer { condition.unlock() }
        return (waitingConsumers, consumerWaitEvents)
    }
    #endif
    private var consumerBlockedSeconds: Double = 0
    private var lastStarvationLog: DispatchTime?
    private var generation: UInt64 = 0
    private var sourceEpoch: UInt64 = 0
    private var sourceRepositioning = false
    private var cacheSeekHits: UInt64 = 0
    private var cacheSeekMisses: UInt64 = 0
    private var resetPending = false
    private var seeking = false
    private var closed = false
    private var started = false
    private var ended = false
    private var failure: Error?
    private enum FailureOrigin: Int {
        case none = 0, sourceRead = 1024, storage = 2048, envelope = 4096
    }
    private var failureOrigin: FailureOrigin = .none
    // Called under condition. An upstream read failure says nothing about the integrity of
    // envelopes already committed to the FIFO. Keep those usable; read() still throws the
    // original failure after they drain. Until then the producer asks the source again (AE#1497).
    private var retainedPacketsUsableLocked: Bool {
        failure == nil || failureOrigin == .sourceRead
    }
    /// AE#1497: puts the source back at the last video keyframe at or before a timestamp of the video
    /// stream. False when it could not, or when the session has moved on.
    typealias ResumeSource = @Sendable (_ keyframePTS: Int64, _ isCurrent: @Sendable () -> Bool) -> Bool
    private let resumeSource: ResumeSource?
    /// A failure that asking again cannot change, such as missing keys.
    private let isFinalFailure: @Sendable (Error) -> Bool
    private let resumeDelay: @Sendable (_ attempt: Int, _ storedSeconds: Double?) -> TimeInterval
    /// Producer thread only.
    private var resume: SoftwareSourceResume
    /// Producer thread only. What the read failed with, for a resume that ends in the wrong place.
    private var resumedAfter: Error?
    // Both under condition.
    private var failedAt: DispatchTime?
    private var resumeAttempts = 0
    private var lastCoverageDiagnosticFlags: Int?
    private var count = 0
    private var bytes = 0
    private var residentBytes = 0
    private var sourceClock: Double
    /// Newest video presentation time handed to the store, and the one the consumer last took out
    /// of it. Their distance is the reservoir the producer is filling, and unlike the coverage
    /// frontier it survives a hole and a late timestamp, which is what keeps the forward-second
    /// limit in force on material the coverage model cannot describe.
    private var storedVideoSeconds: Double?
    private var consumedVideoSeconds: Double?
    private var videoCoverage: SoftwarePacketCoverage
    private var audioCoverage: SoftwareAudioPacketCoverage
    private var presentationCoverage: SoftwareVideoPacketCoverage?
    private struct Keyframe {
        let seconds: Double
        let cursor: SoftwarePacketDiskFIFO.Cursor
    }
    private var keyframes: [Keyframe] = []
    private let maximumKeyframes = 65_536
    /// AE#1093: where audio can restart, one point every `audioRestartSpacing`. A hit restores the
    /// FIFO to a single record, and with audio muxed in long blocks (10 s audio fragments against
    /// 5 s video ones in DASH `SegmentBase`) the audio for a keyframe sits BEFORE that keyframe's
    /// record, so a restore at the keyframe alone played on silent until the next audio block.
    private var audioRestartPoints: [Keyframe] = []
    private static let audioRestartSpacing = 0.25
    /// Decoder warm-up in front of the target (AAC overlap, Opus wants 80 ms).
    private static let audioRestartLeadSeconds = 0.2
    /// A point further back than this is not used: replaying that much audio is a seek's worth of
    /// work, and the source seek is the honest answer.
    private static let audioRestartMaximumLeadSeconds = 5.0
    /// Video records between an audio restart point and the video anchor, which the consumer drops
    /// so the decoder does not run a GOP it would only throw away. Belongs to one seek generation.
    private var pendingVideoSkip: (generation: UInt64, records: Int)?
    private var residency = SoftwarePacketResidency()
    private var timingResidency = SoftwarePacketResidency()
    private let cacheTiming: (any SoftwarePacketCacheTimingSource)?
    private var cacheTimingInvalid = false
    /// AV1 through dav1d (`SWKeyframeSnap`): a hit restores to the last retained keyframe at or before
    /// the target, not to the one before it. An AV1 keyframe opens on its own (no leading pictures, and
    /// a forward key frame is flagged only when it refreshes every reference, #931), so the earlier
    /// keyframe only made dav1d decode a whole GOP more: on an Apple TV 4K (A15) a hit onto a
    /// keyframe of 4K AV1 held the clock 1.8 to 2.5 s, and 0.13 to 0.18 s restored to that keyframe.
    private let anchorsOnLastKeyframe: Bool
    /// AE#1422: how far behind the target a keyframe may lie and still be the one at it: half a Matroska tick. A snapped
    /// target is a keyframe's own time carried to the session axis and back, which can leave it one bit
    /// short (660 + 660.66 - 660 is 660.6599999999999). Compared exactly, the hit restored to the
    /// keyframe before it.
    static let keyframeToleranceSeconds: Double = 0.0005
    private var calibrationPressure = false

    /// Construct only off-main: creating the FIFO touches the temporary volume.
    init(video: Stream, audio: Stream?, byteBudget: Int, forwardSeconds: Double,
         initialSourceClock: Double, fifo: any SoftwarePacketStore,
         videoReorderDepth: Int? = nil,
         cacheTiming: (any SoftwarePacketCacheTimingSource)? = nil,
         coverageRangeCap: Int = 4096,
         anchorsOnLastKeyframe: Bool = false,
         forwardOnly: Bool = false,
         beforeConsumerOperation: (@Sendable () -> Void)? = nil,
         resumeSource: ResumeSource? = nil,
         isFinalFailure: @escaping @Sendable (Error) -> Bool = { _ in false },
         resumeDelay: @escaping @Sendable (Int, Double?) -> TimeInterval = SoftwareSourceResume.delay,
         readSource: @escaping @Sendable (@Sendable () -> Bool) throws -> SoftwareStoredPacket?) {
        self.cacheTiming = forwardOnly ? nil : cacheTiming
        self.forwardOnly = forwardOnly
        self.resumeSource = forwardOnly ? nil : resumeSource
        self.isFinalFailure = isFinalFailure
        self.resumeDelay = resumeDelay
        self.resume = SoftwareSourceResume(video: video, audio: audio)
        self.anchorsOnLastKeyframe = anchorsOnLastKeyframe
        self.video = video
        self.audio = audio
        self.byteBudget = max(1, byteBudget)
        self.forwardSeconds = max(1, forwardSeconds)
        self.sourceClock = initialSourceClock
        self.fifo = fifo
        self.videoCoverage = SoftwarePacketCoverage(maximumRangeCount: coverageRangeCap)
        self.audioCoverage = SoftwareAudioPacketCoverage(
            timeBaseNumerator: audio?.numerator ?? 1, timeBaseDenominator: audio?.denominator ?? 1,
            timing: audio?.audioTiming, maximumRangeCount: coverageRangeCap)
        self.presentationCoverage = (forwardOnly ? nil : videoReorderDepth).map {
            SoftwareVideoPacketCoverage(timeBaseNumerator: video.numerator,
                timeBaseDenominator: video.denominator, reorderDepth: $0,
                maximumRangeCount: coverageRangeCap)
        }
        self.beforeConsumerOperation = beforeConsumerOperation
        self.readSource = readSource
    }

    func start() {
        condition.lock()
        guard !started, !closed else { condition.unlock(); return }
        started = true
        condition.unlock()
        // AE#519: a thread we own rather than a DispatchQueue, because a queue's QoS is fixed at
        // creation and this producer's urgency changes INSIDE one long-running loop: elective while
        // the reservoir is deep, latency-critical the moment the consumer can reach it. The consumer
        // blocks on `condition` whenever the store runs dry and `NSCondition` donates no priority,
        // so a permanently demoted producer is an inversion dispatch cannot see, and one that was
        // measured failing to drain the link it had been given.
        let thread = Thread { self.produce() }
        thread.name = "AetherEngine.SoftwarePacketReadAhead.producer"
        thread.stackSize = 1 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Packets stored and not read yet. The live loop asks this on its hot path (AE#1121), where a full
    /// `snapshot` would also drain cache timing and walk the coverage maps under the producer's lock.
    var queuedPacketCount: Int {
        condition.lock(); defer { condition.unlock() }
        return count
    }

    var snapshot: Snapshot {
        condition.lock(); defer { condition.unlock() }
        applyCacheTimingLocked()
        return Snapshot(packetCount: count, bytes: bytes, residentBytes: residentBytes,
                        frontier: sourceRepositioning || closed ? nil : frontierLocked(bridgesAudioJitter: true),
                        generation: generation, seeking: seeking, sourceEnded: ended,
                        sourceEpoch: sourceEpoch, cacheSeekHits: cacheSeekHits,
                        cacheSeekMisses: cacheSeekMisses)
    }

    /// The retained video keyframes in source seconds, from the packets' own keyframe flags: where a
    /// cached seek can start (`SWKeyframeSnap`). Copied under the short state lock, like `snapshot`.
    var retainedKeyframeSeconds: [Double] {
        condition.lock(); defer { condition.unlock() }
        return keyframes.map(\.seconds)
    }

    /// Called only by a background sampler. Copy bounded metadata under the short state lock;
    /// timestamp conversion/intersection and keyframe selection happen after releasing it. No I/O
    /// beyond a purgeable-state query per history chunk on the memory store.
    var residentRanges: [ClosedRange<Double>] {
        // A purged history chunk is gone before any restore notices. Never wait for the store:
        // a busy one is checked on the next sample.
        if operations.try() {
            if fifo.evictPurgedHistory() {
                let state = fifo.snapshot
                condition.lock()
                if !closed { copyDiskStateLocked(state) }
                condition.unlock()
            }
            operations.unlock()
        }
        condition.lock()
        applyCacheTimingLocked()
        // Fixed numeric state only, emitted on edges by this background sampler. No URLs,
        // error descriptions or packet content. Bits: closed/reposition/reset/failure,
        // nonretaining/invalid-video/EOF/empty-audio/no-keyframe/unknown-floor,
        // source-failure/storage-failure/envelope-failure/empty-video.
        var flags = failureOrigin.rawValue
        if closed { flags |= 1 }
        if sourceRepositioning { flags |= 2 }
        if resetPending { flags |= 4 }
        if failure != nil { flags |= 8 }
        if !fifo.retainsConsumedPackets { flags |= 16 }
        if presentationCoverage?.isInvalidated == true || cacheTimingInvalid { flags |= 32 }
        if ended { flags |= 64 }
        if audio != nil && audioCoverage.rangeCount == 0 { flags |= 128 }
        if keyframes.isEmpty { flags |= 256 }
        if residency.videoFloor == .infinity || residency.audioFloor == .infinity { flags |= 512 }
        if (presentationCoverage?.rangeCount ?? videoCoverage.rangeCount) == 0 { flags |= 8192 }
        let changed = lastCoverageDiagnosticFlags != flags
        lastCoverageDiagnosticFlags = flags
        defer {
            if changed { EngineLog.emit("[SWCacheCoverage] flags=\(flags)", category: .swPlayback) }
        }
        guard !closed, !sourceRepositioning, !resetPending, retainedPacketsUsableLocked,
              fifo.retainsConsumedPackets, !cacheTimingInvalid else { condition.unlock(); return [] }
        let videoCoverage = self.videoCoverage
        let presentationCoverage = self.presentationCoverage
        let audioCoverage = self.audioCoverage
        let keyframes = self.keyframes
        let videoFloor = cacheTiming == nil ? residency.videoFloor : timingResidency.videoFloor
        let audioFloor = residency.audioFloor
        condition.unlock()
        let videoRanges = presentationCoverage?.rangesSeconds ?? videoCoverage.rangesSeconds(
            timeBaseNumerator: video.numerator, timeBaseDenominator: video.denominator)
        let ranges: [ClosedRange<Double>]
        if let audio {
            ranges = SoftwarePacketCoverage.intersection(videoRanges, audioCoverage.rangesSeconds(
                timeBaseNumerator: audio.numerator, timeBaseDenominator: audio.denominator))
        } else { ranges = videoRanges }
        guard let keyframe = keyframes.lazy.map(\.seconds)
            .filter({ $0 >= videoFloor }).min() else { return [] }
        let floor = max(keyframe, audio == nil ? -.infinity : audioFloor)
        return ranges.compactMap { range in
            let start = max(range.lowerBound, floor)
            return start < range.upperBound ? start...range.upperBound : nil
        }
    }

    /// Main-thread safe: metadata only. Decode/render backpressure still belongs to the old loop.
    func updatePlayhead(_ seconds: Double) {
        guard seconds.isFinite else { return }
        condition.lock()
        sourceClock = seconds
        // Presentation history stays useful for backward cached seeks. Coverage has a fixed range
        // cap; retained keyframe cursors, not a guessed timestamp floor, decide cache eligibility.
        condition.broadcast()
        condition.unlock()
    }

    /// Main-thread safe: freeze only the decoder/consumer, not the source reader or retained data.
    @discardableResult
    func beginSeek(to seconds: Double) -> UInt64 {
        condition.lock(); defer { condition.unlock() }
        generation &+= 1
        seeking = true
        if seconds.isFinite { sourceClock = seconds }
        condition.broadcast()
        return generation
    }

    /// Off-main, BEFORE any actual demuxer reposition. true means the target is already retained.
    /// A hit does not change sourceEpoch: an in-flight source read must still be stored afterwards.
    func prepareSeek(_ token: UInt64, to seconds: Double) throws -> Bool {
        operations.lock(); defer { operations.unlock() }
        condition.lock()
        guard token == generation, seeking, !closed else {
            condition.unlock(); throw ReadError.interrupted
        }
        applyCacheTimingLocked()
        let hasCoverage = !sourceRepositioning && !resetPending && retainedPacketsUsableLocked
            && seconds.isFinite && (frontierLocked(at: seconds).map { $0 > seconds } ?? false)
        let candidates = hasCoverage ? keyframes.filter { $0.seconds <= seconds + Self.keyframeToleranceSeconds }
            .sorted { $0.seconds < $1.seconds } : []
        // A previous recovery/key picture supplies open-GOP/audio preroll when still retained, except
        // where a keyframe needs none (`anchorsOnLastKeyframe`).
        let anchor = candidates.isEmpty ? nil
            : candidates[max(0, candidates.count - (anchorsOnLastKeyframe ? 1 : 2))]
        // Time coverage says the audio is retained, not that a restore at the video anchor reaches
        // it. Restore to whichever record comes first; without a usable audio point, decline.
        var restore = anchor?.cursor
        var videoRecordsToSkip = 0
        var audioLine: String?
        if let anchor, audio != nil {
            if let point = audioRestartPointLocked(for: seconds) {
                if point.cursor.recordIndex < anchor.cursor.recordIndex {
                    restore = point.cursor
                    videoRecordsToSkip = anchor.cursor.recordIndex - point.cursor.recordIndex
                    audioLine = "[SWCache] seek audio restart target_s=\(String(format: "%.3f", seconds)) "
                        + "audio_s=\(String(format: "%.3f", point.seconds)) "
                        + "keyframe_s=\(String(format: "%.3f", anchor.seconds)) "
                        + "skipped_records=\(videoRecordsToSkip)"
                }
            } else {
                restore = nil
                audioLine = "[SWCache] seek declined target_s=\(String(format: "%.3f", seconds)) "
                    + "reason=no_audio_restart_point"
            }
        }
        pendingVideoSkip = nil
        condition.unlock()
        if let audioLine { EngineLog.emit(audioLine, category: .swPlayback) }

        if let restore {
            do {
                try fifo.restore(to: restore)
                let state = fifo.snapshot
                condition.lock(); defer { condition.unlock() }
                guard token == generation, !closed else { throw ReadError.interrupted }
                copyDiskStateLocked(state)
                sourceClock = seconds
                pendingVideoSkip = videoRecordsToSkip > 0 ? (token, videoRecordsToSkip) : nil
                // The cursor moved, so the reservoir is measured from the target again. Left at
                // the old high-water mark, a backward hit would read as a full reservoir and a
                // forward one as an empty one.
                consumedVideoSeconds = seconds
                cacheSeekHits &+= 1
                condition.broadcast()
                return true
            } catch SoftwarePacketDiskFIFO.Failure.invalidCursor {
                // An expired bookmark is a cache miss, never a playback/disk failure.
            }
        }

        condition.lock()
        guard token == generation, !closed else {
            condition.unlock(); throw ReadError.interrupted
        }
        sourceEpoch &+= 1
        sourceRepositioning = true
        // Discarding the spool is the WORKER's job, not the seek's. Reset removes every retained
        // chunk one by one, so its cost grows with what the session has kept: measured 4.5 ms at
        // 64 MB, 18.9 ms at 256 MB, 60.9 ms at 512 MB, on a ceiling of 2 GiB. Done inline, a miss
        // got slower the longer the session had been running, for work no seek waits on: the
        // producer parks on `sourceRepositioning` until `endSeek`, and takes the reset first.
        resetPending = true
        clearSourceMetadataLocked()
        sourceClock = seconds
        cacheSeekMisses &+= 1
        condition.broadcast()
        condition.unlock()
        return false
    }

    /// AE#605: the retained video packets a scrub still at `seconds` needs, keyframe first, or nil
    /// when the store cannot answer it. Any thread except main: it reads the disk.
    ///
    /// Eligibility is the cached seek's own rule, coverage past the target plus a retained keyframe
    /// at or before it, so a still is offered exactly where a commit to that position would be a
    /// cache hit, and the card never shows a picture the seek then has to fetch. Unlike the live
    /// ring there is no clamp at the end: a VOD target past the frontier has a real frame the store
    /// does not hold yet, and the frame before it is the wrong answer. The consumer cursor is not
    /// touched, so playback reads on from where it stood.
    func stillRun(atSeconds seconds: Double, maxPackets: Int, maxSpanSeconds: Double,
                  reorderTail: Int, isCancelled: (() -> Bool)? = nil) -> [SoftwareStoredPacket]? {
        guard seconds.isFinite, maxPackets > 0, isCancelled?() != true else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        condition.lock()
        applyCacheTimingLocked()
        let eligible = !closed && !sourceRepositioning && !resetPending && retainedPacketsUsableLocked
            && (frontierLocked(at: seconds).map { $0 > seconds } ?? false)
        let anchor = eligible
            ? keyframes.filter { $0.seconds <= seconds }.max { $0.seconds < $1.seconds } : nil
        condition.unlock()
        guard let anchor, seconds - anchor.seconds <= maxSpanSeconds else { return nil }

        var run: [SoftwareStoredPacket] = []
        var reached = false
        var tail = reorderTail
        var overflow = false
        do {
            try fifo.readHistory(from: anchor.cursor) { data in
                if isCancelled?() == true || (isCancelled != nil && ContinuousClock.now >= deadline) {
                    overflow = true; return false
                }
                let packet = try SoftwareStoredPacket.decode(data)
                guard packet.streamIndex == video.index else { return true }
                if run.isEmpty, packet.flags & 1 == 0 { overflow = true; return false }
                run.append(packet)
                if run.count > maxPackets { overflow = true; return false }
                if reached {
                    tail -= 1
                    return tail > 0
                }
                if let pts = videoSeconds(pts: packet.pts), pts >= seconds {
                    reached = true
                    return tail > 0
                }
                return true
            }
        } catch {
            return nil
        }
        guard reached, !overflow, isCancelled?() != true else { return nil }
        return run
    }

    func endSeek(_ token: UInt64, sourceClock: Double) {
        condition.lock(); defer { condition.unlock() }
        guard token == generation, !closed else { return }
        self.sourceClock = sourceClock
        seeking = false
        sourceRepositioning = false
        condition.broadcast()
    }

    /// Does not wait for a remote read or a disk operation. The host closes the Demuxer as usual,
    /// unblocking its reader; the worker then releases only its own unique FIFO directory.
    func close() {
        condition.lock()
        guard !closed else { condition.unlock(); return }
        closed = true
        generation &+= 1
        sourceEpoch &+= 1
        clearSourceMetadataLocked()
        let needsCleanup = !started
        condition.broadcast()
        condition.unlock()
        if needsCleanup { DispatchQueue.global(qos: .utility).async { try? self.fifo.close() } }
    }

    /// Lets a consumer waiting on an empty queue ask `keepsWaiting` again.
    func wakeConsumer() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    /// Consumes one packet on the consumer thread; only source EOF returns nil.
    ///
    /// - Parameters:
    ///   - isCurrent: Admission for the host generation that requested this packet.
    ///   - maximumWait: Optional empty-queue wait in seconds. Zero polls without waiting.
    ///   - keepsWaiting: Asked only while the queue is empty, so ending the wait never costs a packet.
    /// - Throws: `ReadError.idle` when the wait expires or `keepsWaiting` ends it before a packet arrives, without popping
    ///   the FIFO. Cancellation, seeks, closure and source failures remain distinct from idle.
    func read(
        isCurrent: @Sendable () -> Bool = { true },
        maximumWait: TimeInterval? = nil,
        keepsWaiting: @Sendable () -> Bool = { true }
    ) throws -> SoftwareStoredPacket? {
        condition.lock()
        let token = generation
        var waitStart: DispatchTime?
        var starvationLine: String?
        let deadline = maximumWait.map { Date(timeIntervalSinceNow: max(0, $0)) }
        var waitExpired = false
        while count == 0, !ended, failure == nil, !closed, !seeking,
              token == generation, isCurrent() {
            guard keepsWaiting() else {
                waitExpired = true
                break
            }
            if waitStart == nil {
                waitStart = .now()
                waitingConsumers += 1
                // Wake a parked producer so it can see the waiter at its next retune point.
                condition.broadcast()
            }
            if let deadline {
                if !condition.wait(until: deadline) {
                    waitExpired = true
                    break
                }
            } else {
                condition.wait()
            }
        }
        if let waitStart {
            waitingConsumers -= 1
            consumerWaitEvents &+= 1
            consumerBlockedSeconds += Double(DispatchTime.now().uptimeNanoseconds
                - waitStart.uptimeNanoseconds) / 1_000_000_000
            starvationLine = starvationLineLocked()
        }
        if closed { condition.unlock(); throw ReadError.closed }
        // Decide idle while holding the state lock. A readiness change after this point cannot
        // consume a packet: the consumer has not entered a FIFO operation yet.
        if waitExpired, count == 0, !ended, failure == nil, !seeking,
           token == generation, isCurrent() {
            condition.unlock()
            if let starvationLine { EngineLog.emit(starvationLine, category: .swPlayback) }
            throw ReadError.idle
        }
        let hadPackets = count > 0
        condition.unlock()
        if let starvationLine { EngineLog.emit(starvationLine, category: .swPlayback) }

        if hadPackets { beforeConsumerOperation?() }
        operations.lock()
        defer { operations.unlock() }
        condition.lock()
        guard !closed else { condition.unlock(); throw ReadError.closed }
        // Admission belongs to the HOST generation too. Capturing only our generation at read()
        // entry can let an old host iteration steal the first packet of a completed new seek.
        guard !seeking, token == generation, isCurrent() else {
            condition.unlock(); throw ReadError.interrupted
        }
        if count == 0 {
            let error = failure
            // Only the source's own end ends the stream. The wait above also stops for a reader
            // that is not current, and a seek can make it current again while this read waits for
            // `operations`, which a cache miss holds to empty the store: that store is about to
            // refill from the new position, and reading it as the end stopped playback at the
            // landing (a DVD seek past the first cell, whose time-map seek settles at once, hit it
            // in 7 of 8 runs).
            let sourceEnded = ended
            condition.unlock()
            if let error { throw error }
            guard sourceEnded else { throw ReadError.interrupted }
            return nil
        }
        var videoSkip = pendingVideoSkip.flatMap { $0.generation == token ? $0.records : nil } ?? 0
        condition.unlock()
        var packet: SoftwareStoredPacket
        // The video anchor's record lies after every skipped one, so the store cannot run dry here.
        repeat {
            guard let popped = try fifo.popRecord(Self.decodeRecord) else { throw ReadError.corruptFIFO }
            packet = popped
            guard videoSkip > 0 else { break }
            videoSkip -= 1
        } while packet.streamIndex == video.index
        // Equality parks the producer too. Reclaim an eligible consumed chunk at the exact ceiling,
        // otherwise it can remain asleep with unread packets until the queue drains completely.
        try fifo.trimConsumed(toByteBudget: max(0, byteBudget - 1))
        let state = fifo.snapshot
        condition.lock()
        defer { condition.unlock() }
        if pendingVideoSkip?.generation == token {
            pendingVideoSkip = videoSkip > 0 ? (token, videoSkip) : nil
        }
        guard !closed, !seeking, token == generation, isCurrent() else { throw ReadError.interrupted }
        copyDiskStateLocked(state)
        applyCacheTimingLocked()
        if packet.streamIndex == video.index {
            if cacheTiming != nil { packet.cacheTimingEpoch = sourceEpoch }
            if let seconds = cacheTiming?.seconds(position: packet.position, epoch: sourceEpoch)
                ?? (cacheTiming == nil ? videoSeconds(pts: packet.pts) : nil) {
                consumedVideoSeconds = seconds
            } else if cacheTiming != nil, !cacheTimingInvalid {
                // Old metadata can expire before its retained bytes. The render clock still
                // bounds elective read-ahead; it never fabricates coverage or a seek anchor.
                consumedVideoSeconds = sourceClock
            }
        }
        condition.broadcast()
        return packet
    }

    /// Reads one record lent by the store. With FFmpeg it lands straight in a padded decoder buffer;
    /// the standalone packet-cache scripts build without FFmpeg and take the plain copy.
    private static func decodeRecord(_ record: UnsafeRawBufferPointer) throws -> SoftwareStoredPacket {
        #if canImport(AetherLibavcodec)
        try SoftwareStoredPacket.decodeForDecoder(record)
        #else
        try SoftwareStoredPacket.decode(record)
        #endif
    }

    /// The audio point a hit at `seconds` restarts from: the latest one at least the decoder lead
    /// before the target, else the earliest one around the target (session start, after a gap).
    private func audioRestartPointLocked(for seconds: Double) -> Keyframe? {
        let usable = audioRestartPoints.filter {
            $0.seconds <= seconds + Self.audioRestartSpacing
                && seconds - $0.seconds <= Self.audioRestartMaximumLeadSeconds
        }
        return usable.filter { $0.seconds <= seconds - Self.audioRestartLeadSeconds }
            .max { $0.seconds < $1.seconds }
            ?? usable.min { $0.seconds < $1.seconds }
    }

    /// `bridgesAudioJitter` is for the published buffer position only (AE#1202). A cached seek and
    /// the producer's park keep the strict answer.
    private func frontierLocked(at seconds: Double? = nil, bridgesAudioJitter: Bool = false) -> Double? {
        guard !cacheTimingInvalid else { return nil }
        let clock = seconds ?? sourceClock
        let videoEnd: Double?
        if let presentationCoverage {
            videoEnd = presentationCoverage.frontierSeconds(containing: clock,
                timeBaseNumerator: video.numerator, timeBaseDenominator: video.denominator)
        } else {
            videoEnd = videoCoverage.frontierSeconds(containing: clock,
                timeBaseNumerator: video.numerator, timeBaseDenominator: video.denominator)
        }
        let audioEnd = audio.flatMap { stream in
            audioCoverage.frontierSeconds(containing: clock,
                timeBaseNumerator: stream.numerator, timeBaseDenominator: stream.denominator,
                bridgesTimestampJitter: bridgesAudioJitter)
        }
        return SoftwarePacketCoverage.combinedFrontier(
            video: videoEnd, audio: audioEnd, requiresAudio: audio != nil)
    }

    /// The playhead in a stream's ticks, rounded down so a prune never reaches past it.
    ///
    /// #613: coverage keeps its history behind the playhead for backward cached seeks, so a long
    /// session fills the range cap. A full coverage used to stop describing new packets (duration
    /// model) or invalidate itself (successor model), which left every frontier after the cap nil.
    /// Forgetting what lies wholly behind the playhead instead costs a backward cached seek into that
    /// history, which then goes cold.
    private func playheadTick(_ stream: Stream) -> Int64? {
        guard stream.numerator > 0, stream.denominator > 0 else { return nil }
        let ticks = (sourceClock * Double(stream.denominator) / Double(stream.numerator))
            .rounded(.down)
        guard ticks.isFinite, ticks > -9.0e18, ticks < 9.0e18 else { return nil }
        return Int64(ticks)
    }

    private func clearSourceMetadataLocked() {
        count = 0; bytes = 0; residentBytes = 0
        ended = false; failure = nil; failureOrigin = .none
        failedAt = nil; resumeAttempts = 0
        videoCoverage.reset(); audioCoverage.reset(); presentationCoverage?.reset()
        storedVideoSeconds = nil; consumedVideoSeconds = nil
        keyframes.removeAll(keepingCapacity: true)
        audioRestartPoints.removeAll(keepingCapacity: true)
        pendingVideoSkip = nil
        residency = SoftwarePacketResidency()
        timingResidency = SoftwarePacketResidency(); cacheTimingInvalid = false; calibrationPressure = false
    }

    private func audioSeconds(pts: Int64) -> Double? {
        guard let audio, pts != Int64.min, audio.numerator > 0, audio.denominator > 0 else { return nil }
        let seconds = Double(pts) * Double(audio.numerator) / Double(audio.denominator)
        return seconds.isFinite ? seconds : nil
    }

    /// Presentation seconds of a stored packet, or nil when this stream cannot express them.
    private func videoSeconds(pts: Int64) -> Double? {
        guard pts != Int64.min, video.numerator > 0, video.denominator > 0 else { return nil }
        let seconds = Double(pts) * Double(video.numerator) / Double(video.denominator)
        return seconds.isFinite ? seconds : nil
    }

    private func copyDiskStateLocked(_ state: SoftwarePacketDiskFIFO.Snapshot) {
        count = state.count
        bytes = state.byteCount
        residentBytes = state.residentByteCount
        if let floor = state.oldestRetainedChunkID {
            keyframes.removeAll { $0.cursor.chunkID < floor }
            audioRestartPoints.removeAll { $0.cursor.chunkID < floor }
            residency.evict(before: floor)
            timingResidency.evict(before: floor)
            cacheTiming?.evict(before: floor, epoch: sourceEpoch)
        } else {
            keyframes.removeAll(keepingCapacity: true)
            audioRestartPoints.removeAll(keepingCapacity: true)
        }
    }

    private func produce() {
        // AE#519: a started producer is latency-critical by construction. Nothing is stored for
        // this epoch yet, and both entry reasons, cold start and a seek landing, have the consumer
        // waiting on the first packet it delivers.
        applyProducerQoS(QOS_CLASS_USER_INITIATED, reservoir: nil, waiting: 0)
        defer { try? fifo.close() }
        while true {
            condition.lock()
            var asksAgain: Error?
            while !closed && !resetPending && (sourceRepositioning || ended || failure != nil || shouldParkLocked()) {
                producerParked = true
                if let wait = secondsUntilResumeLocked() {
                    if wait <= 0 { asksAgain = failure; break }
                    // The store drains meanwhile and that shortens the wait, so look again now and then.
                    _ = condition.wait(until: Date(timeIntervalSinceNow: min(wait, 0.5)))
                } else {
                    condition.wait()
                }
            }
            producerParked = false
            if closed { condition.unlock(); return }
            if asksAgain != nil {
                failure = nil; failureOrigin = .none; failedAt = nil
                resumeAttempts += 1
            }
            let attempt = resumeAttempts
            let token = sourceEpoch
            let reset = resetPending
            let reservoir = reservoirSecondsLocked()
            let waiting = waitingConsumers
            condition.unlock()
            // Both a packet boundary and a park wake are cheap and are points where the answer can
            // have changed. A parked producer costs nothing in any class, so nothing is lost by
            // only deciding here.
            retuneProducerQoS(reservoir: reservoir, waiting: waiting)

            if reset {
                operations.lock()
                do {
                    try fifo.reset()
                    condition.lock()
                    if token == sourceEpoch { resetPending = false }
                    condition.broadcast()
                    condition.unlock()
                } catch { recordFailure(error, token: token, origin: .storage) }
                operations.unlock()
                continue
            }

            if let asksAgain {
                resumeRead(after: asksAgain, attempt: attempt, stored: reservoir, token: token)
                continue
            }

            autoreleasepool {
                producePacket(token: token)
            }
        }
    }

    /// Seconds until the source is asked again after a failed read, nil when it is not: nothing is
    /// stored to play meanwhile, the failure was not the source's, or its keys are missing.
    private func secondsUntilResumeLocked() -> TimeInterval? {
        guard resumeSource != nil, let failure, failureOrigin == .sourceRead, let failedAt,
              !sourceRepositioning, count > 0, resume.aimPTS != nil,
              resumeAttempts < SoftwareSourceResume.maximumTries,
              !isFinalFailure(failure) else { return nil }
        let passed = Double(DispatchTime.now().uptimeNanoseconds - failedAt.uptimeNanoseconds) / 1_000_000_000
        return resumeDelay(resumeAttempts, reservoirSecondsLocked()) - passed
    }

    /// One more try at a source whose read failed (AE#1497). The packets stored so far keep playing.
    /// The reader starts its reconnect ladder anew for it, and a
    /// consumer that runs dry meanwhile waits for it like in any other outage.
    private func resumeRead(after error: Error, attempt: Int, stored: Double?, token: UInt64) {
        guard let resumeSource, let aim = resume.aimPTS else { return }
        let isCurrent: @Sendable () -> Bool = { [self] in
            condition.lock(); defer { condition.unlock() }
            return token == sourceEpoch && !closed && !sourceRepositioning
        }
        EngineLog.emit("[SWCache] source read failed, asking again (try \(attempt), "
                       + "\(stored.map { String(format: "%.1f", $0) } ?? "?")s stored)", category: .swPlayback)
        guard resumeSource(aim, isCurrent) else {
            recordFailure(error, token: token, origin: .sourceRead)
            return
        }
        resumedAfter = error
        resume.beginResume()
    }

    private func producePacket(token: UInt64) {
        var failureOrigin: FailureOrigin = .sourceRead
        do {
            let packet = try readSource { [self] in
                condition.lock(); defer { condition.unlock() }
                return token == sourceEpoch && !closed && !sourceRepositioning
            }
            guard let packet else {
                condition.lock()
                if token == sourceEpoch, !sourceRepositioning, !closed {
                    presentationCoverage?.finish()
                    ended = true
                }
                condition.broadcast()
                condition.unlock()
                return
            }
            switch resume.admit(packet, epoch: token) {
            case .store: break
            case .drop: return
            case .landedPastEnd:
                EngineLog.emit("[SWCache] source came back behind the last stored picture", category: .swPlayback)
                throw resumedAfter ?? ReadError.interrupted
            }
            failureOrigin = .envelope
            let recordBytes = packet.encodedByteCount
            operations.lock()
            condition.lock()
            let valid = token == sourceEpoch && !closed && !sourceRepositioning
            condition.unlock()
            if valid {
                do {
                    let recordReservation = min(byteBudget, recordBytes)
                        + min(8, byteBudget - min(byteBudget, recordBytes))
                    try fifo.trimConsumed(toByteBudget: byteBudget - recordReservation)
                    let cursor = try fifo.append(encoding: packet)
                    let state = fifo.snapshot
                    resume.noteStored(packet, epoch: token)
                    if packet.streamIndex == video.index {
                        cacheTiming?.append(packet, cursor: cursor, epoch: token)
                    }
                    condition.lock()
                    if token == sourceEpoch, !closed, !sourceRepositioning {
                        copyDiskStateLocked(state)
                        resumeAttempts = 0
                        if forwardOnly {
                            if packet.streamIndex == video.index, let seconds = videoSeconds(pts: packet.pts) {
                                storedVideoSeconds = seconds
                            }
                        } else {
                            if (packet.streamIndex == video.index && cacheTiming == nil) || packet.streamIndex == audio?.index {
                                let stream = packet.streamIndex == video.index ? video : audio!
                                residency.insert(chunkID: cursor.chunkID, pts: packet.pts,
                                    duration: packet.duration, numerator: stream.numerator,
                                    denominator: stream.denominator, isVideo: packet.streamIndex == video.index)
                            }
                            if packet.streamIndex == video.index, cacheTiming == nil {
                                if presentationCoverage != nil {
                                    if presentationCoverage?.isFull == true, let tick = playheadTick(video) {
                                        presentationCoverage?.prune(before: tick)
                                    }
                                    presentationCoverage?.insert(pts: packet.pts)
                                } else {
                                    if videoCoverage.isFull, let tick = playheadTick(video) {
                                        videoCoverage.prune(before: tick)
                                    }
                                    videoCoverage.insert(pts: packet.pts, duration: packet.duration)
                                }
                                if let seconds = videoSeconds(pts: packet.pts) { storedVideoSeconds = seconds }
                                if packet.flags & 1 != 0, let seconds = videoSeconds(pts: packet.pts) {
                                    keyframes.append(Keyframe(seconds: seconds, cursor: cursor))
                                    if keyframes.count > maximumKeyframes {
                                        keyframes.removeFirst(min(1024, keyframes.count))
                                    }
                                }
                            } else if let audio, packet.streamIndex == audio.index {
                                if audioCoverage.isFull, let tick = playheadTick(audio) {
                                    audioCoverage.prune(before: tick)
                                }
                                audioCoverage.insert(pts: packet.pts, duration: packet.duration, byteCount: packet.bytes.count)
                                // A key flag is the restart contract: libavformat sets it on every
                                // packet of an intra-only codec, and TrueHD only on a major sync.
                                if packet.flags & 1 != 0, let seconds = audioSeconds(pts: packet.pts),
                                   audioRestartPoints.last.map({ abs(seconds - $0.seconds) >= Self.audioRestartSpacing }) ?? true {
                                    audioRestartPoints.append(Keyframe(seconds: seconds, cursor: cursor))
                                    if audioRestartPoints.count > maximumKeyframes {
                                        audioRestartPoints.removeFirst(min(1024, audioRestartPoints.count))
                                    }
                                }
                            }
                        }
                    }
                    applyCacheTimingLocked()
                    condition.broadcast()
                    condition.unlock()
                } catch { recordFailure(error, token: token, origin: .storage) }
            }
            operations.unlock()
        } catch { recordFailure(error, token: token, origin: failureOrigin) }
    }

    /// Only bounded metadata work under condition; parser and media I/O have already finished.
    private func applyCacheTimingLocked() {
        guard !closed, !sourceRepositioning, !resetPending, let cacheTiming else { return }
        let batch = cacheTiming.drain(epoch: sourceEpoch)
        if calibrationPressure != batch.calibrationPressure {
            calibrationPressure = batch.calibrationPressure
            condition.broadcast()
        }
        if let floor = batch.oldestUsableChunk {
            keyframes.removeAll { $0.cursor.chunkID < floor }
            timingResidency.evict(before: floor)
        }
        if batch.invalid {
            cacheTimingInvalid = true
            keyframes.removeAll(keepingCapacity: true)
            videoCoverage.reset(); presentationCoverage?.reset()
            storedVideoSeconds = nil; consumedVideoSeconds = nil
            return
        }
        guard !cacheTimingInvalid else { return }
        for record in batch.records {
            timingResidency.insert(chunkID: record.cursor.chunkID, pts: record.pts,
                duration: record.duration, numerator: video.numerator,
                denominator: video.denominator, isVideo: true)
            if presentationCoverage != nil {
                if presentationCoverage?.isFull == true, let tick = playheadTick(video) {
                    presentationCoverage?.prune(before: tick)
                }
                presentationCoverage?.insert(pts: record.pts)
            } else {
                if videoCoverage.isFull, let tick = playheadTick(video) { videoCoverage.prune(before: tick) }
                videoCoverage.insert(pts: record.pts, duration: record.duration)
            }
            if let seconds = videoSeconds(pts: record.pts) {
                storedVideoSeconds = seconds
                if record.key {
                    keyframes.append(Keyframe(seconds: seconds, cursor: record.cursor))
                    if keyframes.count > maximumKeyframes { keyframes.removeFirst(min(1024, keyframes.count)) }
                }
            }
        }
    }

    private func shouldParkLocked() -> Bool {
        // One source record can cross the budget. A consumed active chunk cannot be deleted before
        // cursor rollover, so residency also includes bounded protected chunk slack (not an
        // unbounded batch). Unknown time coverage is never guessed from bitrate.
        guard count > 0 else { return false }
        // Keep the unqualified GOP available to the decoder even when the source outruns it.
        // An empty reservoir always reads again: a very long GOP cannot deadlock qualification.
        if calibrationPressure { return true }
        if residentBytes >= byteBudget { return true }
        // The forward limit is measured on the RESERVOIR, from the packet the consumer last took
        // to the newest one stored, because that is what the producer is actually building and it
        // is knowable from two timestamps. The coverage frontier answers a stricter question (is
        // this stretch continuously playable) and returns nothing at all once a hole or one late
        // presentation timestamp invalidates it; keyed on that alone, the seconds limit stopped
        // existing there and only the disk budget still bounded the read-ahead. Measured on a
        // 10 s window: 283 packets read with clean timestamps, 1316 with a single late one, which
        // in a session is the difference between a window and the whole file.
        if let reservoir = reservoirSecondsLocked(), reservoir >= forwardSeconds { return true }
        return frontierLocked().map { $0 - sourceClock >= forwardSeconds } ?? false
    }

    private func recordFailure(_ error: Error, token: UInt64, origin: FailureOrigin) {
        condition.lock(); defer { condition.unlock() }
        guard token == sourceEpoch, !closed else { return }
        failure = error
        failureOrigin = origin
        failedAt = .now()
        resetPending = false
        condition.broadcast()
    }

    /// Seconds of video the producer has built ahead of the consumer: from the packet the consumer
    /// last took out of the store to the newest one put into it. nil when no stored timestamp can
    /// express it, which is a reason to stay responsive, never a reason to relax.
    ///
    /// AE#1053: these are raw source timestamps, upstream of the live fold, so a PTS seam between the
    /// two packets reads as a reservoir the producer could never have built. A +347 s spike parked the
    /// producer until the consumer had eaten everything stored before it, and the audio lead drained
    /// to 0.3 s on the way. On a forward-only source a distance past any reachable fill is a seam, which
    /// nothing here can measure. A VOD cache keeps its history, so a cached seek back legitimately leaves
    /// more stored than the window, and there the old reading stands.
    private func reservoirSecondsLocked() -> Double? {
        guard let stored = storedVideoSeconds else { return nil }
        let seconds = stored - (consumedVideoSeconds ?? sourceClock)
        guard seconds.isFinite else { return nil }
        if forwardOnly, abs(seconds) >= forwardSeconds + LiveTimelineFold.thresholdSeconds { return nil }
        return max(0, seconds)
    }

    /// AE#519: the producer may only drop to the efficiency class while the consumer provably
    /// cannot reach it. Two facts decide it, and both fail closed: a consumer parked in `read()` is
    /// waiting on this producer right now, and a reservoir that cannot be expressed in seconds is
    /// not a deep one. The depth rule is what keeps the inversion window from opening at all, rather
    /// than reacting once a consumer is already blocked: the boost lands when the reserve is down to
    /// a quarter of the window, which is still many seconds of playback away from a dry store.
    ///
    /// The two depths differ on purpose. A single threshold retunes once per packet for as long as a
    /// source sits on it, and each retune is a `pthread` call and a log line; with this band the
    /// reserve has to drain a quarter of the window to change the answer.
    static func producerMayRelax(currentlyRelaxed: Bool, consumersWaiting: Int,
                                 reservoirSeconds: Double?, forwardSeconds: Double) -> Bool {
        guard consumersWaiting == 0 else { return false }
        guard let reservoirSeconds, reservoirSeconds.isFinite else { return false }
        let depth = currentlyRelaxed
            ? boostReservoirSeconds(forwardSeconds: forwardSeconds)
            : relaxReservoirSeconds(forwardSeconds: forwardSeconds)
        return reservoirSeconds >= depth
    }

    /// Half the forward window. The steady state sits just under the window (the producer parks AT
    /// it and the consumer drains it), so a source that keeps up stays in the efficiency class.
    static func relaxReservoirSeconds(forwardSeconds: Double) -> Double {
        guard forwardSeconds.isFinite, forwardSeconds > 0 else { return .infinity }
        return max(2, forwardSeconds * 0.5)
    }

    /// A quarter of the window: the depth at which a relaxed producer becomes responsive again.
    static func boostReservoirSeconds(forwardSeconds: Double) -> Double {
        guard forwardSeconds.isFinite, forwardSeconds > 0 else { return .infinity }
        return max(1, forwardSeconds * 0.25)
    }

    private func retuneProducerQoS(reservoir: Double?, waiting: Int) {
        let relax = Self.producerMayRelax(currentlyRelaxed: producerQoS == QOS_CLASS_UTILITY,
                                          consumersWaiting: waiting, reservoirSeconds: reservoir,
                                          forwardSeconds: forwardSeconds)
        applyProducerQoS(relax ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED,
                         reservoir: reservoir, waiting: waiting)
    }

    private func applyProducerQoS(_ requested: qos_class_t, reservoir: Double?, waiting: Int) {
        guard requested != producerQoS else { return }
        producerQoS = requested
        pthread_set_qos_class_self_np(requested, 0)
        condition.lock(); reportedProducerQoS = requested; condition.unlock()
        // Read the class back: a thread opted out of the QoS system keeps the old one silently, and
        // then the whole mechanism is a no-op that still looks configured.
        EngineLog.emit(
            "[SWReadAhead] producer qos -> \(QoSClass.name(requested)) "
            + "(now=\(QoSClass.name(qos_class_self())) "
            + "reservoir=\(reservoir.map { String(format: "%.1f", $0) } ?? "n/a")s "
            + "relax=\(String(format: "%.1f", Self.relaxReservoirSeconds(forwardSeconds: forwardSeconds)))s "
            + "boost=\(String(format: "%.1f", Self.boostReservoirSeconds(forwardSeconds: forwardSeconds)))s "
            + "waiting=\(waiting))",
            category: .swPlayback
        )
    }

    /// Consumer starvation is the observable for "the source cannot keep up", and it is the same
    /// window in which the producer must not be elective. Rate-limited to one line a second, and
    /// returned rather than emitted: the caller holds `condition` and the handler formats, redacts
    /// and locks on its own side.
    private func starvationLineLocked() -> String? {
        let now = DispatchTime.now()
        if let last = lastStarvationLog,
           now.uptimeNanoseconds - last.uptimeNanoseconds < 1_000_000_000 { return nil }
        lastStarvationLog = now
        return "[SWReadAhead] consumer starved: waits=\(consumerWaitEvents) "
            + "blocked=\(String(format: "%.2f", consumerBlockedSeconds))s "
            + "reservoir=\(reservoirSecondsLocked().map { String(format: "%.1f", $0) } ?? "n/a")s "
            + "qos=\(QoSClass.name(reportedProducerQoS))"
    }
}

/// Constant-size summaries per retained disk chunk, never per packet. The cumulative discarded
/// high-water marks also cover reordered PTS: clipping at the first packet in the new chunk alone
/// could otherwise claim an evicted B picture or audio packet still exists. Metadata pressure may
/// conservatively shorten a displayed range; it never changes disk retention or seek policy.
struct SoftwarePacketResidency: Sendable {
    private struct Chunk: Sendable {
        let id: UInt64
        var videoEnd = -Double.infinity
        var audioEnd = -Double.infinity
    }
    private var chunks: [Chunk] = []
    private(set) var videoFloor = -Double.infinity
    private(set) var audioFloor = -Double.infinity
    private let maximumChunks: Int

    init(maximumChunks: Int = 4096) { self.maximumChunks = max(1, maximumChunks) }

    mutating func insert(chunkID: UInt64, pts: Int64, duration: Int64,
                         numerator: Int32, denominator: Int32, isVideo: Bool) {
        if chunks.last?.id != chunkID {
            if chunks.count == maximumChunks { discardFirst(1) }
            chunks.append(Chunk(id: chunkID))
        }
        // A successor-duration video with no packet duration still excludes the evicted PTS.
        let (end, overflow) = pts.addingReportingOverflow(max(1, duration))
        let seconds: Double
        if pts == Int64.min || overflow || numerator <= 0 || denominator <= 0
            || Int64(exactly: Double(end)) != end {
            seconds = .infinity // unknown discarded timestamps cannot prove later residency
        } else {
            seconds = Double(end) * Double(numerator) / Double(denominator)
        }
        let index = chunks.count - 1
        if isVideo { chunks[index].videoEnd = max(chunks[index].videoEnd, seconds) }
        else { chunks[index].audioEnd = max(chunks[index].audioEnd, seconds) }
    }

    mutating func evict(before chunkID: UInt64) {
        discardFirst(chunks.prefix { $0.id < chunkID }.count)
    }

    private mutating func discardFirst(_ count: Int) {
        guard count > 0 else { return }
        for chunk in chunks.prefix(count) {
            videoFloor = max(videoFloor, chunk.videoEnd)
            audioFloor = max(audioFloor, chunk.audioEnd)
        }
        chunks.removeFirst(count)
    }
}
