import Foundation
import AVFoundation
import CoreMedia
import QuartzCore

/// Audio output via AVSampleBufferAudioRenderer + AVSampleBufferRenderSynchronizer. The synchronizer is the
/// **master clock** for the whole player: video frames check synchronizer.currentTime() to decide presentation.
final class AudioOutput: @unchecked Sendable {

    let renderer: AVSampleBufferAudioRenderer
    let synchronizer: AVSampleBufferRenderSynchronizer

    /// AE#395: the renderers' axis. Every time this object takes or returns is on the source axis;
    /// the conversion happens here, at the renderer and synchronizer calls, and in the video renderer
    /// that shares this timeline.
    let timeline = RendererTimeline()

    private let lock = NSLock()
    /// Explicit host pause owns every clock write, including stale feeder work that carries no
    /// command revision. Buffering pauses leave this intent alone. Guarded by `lock`.
    private var playbackEnabled = true
    @MainActor private var attachedVideoLayer: AVSampleBufferDisplayLayer?
    @MainActor private var videoLayerRemovalTask: Task<Void, Never>?

    /// External clock commands retire queued arm corrections. Compared under the same lock as
    /// the rate change so a later feeder rebuffer pause cannot be overwritten by a stale correction.
    /// Preroll completion belongs to its initiating command and does not advance this revision.
    private var _clockCommandRevision: UInt64 = 0
    var clockCommandRevision: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _clockCommandRevision
    }

    /// AE#464: the host's audio presentation offset, applied to every buffer on its way into the
    /// renderer. Guarded because the host writes it from the main actor while the demux thread reads
    /// it in `enqueue`.
    private var presentationOffset: CMTime = .zero

    /// One line per offset change, not per buffer. Reset by `setPresentationOffset`.
    private var loggedOffsetInEffect = false

    /// Audit DEC-106: retired by every `flush()` and `stop()`, under `lock`. A feed loop reads it before
    /// it reads a packet and enqueues through `enqueue(sampleBuffer:ifEpoch:)`, which compares under the
    /// same lock, so a buffer decided on before a seek's flush can no longer land after it.
    private var _epoch: UInt64 = 0
    var epoch: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _epoch
    }

    init(outputLatency: @escaping @Sendable () -> Double? = AudioOutput.sessionOutputLatency) {
        self.outputLatency = outputLatency
        AudioRouteDescription.routeCache.refresh()
        renderer = AVSampleBufferAudioRenderer()
        synchronizer = AVSampleBufferRenderSynchronizer()
        synchronizer.addRenderer(renderer)

        // Spatial audio for AirPods Pro/Max and HomePod: renderer spatializes multichannel when system-enabled.
        renderer.allowedAudioSpatializationFormats = .multichannel

        // Rate changes ride the synchronizer timebase, and this renderer's algorithm is what decides
        // whether they keep pitch (#434). Pinned here, while the timebase is still stopped.
        AudioRatePolicy.apply(to: renderer)
        observeAutomaticFlush()
    }

    deinit {
        if let automaticFlushObserver {
            NotificationCenter.default.removeObserver(automaticFlushObserver)
        }
    }

    /// The synchronizer's rate. A stopped clock and a running clock whose timebase has stalled read
    /// differently here and nowhere else, which is the whole reason AE#549 needs it (see
    /// `RendererClockResume`).
    var rate: Float {
        synchronizer.rate
    }

    /// The rate this output last handed the synchronizer, scheduled starts included. Its own `rate`
    /// reads back asynchronously, so it cannot say whether a start was already issued.
    private var commandedRate: Float = 0  // guarded by lock

    /// Whether the last rate this output commanded runs the clock. False as soon as a pause returns, where
    /// `rate` can still read the old value, and true after the start a host asked for.
    var isCommandedToRun: Bool {
        lock.lock()
        defer { lock.unlock() }
        return commandedRate != 0
    }

    private func repeatsCommandedRate(_ rate: Float) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return rate == commandedRate
    }

    /// Where and when the last command anchored the clock, on the renderer axis. Guarded by `lock`, nil
    /// while a bitstream pause picks the stopping point itself.
    private var clockAnchor: (time: CMTime, at: CFTimeInterval)?

    /// The renderer time a command that keeps the position has to continue from. The synchronizer takes an
    /// anchor over asynchronously, like its rate: read a millisecond after a seek it can still name the
    /// position before it, and a pause or a play that wrote that back undid the seek. Called with `lock` held.
    private func clockTimeLocked() -> CMTime {
        #if DEBUG
        let read = clockReadForTesting?() ?? synchronizer.currentTime()
        #else
        let read = synchronizer.currentTime()
        #endif
        guard let clockAnchor else { return read }
        return Self.clockTime(read: read, anchor: clockAnchor.time, rate: commandedRate,
                              elapsed: CACurrentMediaTime() - clockAnchor.at)
    }

    /// `read`, unless the clock cannot be there yet: a stopped clock stands on its anchor, and one that was
    /// just started is between the anchor and what its rate covers. Past `anchorSettles` a read ahead of the
    /// anchor is right. One behind it never is, since a clock only runs forward from there: on a starved CI
    /// runner the synchronizer had not taken the anchor over after a second, and the pause wrote its old time
    /// back (AE#1325).
    static func clockTime(read: CMTime, anchor: CMTime, rate: Float, elapsed: Double) -> CMTime {
        guard anchor.isNumeric else { return read }
        if rate == 0 { return anchor }
        guard read.isNumeric else { return read }
        let moved = CMTimeSubtract(read, anchor).seconds
        if moved < -anchorSlack { return anchor }
        return elapsed < anchorSettles && moved > Double(rate) * elapsed + anchorSlack ? anchor : read
    }

    static let anchorSettles = 1.0
    static let anchorSlack = 0.05

    /// Every rate write goes through here. Called with `lock` held.
    private func commandRate(_ rate: Float, time: CMTime, atHostTime host: CMTime? = nil) {
        commandedRate = rate
        clockAnchor = (time, CACurrentMediaTime())
        if _keepsBurstsAcrossPause { applyVolumeLocked() }
        if let host {
            synchronizer.setRate(rate, time: time, atHostTime: host)
        } else {
            synchronizer.setRate(rate, time: time)
        }
        if varispeedStage == .following || varispeedStage == .straight { runVarispeedTimerLocked() }
    }

    /// AE#395: the renderer's own view of its queue, for the diagnostic line: `status/sufficient/error`.
    /// A session that is silent on one route while its clock runs at 1.00 has nothing else that could
    /// say whether the renderer is playing what it was given, and the renderer error was only ever
    /// logged in DEBUG builds.
    ///
    /// The last reading, and it asks for the next one off the caller's thread. These reads are synchronous
    /// calls to the audio server, and one that hung for 10 s froze the app through the diagnostic line (AE#1521).
    var diagRendererState: String {
        diagLock.lock()
        defer { diagLock.unlock() }
        if !diagReadInFlight {
            diagReadInFlight = true
            DispatchQueue.global(qos: .utility).async { [self] in
                let state = readRendererState()
                diagLock.lock()
                diagLastState = state
                diagReadInFlight = false
                diagLock.unlock()
            }
        }
        return diagLastState
    }

    private let diagLock = NSLock()
    private var diagLastState = "-"
    private var diagReadInFlight = false

    private func readRendererState() -> String {
        let status: String
        switch renderer.status {
        case .rendering: status = "rendering"
        case .failed: status = "failed"
        case .unknown: status = "unknown"
        @unknown default: status = "?"
        }
        let sufficient = renderer.hasSufficientMediaDataForReliablePlaybackStart ? "y" : "n"
        let error = (renderer.error as NSError?).map { "\($0.domain)/\($0.code)" } ?? "-"
        return "\(status)/\(sufficient)/\(error)"
    }

    /// AE#549: how often this renderer has flushed itself, for the diagnostic line.
    var automaticFlushCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _automaticFlushCount
    }

    private var automaticFlushObserver: NSObjectProtocol?
    private var _automaticFlushCount = 0

    /// Where the AE#549 flush runs. The posting thread must never wait on `lock`: `enqueue` holds it
    /// across `renderer.enqueue` (DEC-106), and a renderer that posts from inside that call would make the
    /// feed thread wait on a lock it already holds, with every `flush()` / `stop()` / `seekClock()` behind it.
    private let automaticFlushQueue = DispatchQueue(label: "engine.audio.autoflush")

    /// AE#549: the renderer throws its queue away when the route changes under it, and posts the
    /// timestamp of the first sample it dropped. Nothing in the engine observed that, so the lead
    /// that was discarded was neither re-fed nor mentioned anywhere.
    ///
    /// Two things happen here, both out of the header's own guidance. The second flush is its stated
    /// best practice: the notification arrives on an arbitrary thread, so a buffer enqueued
    /// concurrently with it survives, and a survivor sits in the queue stamped far ahead of the
    /// timebase, muting the session for as long as it takes the clock to reach it. Re-feeding from
    /// the timebase is deliberately NOT attempted, on any source: the demuxer stands at the audio lead
    /// by then, so it would take a seek, which cuts the audio that is still playing, to put the dropped
    /// lead back. The outcome is a gap of up to that lead, and then sync as before. The video queue is
    /// not touched by this flush, so the host does not react to it; it repositions only when its own
    /// video queue was flushed and the picture would stay frozen for longer than the audio lead
    /// (`FlushRecoveryPolicy`).
    ///
    /// The line is also the witness the field log lacked. Across an automatic flush the timebase
    /// keeps RUNNING at its rate, so a session that froze did not freeze because of this, and only a
    /// log carrying both can tell the two apart.
    private func observeAutomaticFlush() {
        automaticFlushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: renderer,
            queue: nil
        ) { [weak self] note in
            guard let self else { return }
            let flushedFrom = (note.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)
                .map { self.timeline.sourceTime(forRenderer: $0.timeValue).seconds }
            automaticFlushQueue.async { [weak self] in
                guard let self else { return }
                lock.lock()
                _automaticFlushCount += 1
                let count = _automaticFlushCount
                renderer.flush()
                lock.unlock()
                EngineLog.emit(
                    "[AudioOutput] AE#549 renderer flushed itself (#\(count)): "
                    + "dropped from \(flushedFrom.map { String(format: "%.3f", $0) } ?? "unknown")s, "
                    + "clock at \(String(format: "%.3f", currentTimeSeconds))s rate=\(rate); "
                    + "audio returns once the feed reaches the clock",
                    category: .swPlayback
                )
            }
        }
    }

    /// Add the video renderer to the synchronizer for automatic A/V sync + frame pacing. The display layer's
    /// `sampleBufferRenderer`, never the layer: addRenderer(layer) still type-checks but on tvOS 26+ fails with
    /// FigVideoQueueRemote err=-12080 after the first enqueue. The layer is main-actor isolated in the 27 SDKs,
    /// hence the isolation here (#351).
    @MainActor
    func attachVideoLayer(_ displayLayer: AVSampleBufferDisplayLayer) {
        precondition(videoLayerRemovalTask == nil, "Await video layer removal before attaching again")
        guard attachedVideoLayer !== displayLayer else { return }
        precondition(attachedVideoLayer == nil, "An audio output owns only one video layer")
        synchronizer.addRenderer(displayLayer.sampleBufferRenderer)
        attachedVideoLayer = displayLayer
    }

    /// Retire the old session's layer without blocking the caller. SoftwarePlaybackHost creates a
    /// fresh renderer for every new session, so the retired layer is never reused by its successor. The task
    /// retains this output, its synchronizer, and the layer until AVFoundation finishes removal; cancellation
    /// must not release them early. A caller that needs to reuse this same layer must await the returned task.
    /// The injected operation lets tests hold the completion while checking main-actor responsiveness/lifetime.
    @MainActor
    @discardableResult
    func detachVideoLayer(
        _ displayLayer: AVSampleBufferDisplayLayer,
        removeRenderer: @escaping @MainActor (AVSampleBufferRenderSynchronizer, AVSampleBufferDisplayLayer) async -> Void = AudioOutput.removeVideoRenderer
    ) -> Task<Void, Never>? {
        guard attachedVideoLayer === displayLayer else { return nil }
        if let videoLayerRemovalTask { return videoLayerRemovalTask }
        let task = Task { @MainActor [self, displayLayer] in
            await removeRenderer(synchronizer, displayLayer)
            attachedVideoLayer = nil
            videoLayerRemovalTask = nil
            withExtendedLifetime((self, displayLayer)) {}
        }
        videoLayerRemovalTask = task
        return task
    }

    @MainActor
    private static func removeVideoRenderer(
        from synchronizer: AVSampleBufferRenderSynchronizer,
        displayLayer: AVSampleBufferDisplayLayer
    ) async {
        await withCheckedContinuation { continuation in
            // Invalid time requests immediate removal, independent of a stopped/reset timebase.
            // Only the continuation crosses into AVFoundation's completion queue.
            // AVFoundation reports false for an absent renderer or a superseded removal.
            // This is the attachment's only remover and duplicate requests share its task,
            // so no second removal can supersede it; either result finishes retirement.
            synchronizer.removeRenderer(displayLayer.sampleBufferRenderer, at: .invalid) { _ in
                continuation.resume()
            }
        }
    }

    /// On the bitstream route the renderer stays at full volume and only a mute reaches it: any other
    /// gain scales the burst words, and the receiver plays noise. With the bursts on Remote IO (AE#1302)
    /// the renderer is muted for good and the mute reaches Remote IO instead.
    var volume: Float {
        get { lock.lock(); defer { lock.unlock() }; return requestedVolume }
        set {
            lock.lock(); defer { lock.unlock() }
            requestedVolume = newValue
            applyVolumeLocked()
        }
    }
    private var requestedVolume: Float = 1

    /// Also silent at a speed other than 1: the time-pitch stage rewrites the bursts into noise. The engine
    /// rebuilds such a session to decode (`reconcileBitstreamRoute`); this covers the time until it has.
    private func applyVolumeLocked() {
        guard _keepsBurstsAcrossPause else { renderer.volume = requestedVolume; return }
        let stretched = commandedRate != 0 && commandedRate != 1
        #if os(iOS) || os(tvOS)
        // AE#1302: with the bursts on Remote IO the renderer only keeps the clock.
        if let burstOutput {
            renderer.volume = 0
            burstOutput.setSilenced(requestedVolume == 0 || stretched)
            return
        }
        #endif
        renderer.volume = requestedVolume == 0 || stretched ? 0 : 1
    }

    /// Told when the bursts land on the renderer after all: Remote IO did not start or went away. The
    /// renderer is only the stopgap. It plays bursts without the MAT detour that settles a stereo link,
    /// and receivers have turned that into noise (AE#1302), so the engine rebuilds at the playhead.
    var onBurstOutputFailed: (@Sendable (BurstOutputFailure) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onBurstOutputFailed }
        set { lock.lock(); _onBurstOutputFailed = newValue; lock.unlock() }
    }
    private var _onBurstOutputFailed: (@Sendable (BurstOutputFailure) -> Void)?  // guarded by lock

    /// Remote IO runs, also through a pause. False once it is lost or did not start.
    var burstOutputRuns: Bool {
        #if os(iOS) || os(tvOS)
        lock.lock(); defer { lock.unlock() }
        return burstOutput != nil
        #else
        return false
        #endif
    }

    #if os(iOS) || os(tvOS)
    /// AE#1302: the bursts' second way out, decided on the first burst buffer and built off `lock`
    /// (an IPC round trip and a ring of megabytes). Until it is attached the renderer plays the bursts as
    /// before, and what it got meanwhile waits in `burstOutputPending`. All guarded by `lock`.
    private var burstOutput: RemoteIOBurstOutput?
    private var _namesBurstMediaClock = false
    private var burstOutputDecided = false
    private var burstOutputBuilding = false
    private var burstOutputPending: [CMSampleBuffer] = []
    private var burstOutputRetired = false

    /// `BitstreamPassthroughPolicy.namesMediaClock`, set before the first burst.
    func setNamesBurstMediaClock(_ value: Bool) {
        lock.lock(); _namesBurstMediaClock = value; lock.unlock()
    }

    /// Called with `lock` held, for every burst buffer the renderer gets.
    private func mirrorBurstLocked(_ buffer: CMSampleBuffer) {
        if let burstOutput {
            burstOutput.store(buffer)
            return
        }
        if burstOutputBuilding {
            burstOutputPending.append(buffer)
            return
        }
        guard !burstOutputDecided, !burstOutputRetired else { return }
        burstOutputDecided = true
        guard let format = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              RemoteIOBurstOutput.takes(channels: Int(asbd.mChannelsPerFrame)) else { return }
        burstOutputBuilding = true
        burstOutputPending = [buffer]
        let channels = Int(asbd.mChannelsPerFrame)
        let rate = asbd.mSampleRate
        let timebase = synchronizer.timebase
        let latency = AudioRouteDescription.routeCache.outputLatency ?? 0
        let namesMediaClock = _namesBurstMediaClock
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let built = RemoteIOBurstOutput(channels: channels, sampleRate: rate, timebase: timebase,
                                            outputLatency: latency, namesMediaClock: namesMediaClock)
            guard let self else { built?.stop(); return }
            self.attachBurstOutput(built)
        }
    }

    /// AE#1302: once Remote IO plays the bursts (or is being built for them), the renderer gets none. It
    /// stays in the synchronizer as the clock, which runs with an empty queue. A Samsung HW-Q990F showed
    /// TrueHD and DTS-HD only with the renderer left out; with it playing a muted copy, tvOS kept a playback
    /// mixer on the same output. Stereo the same way: the muted copy left a click at each start on that
    /// soundbar. Called with `lock` held, after `mirrorBurstLocked`.
    private func burstsBypassRendererLocked(_ buffer: CMSampleBuffer) -> Bool {
        guard RemoteIOBurstOutput.rendererGetsNothing, burstOutput != nil || burstOutputBuilding,
              let format = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return false }
        return RemoteIOBurstOutput.takes(channels: Int(asbd.mChannelsPerFrame))
    }

    /// AE#1302 diagnostic (AETHER_BITSTREAM_REMOTEIO_SILENT_RENDERER): the renderer gets zeros of the same
    /// length instead of the bursts Remote IO takes, so only Remote IO carries them into the mix. Rules out
    /// the muted renderer as what changes them on the way. With Remote IO not starting or lost, the session is silent.
    private static func silentRendererCopy(of buffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard RemoteIOBurstOutput.rendererGetsSilence,
              let format = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              RemoteIOBurstOutput.takes(channels: Int(asbd.mChannelsPerFrame)) else { return nil }
        let frames = CMSampleBufferGetNumSamples(buffer)
        let zeros = [UInt8](repeating: 0, count: frames * Int(asbd.mBytesPerFrame))
        return zeros.withUnsafeBytes {
            AudioSampleBuffers.make(bytes: $0, time: CMSampleBufferGetPresentationTimeStamp(buffer),
                                    formatDescription: format, sampleCount: frames, compressedPacket: false)
        }
    }

    private func attachBurstOutput(_ built: RemoteIOBurstOutput?) {
        lock.lock()
        let pending = burstOutputPending
        burstOutputPending.removeAll()
        burstOutputBuilding = false
        guard let built, !burstOutputRetired else {
            let failed = built == nil && !burstOutputRetired
            if failed {
                // What arrived during the build went to Remote IO alone; the renderer takes it after all,
                // until the engine rebuilds (`onBurstOutputFailed`).
                endRendererBypassLocked(refill: pending)
            }
            let report = _onBurstOutputFailed
            lock.unlock()
            built?.stop()
            if failed {
                EngineLog.emit("[AudioOutput] AE#1302 Remote IO did not start; the bursts stay on the renderer",
                               category: .swPlayback)
                report?(BurstOutputFailure(kind: .didNotStart))
            }
            return
        }
        for buffer in pending { built.store(buffer) }
        built.setOnLost { [weak self] kind in self?.dropBurstOutput(kind) }
        burstOutput = built
        applyVolumeLocked()
        lock.unlock()
    }

    /// Remote IO went away under the session: the renderer plays the bursts again, unmuted.
    private func dropBurstOutput(_ kind: BurstOutputFailure.Kind) {
        lock.lock()
        // A loss queued before `stop()` retired this output belongs to a session that is gone.
        guard let dropped = burstOutput, !burstOutputRetired else { lock.unlock(); return }
        burstOutput = nil
        burstOutputRetired = true
        // Only the ring held what was delivered ahead of the clock. The part not yet due goes to the
        // renderer, so the gap is the cut lead, not the whole feeder lead.
        let due = CMTimeAdd(synchronizer.currentTime(), CMTime(seconds: Self.burstCutLead, preferredTimescale: 48_000))
        endRendererBypassLocked(refill: deliveredBursts.filter { CMSampleBufferGetPresentationTimeStamp($0) >= due })
        applyVolumeLocked()
        let report = _onBurstOutputFailed
        lock.unlock()
        dropped.stop()
        report?(BurstOutputFailure(kind: kind))
    }

    /// Hands the bursts back to the renderer after a bypass (`burstsBypassRendererLocked`). Called with
    /// `lock` held.
    private func endRendererBypassLocked(refill: [CMSampleBuffer]) {
        guard rendererBypassed else { return }
        rendererBypassed = false
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = true
        // A bitstream pause under way queues `deliveredBursts` itself when it finishes.
        guard burstPause == nil else { return }
        for buffer in refill { queueLocked(buffer) }
    }
    #endif

    /// Update transport authority without starting an unanchored clock. A disabled output can
    /// still seek at rate zero; only an explicit play enables positive rates again.
    func setPlaybackEnabled(_ enabled: Bool) {
        lock.lock()
        playbackEnabled = enabled
        // Enabling owns no clock write. A feeder may already hold the revision for an arm
        // whose latch play() has not seen yet; that correction still owes the initial start.
        guard !enabled else { lock.unlock(); return }
        _clockCommandRevision &+= 1
        endPreroll()
        if _keepsBurstsAcrossPause, commandedRate != 0 || synchronizer.rate != 0 {
            let at = pauseKeepingBurstsLocked()
            lock.unlock()
            EngineLog.emit("[AudioOutput] pause at t=\(String(format: "%.3f", timeline.sourceSeconds(forRenderer: at.seconds))) "
                           + "(host transport disabled, bitstream: queue cut first)", category: .swPlayback)
            return
        }
        let at = clockTimeLocked()
        let sourceSeconds = timeline.sourceSeconds(forRenderer: at.seconds)
        // Unconditional: `synchronizer.rate` reads back asynchronously, and a start issued just
        // before this can still read 0 here. Skipping the stop on that read let it commit later.
        commandRate(0, time: at)
        lock.unlock()
        EngineLog.emit("[AudioOutput] pause at t=\(String(format: "%.3f", sourceSeconds)) (host transport disabled)",
                       category: .swPlayback)
    }

    /// Set playback speed (0.5-2.0). Hosts retain their preferred speed; explicit pause wins.
    /// A queued correction supplies `ifRevision`; normal transport commands omit it.
    func setRate(_ rate: Float, ifRevision revision: UInt64? = nil) {
        // A host resumes right after it arms the clock; while a preroll waits, that rate is the one
        // the preroll starts at, not a start of its own.
        if rate > 0, updatePrerollRate(rate, ifRevision: revision) { return }
        // A host that repeats the rate after play() (NowSeen does) would start a clock a second time
        // while the first start is still in flight: `synchronizer.rate` can read 0 right after it, so
        // only this output's own record can tell. On an AirPlay route the doubled start left the
        // synchronizer reporting a time 43 s stale, and the next pause stopped the clock there. A
        // clock that stopped on its own is restarted by play() (AE#549), not by a repeated rate.
        if rate > 0, repeatsCommandedRate(rate) { return }
        // A clock that stands still starts through the preroll on a session that has one: a seek
        // landed while paused anchors at rate 0 and never asks the gate, so the play that follows
        // would otherwise start it with nothing queued.
        if rate > 0, synchronizer.rate == 0, videoPrerollSatisfied?(currentTime.seconds) != nil {
            seekClock(to: resumeTime, rate: rate, ifRevision: revision)
            return
        }
        lock.lock()
        if (rate != 0 && !playbackEnabled) || (revision != nil && revision != _clockCommandRevision) {
            lock.unlock()
            return
        }
        _clockCommandRevision &+= 1
        endPreroll()
        if rate == 0, _keepsBurstsAcrossPause, synchronizer.rate != 0 {
            let at = pauseKeepingBurstsLocked()
            lock.unlock()
            EngineLog.emit("[AudioOutput] setRate 0.0 at t=\(String(format: "%.3f", timeline.sourceSeconds(forRenderer: at.seconds))) "
                           + "(bitstream: queue cleared first)", category: .swPlayback)
            return
        }
        let at = clockTimeLocked()
        let sourceSeconds = timeline.sourceSeconds(forRenderer: at.seconds)
        commandRate(rate, time: at)
        lock.unlock()
        EngineLog.emit("[AudioOutput] setRate \(rate) at t=\(String(format: "%.3f", sourceSeconds))", category: .swPlayback)
    }

    /// Pause audio (and the master clock). Hosts resume via setRate (pausedByHost pattern); deliberately no resume() here.
    func pause() {
        lock.lock()
        _clockCommandRevision &+= 1
        endPreroll()
        if _keepsBurstsAcrossPause, synchronizer.rate != 0 {
            let at = pauseKeepingBurstsLocked()
            lock.unlock()
            EngineLog.emit("[AudioOutput] pause at t=\(String(format: "%.3f", timeline.sourceSeconds(forRenderer: at.seconds))) "
                           + "(bitstream: queue cleared first)", category: .swPlayback)
            return
        }
        let at = clockTimeLocked()
        let sourceSeconds = timeline.sourceSeconds(forRenderer: at.seconds)
        commandRate(0.0, time: at)
        lock.unlock()
        EngineLog.emit("[AudioOutput] pause at t=\(String(format: "%.3f", sourceSeconds))", category: .swPlayback)
    }

    /// Pause the master clock, at `latest` if it has already run past it. A park deferred to the last
    /// sample runs whenever its task is scheduled, and on a starved main actor that is after the clock
    /// has walked on (#694: 1.149 s on a 1.0 s source on a CI runner).
    func pause(notAfter latest: Double) {
        lock.lock()
        _clockCommandRevision &+= 1
        endPreroll()
        let now = timeline.sourceTime(forRenderer: clockTimeLocked())
        let seconds = SoftwareEndOfMediaClock.parkSeconds(clockSeconds: CMTimeGetSeconds(now), notAfter: latest)
        let at = seconds.map { CMTime(seconds: $0, preferredTimescale: 90000) } ?? now
        commandRate(0.0, time: timeline.rendererTime(forSource: at))
        lock.unlock()
        EngineLog.emit("[AudioOutput] pause at t=\(String(format: "%.3f", at.seconds))", category: .swPlayback)
    }

    /// AE#464: set the audio presentation offset. Positive presents audio later than video, which on
    /// this path means stamping its samples further ahead on the synchronizer's timeline: at clock
    /// time t the renderer then plays what was recorded at t minus the offset, while the video layer
    /// still presents t. Applied to buffers enqueued from here on; the samples already inside the
    /// renderer keep the previous offset until something flushes them.
    func setPresentationOffset(seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        presentationOffset = seconds == 0 ? .zero : CMTime(seconds: seconds, preferredTimescale: 90000)
        loggedOffsetInEffect = false
    }

    /// Enqueue a decoded audio CMSampleBuffer. Always enqueues (renderer buffers internally); gating on
    /// isReadyForMoreMediaData dropped early samples before the synchronizer started, giving silence.
    ///
    /// Audit DEC-106: with `epoch`, the buffer is enqueued only if no flush has retired that epoch, and the
    /// comparison and the enqueue happen under the lock `flush` takes. Returns false, enqueuing nothing,
    /// for a buffer that predates a flush.
    ///
    /// AE#464: this is where a lip-sync offset is applied, and the position is the point. It is past
    /// the audio tap (whose `sourceTime` is documented as the SOURCE axis and feeds transcription),
    /// past the decoder's gapless clock (which would absorb a sub-100 ms offset as rounding), and
    /// past the caller's `lastEnqueuedAudioPtsSec` bookkeeping (whose lead is measured against the
    /// synchronizer clock, i.e. against the source axis too). Only the renderer sees the shift.
    @discardableResult
    func enqueue(sampleBuffer: CMSampleBuffer, ifEpoch epoch: UInt64? = nil) -> Bool {
        lock.lock()
        if let epoch, epoch != _epoch {
            lock.unlock()
            return false
        }
        #if DEBUG
        enqueueObserverForTesting?(sampleBuffer)
        #endif
        if enqueueHeld {
            heldBuffers.append(sampleBuffer)
            lock.unlock()
            return true
        }
        // A bitstream pause between its queue cut and its clock stop: what comes now goes in behind the
        // bursts the stop queues again, never in front of them.
        if burstPause != nil {
            burstPauseHeld.append(sampleBuffer)
            lock.unlock()
            return true
        }
        let offsetLine = deliverLocked(sampleBuffer)
        lock.unlock()
        noteDelivered(sampleBuffer, offsetLine: offsetLine)
        return true
    }

    // MARK: - Play gate hold (AE#800)

    /// AE#800: a fresh software load reads and decodes while the panel switches modes, and its audio
    /// waits here until the session is active (AE#1099). Nothing reaches the renderer before that, so
    /// the activation never lands on a filled queue (AE#549). Guarded by `lock`; `flush()` and `stop()`
    /// drop what is held, like what the renderer would have held.
    private var enqueueHeld = false
    private var heldBuffers: [CMSampleBuffer] = []

    /// Holds every buffer `enqueue` takes from here on until `releaseHeldEnqueue()`.
    func holdEnqueue() {
        lock.lock()
        enqueueHeld = true
        lock.unlock()
    }

    /// Hands the held buffers to the renderer in order and stops holding. Returns how many went out.
    @discardableResult
    func releaseHeldEnqueue() -> Int {
        lock.lock()
        let held = heldBuffers
        heldBuffers.removeAll()
        enqueueHeld = false
        var lines: [(CMSampleBuffer, String?)] = []
        for buffer in held { lines.append((buffer, deliverLocked(buffer))) }
        lock.unlock()
        for (buffer, line) in lines { noteDelivered(buffer, offsetLine: line) }
        return held.count
    }

    var heldBufferCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return heldBuffers.count
    }

    // MARK: - Bitstream passthrough pause

    /// Bitstream passthrough: the renderer ramps its output whenever the clock stops or starts (about
    /// 25 ms, the same with the varispeed algorithm) and when a flush cuts a sample it is playing (about
    /// 1 ms), all measured through a loopback device. A ramp over an IEC 61937 burst destroys it, and the
    /// receiver takes the stream for PCM and searches for its format again (about 5 s on a Sonos Beam).
    /// The fade-in after a start hits the first samples queued, however far behind the clock they sit.
    ///
    /// With this set, a pause cuts the queue at the next burst boundary that has not played yet, stops
    /// the clock once that point has passed, and queues the rest again behind 300 ms of pause bursts.
    /// Pause bursts rather than zeros: after zeros a Sonos Beam fell back to "PCM 2.0". Costs about
    /// 350 ms of sound per pause. On tvOS the renderer had already pulled more than 300 ms, so the cut is
    /// refused there and only the resume side is protected.
    var keepsBurstsAcrossPause: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _keepsBurstsAcrossPause }
        set {
            lock.lock(); defer { lock.unlock() }
            _keepsBurstsAcrossPause = newValue
            if !newValue {
                deliveredBursts.removeAll()
                #if os(iOS) || os(tvOS)
                endRendererBypassLocked(refill: [])
                #endif
            }
            applyVolumeLocked()
        }
    }
    private var _keepsBurstsAcrossPause = false
    /// The last burst went to Remote IO alone (`burstsBypassRendererLocked`), iOS and tvOS only.
    private var rendererBypassed = false
    /// What went to the renderer, on the renderer axis, kept to queue again after a pause.
    private var deliveredBursts: [CMSampleBuffer] = []
    /// A bitstream pause between its queue cut and its clock stop. `cutDone` is the flush's answer, nil
    /// until it comes.
    /// `revision` is the newest pause's, which a joining pause moves. `stoppedAt` is set when the clock
    /// stopped before the flush answered; the answer then finishes the queue.
    private struct BurstPause {
        var cut: CMTime
        var revision: UInt64
        var cutDone: Bool?
        var stoppedAt: CMTime?
    }
    private var burstPause: BurstPause?
    /// What the feeder delivered while `burstPause` stood, in order.
    private var burstPauseHeld: [CMSampleBuffer] = []

    /// How far ahead of the clock the cut goes: past what the renderer has already pulled.
    static let burstCutLead = 0.3
    /// The silence queued in front of the bursts after a pause, long enough for the fade-in. Also how much
    /// of a run's start goes out as silence (`SoftwareBitstreamPassthrough`). AETHER_BITSTREAM_START_MS
    /// changes it for a receiver test.
    static let burstResumeSilence: Double = {
        guard let ms = ProcessInfo.processInfo.environment["AETHER_BITSTREAM_START_MS"].flatMap(Double.init),
              ms >= 0, ms <= 2000 else { return 0.3 }
        return ms / 1000
    }()
    /// What that silence is made of. The producer writes pause bursts and marks the buffers
    /// (`burstLeadInKey`); Remote IO stores marked buffers as zeros, the renderer plays them as they are.
    /// Through Remote IO a Sonos Beam stayed clean behind zeros, and a Samsung HW-Q990F lost its last click
    /// with them; through the renderer the Beam fell to "PCM 2.0" behind zeros (AE#1302). Deciding at the
    /// output keeps a session whose Remote IO fails or is lost on pause bursts.
    /// AETHER_BITSTREAM_START_FILL=zeros or =pause forces one on both outputs for a receiver test.
    static let burstSilenceForcedZeros: Bool? = {
        switch ProcessInfo.processInfo.environment["AETHER_BITSTREAM_START_FILL"]?.lowercased() {
        case "zeros": return true
        case "pause": return false
        default: return nil
        }
    }()
    /// Sample buffer attachment on the start-of-run silence. Propagated, so the retimed copy an audio
    /// delay or the timeline headroom makes (`retimed`) keeps it.
    static var burstLeadInKey: CFString { "AetherBitstreamLeadIn" as CFString }

    static func markLeadIn(_ buffer: CMSampleBuffer) {
        CMSetAttachment(buffer, key: burstLeadInKey, value: kCFBooleanTrue,
                        attachmentMode: kCMAttachmentMode_ShouldPropagate)
    }

    /// Called with `lock` held. Returns the renderer time the clock will stop at, about. A second pause
    /// while one is under way joins it and takes over its revision, so a play in between does not keep
    /// the clock running past the newer pause.
    private func pauseKeepingBurstsLocked() -> CMTime {
        if burstPause != nil {
            commandedRate = 0
            clockAnchor = nil
            burstPause!.revision = _clockCommandRevision
            return burstPause!.cut
        }
        let now = clockTimeLocked()
        commandedRate = 0
        clockAnchor = nil
        let earliest = CMTimeAdd(now, CMTime(seconds: Self.burstCutLead, preferredTimescale: 48_000))
        let cut = deliveredBursts.first { CMSampleBufferGetPresentationTimeStamp($0) >= earliest }
            .map(CMSampleBufferGetPresentationTimeStamp) ?? earliest
        let lead = CMTimeSubtract(cut, now).seconds
        let epoch = _epoch
        burstPause = BurstPause(cut: cut, revision: _clockCommandRevision)
        renderer.flush(fromSourceTime: cut) { [weak self] flushed in
            // Off this call: the handler may run inside flush(fromSourceTime:), with `lock` still held.
            DispatchQueue.global(qos: .userInitiated).async { [weak owner = self] in
                owner?.burstCutAnswered(flushed, epoch: epoch)
            }
            EngineLog.emit("[AudioOutput] bitstream pause: queue cut \(String(format: "%.0f", lead * 1000)) ms ahead "
                           + (flushed ? "done" : "REFUSED (already rendered)"), category: .swPlayback)
        }
        #if DEBUG
        let wait = burstPauseWaitForTesting ?? lead + 0.03
        #else
        let wait = lead + 0.03
        #endif
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.stopClockForBurstPause(epoch: epoch)
        }
        return cut
    }

    private func burstCutAnswered(_ flushed: Bool, epoch: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard epoch == _epoch, burstPause != nil else { return }
        burstPause!.cutDone = flushed
        if let stopAt = burstPause!.stoppedAt { finishBurstPauseLocked(stopAt: stopAt) }
    }

    /// The clock stop, once the cut point has played. The queue is finished here when the flush has
    /// answered, otherwise by its answer.
    private func stopClockForBurstPause(epoch: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard epoch == _epoch, let pause = burstPause else { return }
        let stopAt = synchronizer.currentTime()
        // A play that came in the meantime keeps the clock running.
        if pause.revision == _clockCommandRevision {
            synchronizer.setRate(0, time: stopAt)
            clockAnchor = (stopAt, CACurrentMediaTime())
        }
        burstPause!.stoppedAt = stopAt
        if pause.cutDone != nil { finishBurstPauseLocked(stopAt: stopAt); return }
        // A flush that never answers must not hold the feeder's buffers for good: past this wait the
        // cut counts as refused, and the renderer is taken to still hold what it had.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.burstCutAnswerWait) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard epoch == self._epoch, self.burstPause?.stoppedAt == stopAt, self.burstPause?.cutDone == nil else { return }
            EngineLog.emit("[AudioOutput] bitstream pause: the queue cut never answered; taken as refused",
                           category: .swPlayback)
            self.burstPause!.cutDone = false
            self.finishBurstPauseLocked(stopAt: stopAt)
        }
    }

    static let burstCutAnswerWait = 0.5

    /// With the cut done, the bursts it removed go back behind pause bursts; with it refused, the renderer
    /// still holds them. What the feeder delivered meanwhile follows either way.
    private func finishBurstPauseLocked(stopAt: CMTime) {
        guard let pause = burstPause else { return }
        burstPause = nil
        let held = burstPauseHeld
        burstPauseHeld.removeAll()
        var line = "bitstream pause: clock stopped at \(String(format: "%.3f", stopAt.seconds))"
        if pause.cutDone == true {
            let silenceEnd = CMTimeAdd(stopAt, CMTime(seconds: Self.burstResumeSilence, preferredTimescale: 48_000))
            deliveredBursts.removeAll { CMSampleBufferGetPresentationTimeStamp($0) < silenceEnd }
            if let first = deliveredBursts.first,
               let format = CMSampleBufferGetFormatDescription(first),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                let rate = asbd.mSampleRate
                let start = CMTimeConvertScale(stopAt, timescale: CMTimeScale(rate), method: .roundTowardZero)
                let frames = Int(CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(first), start).seconds * rate)
                if frames > 0 {
                    // Only the renderer gets this silence, so pause bursts unless a test forces zeros.
                    let zeros = (Self.burstSilenceForcedZeros == true ? nil : SoftwareBitstreamPassthrough.pauseBursts(
                        frames: frames, channels: Int(asbd.mChannelsPerFrame), gapSourceSamples: frames))
                        ?? [UInt8](repeating: 0, count: frames * Int(asbd.mBytesPerFrame))
                    if !rendererBypassed, let silence = zeros.withUnsafeBytes({
                        AudioSampleBuffers.make(bytes: $0, time: start, formatDescription: format,
                                                sampleCount: frames, compressedPacket: false)
                    }) {
                        queueLocked(silence)
                    }
                }
                // Remote IO alone still holds them in its ring; the renderer stays empty.
                let again = deliveredBursts
                if !rendererBypassed { for buffer in again { queueLocked(buffer) } }
                line += ", silence \(frames) frames, then \(again.count) bursts from "
                    + String(format: "%.3f", CMSampleBufferGetPresentationTimeStamp(first).seconds)
            }
        } else {
            line += ", the renderer keeps its queue (cut refused)"
        }
        for buffer in held { _ = deliverLocked(buffer) }
        if !held.isEmpty { line += ", \(held.count) held buffers after" }
        EngineLog.emit("[AudioOutput] " + line, category: .swPlayback)
    }

    /// The one way into the renderer. Called with `lock` held.
    private func queueLocked(_ buffer: CMSampleBuffer) {
        #if DEBUG
        rendererObserverForTesting?(buffer)
        #endif
        renderer.enqueue(buffer)
    }

    /// The renderer enqueue itself. Called with `lock` held; returns the offset line to log after it.
    private func deliverLocked(_ sampleBuffer: CMSampleBuffer) -> String? {
        let offset = presentationOffset
        // AE#395: the lip-sync offset and the move onto the renderer axis are one retime, not two copies.
        let shift = CMTimeSubtract(offset, timeline.offset(latchingFrom: sampleBuffer))
        let delivered = shift == .zero ? sampleBuffer : Self.retimed(sampleBuffer, by: shift)
        var offsetLine: String?
        if offset != .zero, !loggedOffsetInEffect, delivered !== sampleBuffer {
            loggedOffsetInEffect = true
            // Release-visible, once per offset change: an offset that was set and an offset that is being
            // DELIVERED are different claims, and without this line the difference is only measurable with
            // a capture card. The two timestamps are the whole proof.
            let source = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
            offsetLine = "[AudioOutput] AE#464 audio delay in effect: "
                + String(format: "%+.0f ms", offset.seconds * 1000)
                + String(format: " (sample at %.3fs delivered at %.3fs)", source, source + offset.seconds)
        }
        var toRenderer = delivered
        var rendererSkipped = false
        #if os(iOS) || os(tvOS)
        if _keepsBurstsAcrossPause {
            if let silent = Self.silentRendererCopy(of: delivered) { toRenderer = silent }
            mirrorBurstLocked(delivered)
            rendererSkipped = burstsBypassRendererLocked(delivered)
            if rendererSkipped, !rendererBypassed {
                // The synchronizer holds a rate change until every renderer has enough data, and an
                // empty audio renderer never does: the clock would stay at 0 through the start and
                // every seek. Remote IO follows the clock, so the clock must run without it.
                synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
            }
            rendererBypassed = rendererSkipped
        }
        #endif
        if varispeedReader != nil {
            varispeedReader?.append(delivered)
            let now = timeline.unbent(synchronizer.currentTime()).seconds
            // The renderer plays its own queue, so nothing else moves the read head on, and only what is
            // behind it can be dropped.
            if varispeedStage == .bypassed { varispeedReader?.move(to: now) }
            varispeedReader?.drop(before: now)
            rendererSkipped = varispeedStage != .bypassed
            pumpVarispeedLocked()
        }
        if !rendererSkipped { queueLocked(toRenderer) }
        if _keepsBurstsAcrossPause {
            let keepFrom = CMTimeSubtract(synchronizer.currentTime(), CMTime(value: 1, timescale: 2))
            if let first = deliveredBursts.first, CMSampleBufferGetPresentationTimeStamp(first) < keepFrom {
                deliveredBursts.removeAll { CMSampleBufferGetPresentationTimeStamp($0) < keepFrom }
            }
            deliveredBursts.append(toRenderer)
        }
        #if DEBUG
        afterRendererEnqueueForTesting?()
        #endif
        return offsetLine
    }

    private func noteDelivered(_ sampleBuffer: CMSampleBuffer, offsetLine: String?) {
        if let offsetLine { EngineLog.emit(offsetLine, category: .swPlayback) }

        #if DEBUG
        // Once per session: first enqueue + any renderer rejection, to distinguish "nothing enqueued" from
        // "renderer rejected our format".
        // Under `lock`: since AE#800 a release delivers from another thread than the feeder.
        lock.lock()
        let firstEnqueue = !_loggedFirstEnqueue
        _loggedFirstEnqueue = true
        lock.unlock()
        if firstEnqueue {
            let fmt = CMSampleBufferGetFormatDescription(sampleBuffer).flatMap {
                CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee
            }
            let sr = fmt.map { "\($0.mSampleRate)Hz" } ?? "?"
            let ch = fmt.map { "\($0.mChannelsPerFrame)ch" } ?? "?"
            let count = CMSampleBufferGetNumSamples(sampleBuffer)
            EngineLog.emit("[AudioOutput] first enqueue: \(sr) \(ch), \(count) samples, renderer.error=\(String(describing: renderer.error))", category: .swPlayback)
        }
        #endif
        // Unconditional: a format the renderer refuses (a compressed or APAC route) otherwise plays
        // silence with nothing in a release log to say why.
        if let err = renderer.error, takeRendererErrorLog() {
            let fmt = CMSampleBufferGetFormatDescription(sampleBuffer).flatMap {
                CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee
            }
            let id = fmt.map { String(format: "0x%08x", $0.mFormatID) } ?? "?"
            EngineLog.emit("[AudioOutput] ERROR: renderer error on format \(id): \(err)", category: .swPlayback)
        }
    }

    #if DEBUG
    /// Test-only: stands in for the synchronizer's late answer, which macOS does not give on demand.
    var clockReadForTesting: (() -> CMTime)?

    /// Test-only: seconds a bitstream pause waits before it stops the clock. Set before use.
    var burstPauseWaitForTesting: Double?

    /// Test-only: where the last command anchored the clock.
    var clockAnchorSecondsForTesting: Double? {
        lock.lock()
        defer { lock.unlock() }
        return clockAnchor?.time.seconds
    }

    /// Test-only: runs inside `enqueue`'s locked section, right after the renderer took the buffer, which
    /// is where a renderer that posts its notifications from inside `enqueue` would post them.
    var afterRendererEnqueueForTesting: (@Sendable () -> Void)?

    /// Test-only: every buffer `enqueue` accepts, as the caller stamped it, in order (AE#1288).
    var enqueueObserverForTesting: (@Sendable (CMSampleBuffer) -> Void)?

    /// Test-only: every buffer the renderer is handed, as it is stamped there (AE#1461).
    var rendererObserverForTesting: ((CMSampleBuffer) -> Void)?

    /// Holds a pending start without its timeout, so transport tests exercise cancellation
    /// independently of how long the main actor takes to run on a loaded test runner.
    func holdPrerollForTesting(rate: Float) {
        lock.lock()
        defer { lock.unlock() }
        _clockCommandRevision &+= 1
        endPreroll()
        prerollRate = rate
    }

    var prerollRateForTesting: Float? {
        lock.lock()
        defer { lock.unlock() }
        return prerollRate
    }

    private var _loggedFirstEnqueue = false
    #endif
    private var _loggedRendererError = false  // guarded by lock

    private func takeRendererErrorLog() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let first = !_loggedRendererError
        _loggedRendererError = true
        return first
    }

    /// The shift itself, pure so it can be checked without a renderer. Every timing entry moves
    /// by `offset`, presentation and decode alike; an entry with no valid presentation stamp is left
    /// alone rather than given one. A copy that cannot be made is delivered unshifted: an audible
    /// lip-sync error is a far better outcome than a dropped buffer, which is silence.
    static func retimed(_ sampleBuffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer {
        guard offset != .zero else { return sampleBuffer }
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer,
                                                     entryCount: 0,
                                                     arrayToFill: nil,
                                                     entriesNeededOut: &count) == noErr,
              count > 0 else { return sampleBuffer }
        var timings = [CMSampleTimingInfo](repeating: .invalid, count: Int(count))
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer,
                                                     entryCount: count,
                                                     arrayToFill: &timings,
                                                     entriesNeededOut: nil) == noErr else {
            return sampleBuffer
        }
        for i in timings.indices where timings[i].presentationTimeStamp.isValid {
            timings[i].presentationTimeStamp = CMTimeAdd(timings[i].presentationTimeStamp, offset)
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = CMTimeAdd(timings[i].decodeTimeStamp, offset)
            }
        }
        var shifted: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                    sampleBuffer: sampleBuffer,
                                                    sampleTimingEntryCount: count,
                                                    sampleTimingArray: &timings,
                                                    sampleBufferOut: &shifted) == noErr,
              let shifted else { return sampleBuffer }
        return shifted
    }

    var currentTime: CMTime {
        timeline.sourceTime(forRenderer: synchronizer.currentTime())
    }

    /// The source time a start that keeps the position anchors at. `currentTime` can still name the
    /// position before a seek for a moment after it, see `clockTimeLocked()`.
    var resumeTime: CMTime {
        lock.lock()
        defer { lock.unlock() }
        return timeline.sourceTime(forRenderer: clockTimeLocked())
    }

    /// AE#395: the master clock on the source axis, for an overlay paced against it (#311). The
    /// synchronizer's own timebase until the origin latches at a non-zero value, then a child of it
    /// shifted by that origin, which follows every rate change of its parent by construction. Read it
    /// per use rather than holding it across a session start.
    var sourceTimebase: CMTimebase {
        guard let origin = timeline.origin, origin != 0 else { return synchronizer.timebase }
        lock.lock()
        defer { lock.unlock() }
        if let shiftedTimebase { return shiftedTimebase }
        var child: CMTimebase?
        guard CMTimebaseCreateWithSourceTimebase(allocator: kCFAllocatorDefault,
                                                 sourceTimebase: synchronizer.timebase,
                                                 timebaseOut: &child) == noErr,
              let child,
              CMTimebaseSetRateAndAnchorTime(child, rate: 1, anchorTime: RendererTimeline.cmTime(origin),
                                             immediateSourceTime: .zero) == noErr else {
            return synchronizer.timebase
        }
        shiftedTimebase = child
        return child
    }
    private var shiftedTimebase: CMTimebase?

    var currentTimeSeconds: Double {
        let t = CMTimeGetSeconds(currentTime)
        return t.isFinite ? t : 0
    }

    /// Seconds of the renderers' clock until the sound at `source` has played: with varispeed not the same as
    /// seconds of the source.
    func seconds(untilSource source: Double) -> Double {
        let end = timeline.rendererTime(forSource: RendererTimeline.cmTime(source))
        return CMTimeSubtract(end, synchronizer.currentTime()).seconds
    }

    // MARK: - Varispeed

    /// How the queued sound reaches the renderer. `.bypassed`: as it was enqueued. `.engaging`: not at all,
    /// the renderer's own queue is being thrown away. `.following`: resampled, a moment ahead of the clock.
    /// `.straight`: at normal speed again and queued as far as it is decoded, still through the reader, since the
    /// clock now stands elsewhere than it would have; the next flush brings back `.bypassed`.
    private enum VarispeedStage { case bypassed, engaging, following, straight }

    // All guarded by `lock`.
    private var varispeed: Double = 1
    private var varispeedStage = VarispeedStage.bypassed
    /// Kept only by an output that was asked to (`allowVarispeed`).
    private var varispeedReader: VarispeedReader?
    /// The renderer time the next resampled chunk goes to, nil until the first one.
    private var varispeedNext: CMTime?
    /// Seconds of sound queued at 1 in a row.
    private var varispeedNormal = 0.0
    private var varispeedTimer: DispatchSourceTimer?
    private let varispeedQueue = DispatchQueue(label: "engine.audio.varispeed", qos: .userInteractive)

    /// How far ahead of the clock the resampled sound is queued, on top of the route's latency. A change of
    /// speed is heard this much later. 60 ms still played without a hole on a Mac, 40 ms did not.
    static let varispeedLead = 0.1
    static let varispeedChunk = 0.01
    /// The most chunks one pass queues. A pass holds `lock`, which every pause, seek and change of speed waits
    /// for on the main thread, and the sound held can be seconds long. 20 times the clock at the timer's pace.
    static let varispeedPass = 10
    /// Leaving `.straight` costs the silence of a first change, and a speed that follows a hand passes 1 all
    /// the time, so it is over only after this many seconds of sound at 1. Tests set it.
    var varispeedSettle = 1.0

    /// Keeps the queued sound readable for `setVarispeed`. PCM only, and only for an output without video:
    /// the pictures follow the synchronizer, which does not know about varispeed.
    func allowVarispeed() {
        lock.lock()
        varispeedReader = VarispeedReader()
        lock.unlock()
    }

    /// Reads the sound at `factor` times its speed, pitch included, on top of the clock's own rate, which
    /// keeps the pitch. The first change throws the renderer's queue away, about 100 ms of silence on a Mac; the ones
    /// after it, and the way back to 1, have no gap. After `varispeedSettle` at 1 the next one is a first again.
    func setVarispeed(_ factor: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard varispeedReader != nil, factor != varispeed else { return }
        varispeed = factor
        guard varispeedStage == .bypassed || varispeedStage == .straight else { return }
        varispeedStage = .engaging
        // Before the queue goes: a play in the meantime would wait for an empty renderer for good.
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        #if DEBUG
        varispeedEngagements += 1
        #endif
        // Off the caller: the renderer's flush blocks for about 50 ms. Off `lock` too, volume writes take it.
        // A seek may flush in between; what it queued by then is thrown away here and read again.
        varispeedQueue.async { [weak self] in
            guard let self else { return }
            lock.lock()
            // A flush that came first has thrown the queue away already and chosen the stage.
            let engages = varispeedStage == .engaging
            lock.unlock()
            guard engages else { return }
            renderer.flush()
            lock.lock()
            defer { lock.unlock() }
            guard varispeedReader != nil else { return }
            varispeedReader?.move(to: timeline.unbent(synchronizer.currentTime()).seconds)
            followVarispeedLocked()
        }
    }

    #if DEBUG
    /// How often the renderer's queue was thrown away for a change of speed.
    private(set) var varispeedEngagements = 0
    /// The most chunks queued without letting go of `lock`.
    private(set) var varispeedLongestPass = 0
    var varispeedHeldSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        return varispeedReader?.heldSeconds ?? 0
    }
    var varispeedTimerRuns: Bool {
        lock.lock()
        defer { lock.unlock() }
        return varispeedTimer != nil
    }

    /// The varispeed of the sound playing now.
    var varispeedPlaying: Double {
        timeline.varispeed(atRenderer: synchronizer.currentTime().seconds)
    }
    #endif

    private func followVarispeedLocked() {
        varispeedStage = .following
        varispeedNext = nil
        varispeedNormal = 0
        // The renderer never holds enough to call it sufficient, so a play would wait for good.
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        runVarispeedTimerLocked()
    }

    /// Runs while the clock does: a paused one takes no sound.
    private func runVarispeedTimerLocked() {
        varispeedTimer?.cancel()
        varispeedTimer = nil
        guard commandedRate > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: varispeedQueue)
        timer.schedule(deadline: .now(), repeating: Self.varispeedChunk / 2, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            lock.lock()
            pumpVarispeedLocked()
            lock.unlock()
        }
        timer.resume()
        varispeedTimer = timer
    }

    /// Queues the sound up to the lead, or all there is once the speed has settled at normal, a pass at a time.
    private func pumpVarispeedLocked() {
        guard varispeedStage == .following || varispeedStage == .straight else { return }
        let now = synchronizer.currentTime()
        let rate = Double(commandedRate)
        if varispeedStage == .following, varispeed == 1, varispeedNormal >= varispeedSettle, rate > 0 {
            varispeedStage = .straight
            synchronizer.delaysRateChangeUntilHasSufficientMediaData = true
        }
        let latency = outputLatency() ?? 0
        let horizon = varispeedStage == .straight ? CMTime.positiveInfinity
            : CMTimeAdd(now, CMTime(seconds: rate * (Self.varispeedLead + latency), preferredTimescale: 90_000))
        for queued in 1 ... Self.varispeedPass {
            guard rate > 0 || varispeedNext != nil, let position = varispeedReader?.position else { break }
            var next = varispeedNext ?? .negativeInfinity
            if next < now {
                // Late, or the first chunk: it goes in just ahead of a running clock, and the source waits for
                // it. The route takes sound its latency ahead, so what is stamped sooner would be lost. Further
                // ahead only when the sound itself starts later.
                let wait = max(rate * (0.02 + latency), varispeedNext == nil ? position - timeline.unbent(now).seconds : 0)
                next = CMTimeAdd(now, CMTime(seconds: wait, preferredTimescale: 90_000))
            }
            guard next < horizon,
                  let chunk = varispeedReader?.read(seconds: Self.varispeedChunk, factor: varispeed, at: next) else { break }
            timeline.bend(at: next.seconds, unbent: position, factor: varispeed, now: now.seconds)
            queueLocked(chunk)
            let duration = CMSampleBufferGetDuration(chunk)
            timeline.holdPublishedTime(at: position + duration.seconds * varispeed)
            varispeedNext = CMTimeAdd(next, duration)
            varispeedNormal = varispeed == 1 ? varispeedNormal + Self.varispeedChunk : 0
            #if DEBUG
            varispeedLongestPass = max(varispeedLongestPass, queued)
            #endif
        }
        // Settled, the timer runs only for what the passes left over.
        guard varispeedStage == .straight else { return }
        if varispeedReader?.position == nil {
            varispeedTimer?.cancel()
            varispeedTimer = nil
        } else if varispeedTimer == nil {
            runVarispeedTimerLocked()
        }
    }

    /// The queue is gone: nothing is bent any more, and what comes next is read at the current speed.
    private func resetVarispeedLocked() {
        timeline.straighten()
        varispeedReader?.removeAll()
        varispeedTimer?.cancel()
        varispeedTimer = nil
        varispeedNext = nil
        if varispeed != 1 {
            followVarispeedLocked()
        } else if varispeedStage != .bypassed {
            varispeedStage = .bypassed
            synchronizer.delaysRateChangeUntilHasSufficientMediaData = true
        }
    }

    /// Whether the audio renderer can accept more samples. The combined demux loop normally paces on the
    /// video renderer; in background-audio-only mode (video dropped) it paces on this instead, so it does
    /// not buffer the rest of the file unbounded.
    var isReadyForMoreMediaData: Bool {
        #if os(iOS) || os(tvOS)
        lock.lock()
        let bypassed = rendererBypassed
        let lead = deliveredBursts.last.map {
            CMTimeAdd(CMSampleBufferGetPresentationTimeStamp($0), CMSampleBufferGetDuration($0)).seconds
                - synchronizer.currentTime().seconds
        }
        lock.unlock()
        // An empty renderer always takes more, so a renderer left out paces on the ring's lead instead.
        if bypassed, let lead { return lead < Self.burstBypassLead }
        #endif
        return renderer.isReadyForMoreMediaData
    }

    /// How far a feeder pacing on `isReadyForMoreMediaData` runs ahead when Remote IO alone plays the
    /// bursts. Well inside the ring (`RemoteIOBurstOutput.bufferSeconds`).
    static let burstBypassLead = 4.0

    /// Flush the audio renderer (call on seek).
    func flush() {
        lock.lock()
        defer { lock.unlock() }
        _clockCommandRevision &+= 1
        _epoch &+= 1
        heldBuffers.removeAll()
        deliveredBursts.removeAll()
        burstPause = nil
        burstPauseHeld.removeAll()
        renderer.flush()
        resetVarispeedLocked()
        #if os(iOS) || os(tvOS)
        burstOutput?.flush()
        burstOutputPending.removeAll()
        #endif
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        _clockCommandRevision &+= 1
        _epoch &+= 1
        playbackEnabled = false
        heldBuffers.removeAll()
        deliveredBursts.removeAll()
        burstPause = nil
        burstPauseHeld.removeAll()
        enqueueHeld = false
        endPreroll()
        // Hosts discard the output after stop. An already-paused clock needs no time reset;
        // its native rate is updated synchronously even while the timebase settles.
        if synchronizer.rate != 0 {
            commandRate(0.0, time: .zero)
        }
        commandedRate = 0
        renderer.flush()
        varispeed = 1
        resetVarispeedLocked()
        varispeedReader = nil
        #if os(iOS) || os(tvOS)
        burstOutputRetired = true
        burstOutputPending.removeAll()
        let stopped = burstOutput
        burstOutput = nil
        // Off `lock`: stopping Remote IO is an IPC round trip.
        if let stopped { DispatchQueue.global(qos: .userInitiated).async { stopped.stop() } }
        #endif
    }

    /// Atomically jump the master clock to a time and resume at a rate. The ONLY way the clock is (re)anchored:
    /// demux loops call it once on the first decoded packet, seek paths call it directly. Avoids the
    /// falling-through-time races that pause -> flush -> setRate would expose.
    func seekClock(to time: CMTime, rate: Float, ifRevision revision: UInt64? = nil) {
        // Asked before taking `lock`: the gate reads the video renderer's state under its own lock.
        let preroll = rate > 0 ? videoPrerollSatisfied?(time.seconds) : nil
        let progress = preroll == false ? videoPrerollProgress?() : nil
        lock.lock()
        defer { lock.unlock() }
        if let revision, revision != _clockCommandRevision { return }
        let rate = playbackEnabled ? rate : 0
        _clockCommandRevision &+= 1
        // Unbent, the axis the reader is on: a stalled clock is restarted without a flush, bends and all.
        if varispeedReader != nil {
            let start = timeline.unbent(timeline.rendererTime(forSource: time)).seconds
            varispeedReader?.start(at: start)
            if varispeedStage == .following, varispeedNext == nil { timeline.holdPublishedTime(at: start) }
        }
        EngineLog.emit("[AudioOutput] seekClock to=\(String(format: "%.3f", time.seconds)) rate=\(rate)", category: .swPlayback)
        endPreroll()
        switch rate > 0 ? preroll : nil {
        case nil:
            commandRate(rate, time: timeline.rendererTime(forSource: time))
        case true?:
            startAfterPreroll(rate: rate, time: time)
        case false?:
            commandRate(0, time: timeline.rendererTime(forSource: time))
            let gen = prerollGeneration
            prerollRate = rate
            let started = CACurrentMediaTime()
            _onPrerollTransition?(PrerollTransition(generation: gen, event: .began))
            let wait = PrerollWait(gen: gen, time: time, started: started,
                                   progress: progress, progressAt: started)
            prerollQueue.async { [weak self] in self?.pollPreroll(wait) }
        }
    }

    // MARK: - Video preroll

    /// Whether the video renderer holds enough to start the clock at a source time: nil when this
    /// session does not preroll, so the clock starts at once as it always has. Set by the software
    /// host (`SampleBufferRenderer.prerollSatisfied(clock:live:)`): the FEL route since #774, every
    /// other VOD route since #800.
    ///
    /// The video queue is filled with the timebase stopped and the clock starts only once that is done,
    /// the same idea as `AVPlayer.preroll(atRate:)`. Starting at full rate the moment
    /// the first packet arrives made the first composed FEL frames late on arrival: five dropped
    /// frames at every start and every seek on an Apple TV 4K (A12). With the preroll, `seekClock`
    /// anchors at rate 0, and the clock starts at the requested rate and the same source time once
    /// the renderer is ready, or after `prerollTimeout`. A pause, a rate change or another seek in the
    /// meantime cancels the start; `stop()` too.
    var videoPrerollSatisfied: (@Sendable (Double) -> Bool?)? {
        get { lock.lock(); defer { lock.unlock() }; return _videoPrerollSatisfied }
        set { lock.lock(); _videoPrerollSatisfied = newValue; lock.unlock() }
    }
    private var _videoPrerollSatisfied: (@Sendable (Double) -> Bool?)?  // guarded by lock

    /// The decoder's progress for the preroll (`VideoDecodingPipeline.framesDecoded`): a hold whose
    /// decoder keeps producing frames, the ones it skips on the way to the target included, may outlast
    /// `prerollTimeout` up to `prerollProgressCap`. nil, or a count that never moves, keeps the plain
    /// timeout.
    var videoPrerollProgress: (@Sendable () -> UInt64)? {
        get { lock.lock(); defer { lock.unlock() }; return _videoPrerollProgress }
        set { lock.lock(); _videoPrerollProgress = newValue; lock.unlock() }
    }
    private var _videoPrerollProgress: (@Sendable () -> UInt64)?  // guarded by lock

    /// Every hold of the clock and its end, in order (`AetherEngine.clockHoldEvents`). Called off main
    /// with `lock` held, so it must not call back into this object.
    var onPrerollTransition: (@Sendable (PrerollTransition) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onPrerollTransition }
        set { lock.lock(); _onPrerollTransition = newValue; lock.unlock() }
    }
    private var _onPrerollTransition: (@Sendable (PrerollTransition) -> Void)?  // guarded by lock

    struct PrerollTransition: Sendable, Equatable {
        let generation: Int
        let event: ClockHoldEvent
    }

    /// How long a preroll may hold the clock with the decoder producing nothing. A decoder that never
    /// delivers must not freeze playback.
    static let prerollTimeout: Double = 2

    /// How long a preroll may hold the clock while the decoder is still producing frames. 4K AV1 in
    /// libdav1d on an Apple TV 4K (A15) took 2.9 to 3.9 s from a seek to its first frame at the target,
    /// so a plain 2 s timeout started the clock 0.6 to 1.6 s ahead of the picture and dropped what it
    /// owed (#800).
    static let prerollProgressCap: Double = 6

    /// How far ahead of now a prerolled start is scheduled. On tvOS the synchronizer lives in another
    /// process, and the display path learns of a rate change about as late as the audio route's output
    /// latency (138 ms measured on HDMI): a clock started "now" has already run that far when the first
    /// frames are judged, and the ones due inside that window drop (3 to 5 a start on the A12 even with
    /// the queue full). Scheduling the start 250 ms out took starts and seeks to 0 drops in every run
    /// (8 of 8, 150 s soaks with 5 seeks; 500 ms was no better).
    static let prerollStartLead: Double = 0.25

    private var prerollGeneration = 0  // guarded by lock
    private var prerollRate: Float?  // guarded by lock; non-nil while a preroll waits: the rate it starts at
    private let prerollQueue = DispatchQueue(label: "aether.audio.preroll", qos: .userInteractive)

    /// Whether a preroll holds the clock at rate 0 to start it later. A host must not read that
    /// standing clock as stalled (AE#549) and restart it.
    var prerollPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return prerollRate != nil
    }

    private struct PrerollWait: Sendable {
        let gen: Int
        let time: CMTime
        let started: CFTimeInterval
        var progress: UInt64?
        var progressAt: CFTimeInterval
    }

    /// Whether a hold that is not ready yet waits on: inside `prerollTimeout` of its start or of the
    /// decoder's last frame, and never past `prerollProgressCap`.
    static func prerollKeepsWaiting(waited: Double, sinceProgress: Double) -> Bool {
        waited < prerollProgressCap && sinceProgress < prerollTimeout
    }

    private func pollPreroll(_ wait: PrerollWait) {
        // A pause, seek or stop since: this chain is over. Without the check every cancelled preroll
        // polled on at 500 Hz, taking both locks, until its gate opened or it timed out.
        lock.lock()
        let current = prerollGeneration == wait.gen && prerollRate != nil
        lock.unlock()
        guard current else { return }
        let ready = videoPrerollSatisfied?(wait.time.seconds) != false
        let now = CACurrentMediaTime()
        var wait = wait
        if let count = videoPrerollProgress?(), count != wait.progress {
            if wait.progress != nil { wait.progressAt = now }
            wait.progress = count
        }
        let waited = now - wait.started
        if !ready, Self.prerollKeepsWaiting(waited: waited, sinceProgress: now - wait.progressAt) {
            let next = wait
            prerollQueue.asyncAfter(deadline: .now() + .milliseconds(2)) { [weak self] in
                self?.pollPreroll(next)
            }
            return
        }
        lock.lock()
        defer { lock.unlock() }
        guard playbackEnabled, prerollGeneration == wait.gen, let rate = prerollRate else { return }
        prerollRate = nil
        EngineLog.emit("[AudioOutput] preroll \(ready ? "ready" : "timed out") after "
                       + "\(String(format: "%.0f", waited * 1000)) ms; starting at t=\(String(format: "%.3f", wait.time.seconds)) rate=\(rate)",
                       category: .swPlayback)
        startAfterPreroll(rate: rate, time: wait.time)
        let release: ClockHoldRelease = ready ? .ready(waitedSeconds: waited) : .timedOut(waitedSeconds: waited)
        _onPrerollTransition?(PrerollTransition(generation: wait.gen, event: .released(release)))
    }

    /// Whether a prerolled start is scheduled on the host clock or handed to the synchronizer at once.
    /// The lead covers the display path's notice of a rate change on a route that plays within it
    /// (HDMI, 80 to 138 ms). A buffered AirPlay route reports 2000 ms: a start scheduled 250 ms out on
    /// it is one the receiver cannot meet, and from the second start of a session on its renderer then
    /// holds the queue and plays nothing while the clock and the picture run (measured on a Sonos and
    /// on a reporter's AirPlay speaker: silent after every seek, audible again after pause and play).
    /// An unscheduled start lets the synchronizer hold the clock until the route sounds.
    static func prerollStartsAtHostTime(outputLatency: Double) -> Bool {
        outputLatency <= prerollStartLead
    }

    /// The route's output latency, asked per start: the route can change inside a session. nil while
    /// no read has landed yet.
    private let outputLatency: @Sendable () -> Double?

    /// Memory only, never the session itself (AE#1287): a start runs under `lock` and, on a seek or
    /// resume, on the main actor, while the session getter can wait seconds on the audio server.
    static let sessionOutputLatency: @Sendable () -> Double? = {
        #if os(iOS) || os(tvOS)
        AudioRouteDescription.routeCache.outputLatency
        #else
        0
        #endif
    }

    /// Starts the clock `prerollStartLead` from now, or at once on a route that plays later than the
    /// lead. Called with `lock` held.
    private func startAfterPreroll(rate: Float, time: CMTime) {
        guard let latency = outputLatency() else {
            // No read has landed yet, so the route may be a buffered one: the start that is safe on every route.
            EngineLog.emit("[AudioOutput] route latency not read yet; starting unscheduled", category: .swPlayback)
            commandRate(rate, time: timeline.rendererTime(forSource: time))
            return
        }
        guard Self.prerollStartsAtHostTime(outputLatency: latency) else {
            EngineLog.emit("[AudioOutput] route latency \(String(format: "%.0f", latency * 1000)) ms exceeds the "
                           + "preroll lead; starting unscheduled", category: .swPlayback)
            commandRate(rate, time: timeline.rendererTime(forSource: time))
            return
        }
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock())
        let host = CMTimeAdd(hostNow, CMTime(seconds: Self.prerollStartLead, preferredTimescale: 1_000_000_000))
        commandRate(rate, time: timeline.rendererTime(forSource: time), atHostTime: host)
    }

    /// Retires the current preroll chain, and reports a hold that was still waiting as cancelled.
    /// Called with `lock` held.
    private func endPreroll() {
        if prerollRate != nil {
            _onPrerollTransition?(PrerollTransition(generation: prerollGeneration, event: .released(.cancelled)))
        }
        prerollGeneration &+= 1
        prerollRate = nil
    }

    private func updatePrerollRate(_ rate: Float, ifRevision revision: UInt64?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let revision, revision != _clockCommandRevision { return false }
        // A stale feeder resume is handled even without a pending preroll. The final clock
        // write checks again in case an explicit pause lands after this preflight.
        guard playbackEnabled else { return true }
        guard prerollRate != nil else { return false }
        _clockCommandRevision &+= 1
        prerollRate = rate
        return true
    }
}

/// Why the bursts went to the renderer after all (`AudioOutput.onBurstOutputFailed`).
struct BurstOutputFailure: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case didNotStart, lost
        /// An interruption took Remote IO. It ends on its own, so the engine waits for its end.
        case interrupted
        /// The audio server restarted under it. Nothing the source did, so a rebuild does not count.
        case servicesReset
    }
    var kind: Kind

    var reason: String {
        switch kind {
        case .didNotStart: "Remote IO did not start"
        case .lost: "Remote IO went away"
        case .interrupted: "Remote IO went away in an interruption"
        case .servicesReset: "Remote IO went away in a media services reset"
        }
    }
    /// Whether it counts toward decoding the source: only what the source's own session ran into.
    var counts: Bool { kind == .didNotStart || kind == .lost }
}
