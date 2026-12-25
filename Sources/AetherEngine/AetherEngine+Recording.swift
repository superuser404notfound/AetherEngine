import Foundation
import AetherLibavcodec
import AetherLibavutil

public extension AetherEngine {

    /// Records the currently playing live stream to `url`, fed from the connection this session
    /// already holds, so no second connection to the origin is opened. That is what makes the
    /// feature usable on IPTV, where a provider plan commonly caps an account at 1 to 3 simultaneous
    /// connections and a second connection knocks the viewer off the channel.
    ///
    /// The recording is a stream copy of the SOURCE packets into MPEG-TS, taken before any audio
    /// bridging: a TrueHD or DTS channel records its original audio even while playback is listening
    /// to a bridged FLAC rendition. Nothing is decoded and nothing is re-encoded. Writing starts at
    /// the first video keyframe after this call, so the file opens on a decodable picture.
    ///
    /// It follows the source rather than the playhead, so pausing or scrubbing inside the DVR window
    /// does not interrupt it.
    ///
    /// Throws for a condition the host can act on before anything is written: a session that is not
    /// live, a route with no engine-owned byte path (`.remoteBypass`), a recording already running,
    /// or a path that cannot be created. Anything that can only be discovered while writing arrives
    /// through `$recordingState` as `.failed`, never through both.
    func startRecording(to url: URL) async throws {
        try await startRecording(to: url, replayFrom: nil)
    }

    /// Records the live stream to `url` from `from`, a point behind the live edge on the session
    /// axis (`currentTime`, `seekableLiveRange`), and then on live (AE#1257).
    ///
    /// The file starts at the video keyframe at or before `from` (any packet on an audio-only
    /// channel) and continues live with no gap and no repeated packet. Everything else is the
    /// contract of `startRecording(to:)`. It is a stream copy of the source packets into MPEG-TS.
    ///
    /// It needs `LoadOptions.recordingLookbackSeconds`, which keeps that much of the source on disk.
    /// A `from` the lookback no longer holds throws `RecordingFailure.lookbackUnavailable` with the
    /// earliest point it does hold. A `from` at or past the newest packet starts like
    /// `startRecording(to:)`.
    func startRecording(to url: URL, from: Double) async throws {
        try await startRecording(to: url, replayFrom: from)
    }
}

extension AetherEngine {

    private func startRecording(to url: URL, replayFrom from: Double?) async throws {
        // The previous file is still being finalized off the main actor; it may be this path. The wait
        // suspends, so a stop or a new load can run inside it (audit FEA-106): either one retires this
        // start, which would otherwise install a writer the host had already stopped, or one on the
        // channel that replaced the one it was asked for.
        let generation = loadGeneration
        let stopSerial = recordingStopSerial
        await recordingFinish?.value
        guard loadGeneration == generation, recordingStopSerial == stopSerial else {
            throw CancellationError()
        }
        if case .recording(let progress) = recordingState {
            throw RecordingFailure.alreadyRecording(progress.url)
        }
        guard isLive else { throw RecordingFailure.notLive }

        let route = videoRoute
        guard route == .loopback || route == .software else {
            throw RecordingFailure.unsupportedRoute(route)
        }
        guard let host = currentRecordingHost() else {
            throw RecordingFailure.unsupportedRoute(route)
        }

        let descriptors = host.recordingStreamDescriptors()
        let onFailure = makeRecordingFailureHandler()
        let writer: LiveRecordingWriter
        do {
            writer = try host.recordingTap.install({
                try LiveRecordingWriter(url: url, streams: descriptors,
                                        ceilingBytes: Self.recordingQueueCeilingBytes,
                                        onFailure: onFailure)
            }, replayFromSourceSeconds: from.map { recordingSourceSeconds(forSession: $0) })
        } catch let miss as LiveRecordingTap.LookbackMiss {
            throw RecordingFailure.lookbackUnavailable(
                earliestSessionSeconds: miss.earliestSourceSeconds.map { recordingSessionSeconds(forSource: $0) })
        }

        activeRecording = writer
        activeRecordingHost = host
        host.setRecordingSink(writer)
        recordingState = .recording(RecordingProgress(url: url,
                                                      startedAt: Date(),
                                                      bytesWritten: 0,
                                                      durationSeconds: 0))
        startRecordingProgressTimer()

        EngineLog.emit(
            "[Recording] started route=\(route.rawValue) streams=\(descriptors.count) "
            + (from.map { String(format: "from=%.3f ", $0) } ?? "")
            + "url=\(url.lastPathComponent)",
            category: .session
        )
    }

    /// Ends the recording and closes the file. Idempotent, and a no-op when nothing is recording.
    public func stopRecording() async {
        recordingStopSerial &+= 1
        endRecordingIfRunning(reason: .stoppedByHost)
        await recordingFinish?.value
    }
}

extension AetherEngine {

    /// Ceiling for the recording handoff queue.
    ///
    /// Sized against the two real failure directions: too small and an ordinary disk hiccup ends a
    /// recording that would have recovered, too large and a genuinely dead disk buffers minutes of
    /// video in RAM before anyone notices. 16 MiB is roughly four seconds at a 32 Mbit/s live
    /// bitrate, the top of what the engine's live paths carry, and is bounded RAM a tvOS session can
    /// afford. Pinned by `LiveRecordingCeilingTests`; a retune is a deliberate two-file edit.
    static let recordingQueueCeilingBytes = 16 * 1024 * 1024

    /// How often a running recording republishes its progress. Not per packet: a host binding a
    /// label to a per-packet publisher would re-render thousands of times a second.
    static let recordingProgressInterval: TimeInterval = 1.0

    /// The route component that owns the demux loop right now, or nil.
    ///
    /// `.remoteBypass` has neither, which is the whole reason `startRecording` refuses it: there is
    /// no engine-owned byte path to tap.
    func currentRecordingHost() -> LiveRecordingHost? {
        #if DEBUG
        if let override = _testRecordingHostOverride { return override }
        #endif
        if let producer = nativeVideoSession?.producer {
            return producer
        }
        if let software = softwareHost {
            return software
        }
        return nil
    }

    /// Ends a running recording, if any, for a reason that is not a failure. Idempotent.
    ///
    /// Audit REC-1: the writer drains up to the queue ceiling to disk and writes the trailer, which
    /// used to run right here on the main actor. It runs detached now, and `.ended` is published
    /// once it is done, because `.ended` promises a closed, playable file. A recording started in
    /// the meantime owns the state, so the late `.ended` of this one is dropped.
    ///
    /// Audit FEA-105: when the writer was already tearing itself down (the queue ceiling, a write
    /// error), the writer's own failure report is ignored here because this call released the
    /// recording first, so the failure it returns is what gets published instead of `.ended`.
    func endRecordingIfRunning(reason: RecordingEndReason) {
        guard let writer = activeRecording else { return }
        (activeRecordingHost as? LiveRecordingHost)?.setRecordingSink(nil)
        activeRecordingHost = nil
        activeRecording = nil
        stopRecordingProgressTimer()
        let generation = recordingGeneration
        let previous = recordingFinish
        recordingFinish = Task { [weak self] in
            await previous?.value
            let failure = await BlockingWork.detached(priority: .utility) { writer.finish(reason: reason) }.value
            guard let self, self.recordingGeneration == generation else { return }
            if let failure {
                self.recordingState = .failed(failure)
                EngineLog.emit("[Recording] failed: \(failure)", category: .session)
            } else {
                self.recordingState = .ended(reason)
            }
        }
    }

    /// The writer's failure callback, bound to the recording it is built for. The writer reports
    /// from its teardown queue after draining and writing the trailer, so the report of a recording
    /// that has already ended can land after the next one started (a zap with auto-record). Without
    /// the binding it ended that next recording, unfinalized, with the previous one's reason
    /// (audit CORE-5).
    func makeRecordingFailureHandler() -> @Sendable (RecordingFailure) -> Void {
        recordingGeneration &+= 1
        let generation = recordingGeneration
        return { [weak self] failure in
            Task { @MainActor in self?.recordingDidFail(failure, generation: generation) }
        }
    }

    /// Called from the writer's failure callback, already hopped to the main actor.
    func recordingDidFail(_ failure: RecordingFailure, generation: UInt64) {
        guard activeRecording != nil, generation == recordingGeneration else {
            EngineLog.emit("[Recording] failure of an earlier recording ignored: \(failure)",
                           category: .session)
            return
        }
        (activeRecordingHost as? LiveRecordingHost)?.setRecordingSink(nil)
        activeRecordingHost = nil
        activeRecording = nil
        stopRecordingProgressTimer()
        recordingState = .failed(failure)
        EngineLog.emit("[Recording] failed: \(failure)", category: .session)
    }

    func startRecordingProgressTimer() {
        stopRecordingProgressTimer()
        let timer = Timer(timeInterval: Self.recordingProgressInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.publishRecordingProgress() }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordingProgressTimer = timer
    }

    func stopRecordingProgressTimer() {
        recordingProgressTimer?.invalidate()
        recordingProgressTimer = nil
    }

    /// AE#1257: the session axis `startRecording(to:from:)` takes, as the source pts the tap sees.
    /// Loopback shows `source - playlistShift + liveSessionShift`; the software route has its own
    /// anchor and `LiveFoldAxis`. On loopback the lookback ring clears at every seam, so one mapping holds for
    /// all of it. On the software route a short forward jump stays in the ring, and the axis knows both sides.
    func recordingSourceSeconds(forSession seconds: Double) -> Double {
        if videoRoute == .software, let host = softwareHost { return host.recordingSourceSeconds(forSession: seconds) }
        return seconds - liveSessionShiftSeconds + recordingProducerShiftSeconds
    }

    func recordingSessionSeconds(forSource seconds: Double) -> Double {
        if videoRoute == .software, let host = softwareHost {
            return host.recordingSessionSeconds(forSource: seconds) ?? seconds
        }
        return seconds - recordingProducerShiftSeconds + liveSessionShiftSeconds
    }

    /// The running producer's shift (review finding 4). `playlistShiftSeconds` follows the playhead
    /// and lags behind a seam the producer already crossed, while the ring always holds the
    /// producer's newest axis. Through the lagging shift, a `from` before that seam mapped past the
    /// ring's newest packet and silently started at the edge instead of throwing.
    private var recordingProducerShiftSeconds: Double {
        #if DEBUG
        if let override = _testProducerShiftOverride { return override }
        #endif
        return nativeVideoSession?.playlistShiftSeconds ?? playlistShiftSeconds
    }

    func publishRecordingProgress() {
        guard let writer = activeRecording,
              case .recording(let previous) = recordingState else { return }
        let next = RecordingProgress(url: previous.url,
                                     startedAt: previous.startedAt,
                                     bytesWritten: writer.bytesWritten,
                                     durationSeconds: Date().timeIntervalSince(previous.startedAt)
                                        + writer.lookbackSpanSeconds)
        // Assign only on a real change, so an idle recording does not churn Combine.
        guard next != previous else { return }
        recordingState = .recording(next)
    }
}

#if DEBUG
extension AetherEngine {

    /// Test-only: set the live route without loading a source, so the recording guards can be
    /// exercised without a live origin.
    func _testSetLiveRoute(isLive: Bool, route: VideoRoute) {
        self.isLive = isLive
        self.videoRoute = route
    }

    /// Test-only stand-in for a route that owns a demux loop. Returns one synthetic video stream,
    /// which is the same shape `LiveRecordingWriterTests` builds.
    final class TestRecordingHost: LiveRecordingHost {
        // nonisolated: the class is main-actor isolated through LiveRecordingHost, but deinit is
        // not, and it is where the parameters are freed.
        nonisolated(unsafe) private let parameters: UnsafeMutablePointer<AVCodecParameters>
        private(set) var installedSink: LiveRecordingSink?

        init() {
            let p = avcodec_parameters_alloc()!
            p.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            p.pointee.codec_id = AV_CODEC_ID_H264
            p.pointee.width = 640
            p.pointee.height = 360
            parameters = p
        }

        deinit {
            var p: UnsafeMutablePointer<AVCodecParameters>? = parameters
            avcodec_parameters_free(&p)
        }

        func recordingStreamDescriptors() -> [RecordingStreamDescriptor] {
            [RecordingStreamDescriptor(sourceStreamIndex: 0,
                                       timeBaseNum: 1, timeBaseDen: 90000,
                                       codecParameters: parameters, isVideo: true)]
        }

        func setRecordingSink(_ sink: LiveRecordingSink?) {
            installedSink = sink
            recordingTap.setSink(sink)
        }

        nonisolated let recordingTap = LiveRecordingTap()
    }

    /// Test-only: runs the real `startRecording` path against a stub route, so a lifecycle test
    /// exercises production code rather than a parallel implementation.
    func _testStartRecordingWithStubHost(to url: URL, host: TestRecordingHost,
                                         ceilingBytes: Int = AetherEngine.recordingQueueCeilingBytes) throws {
        _testSetLiveRoute(isLive: true, route: .loopback)
        let writer = try LiveRecordingWriter(
            url: url,
            streams: host.recordingStreamDescriptors(),
            ceilingBytes: ceilingBytes,
            onFailure: makeRecordingFailureHandler()
        )
        activeRecording = writer
        activeRecordingHost = host
        host.setRecordingSink(writer)
        recordingState = .recording(RecordingProgress(url: url,
                                                      startedAt: Date(),
                                                      bytesWritten: 0,
                                                      durationSeconds: 0))
    }
}
#endif
