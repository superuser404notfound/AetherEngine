import Foundation
import AVFoundation
import CoreMedia
import Combine
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Audio-only playback host (lean sibling of `SoftwarePlaybackHost`): FFmpeg decode -> `AVSampleBufferAudioRenderer`
/// for sources with no video track, skipping video decoder/display/HDR/HLS/muxer/loopback. The synchronizer is the
/// master clock; `seekClock(to:rate:)` anchors it once on the first decoded packet (SoftwarePlaybackHost clock-arming
/// pattern), then `currentTime` is polled at 4 Hz off the synchronizer.
///
/// AE#781: the track's producer comes from the same `SoftwareAudioProducerFactory` as the software host's, so a
/// TrueHD Atmos or DTS:X track renders into a speaker bed with its heights under `objectAudioRendering`, and an
/// E-AC-3 JOC track reaches the system's Atmos decoder.
@MainActor
final class AudioPlaybackHost {

    // MARK: - Published state (mirrors SoftwarePlaybackHost surface)

    @Published private(set) var isReady: Bool = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var rate: Float = 0
    /// #376: carries the classification with the message, so the engine can publish both.
    @Published private(set) var failure: PlaybackErrorInfo?
    @Published private(set) var didReachEnd: Bool = false

    // MARK: - Internals

    private var audioDecoder: (any SoftwareAudioProducing)?
    private var audioOutput: AudioOutput?
    private var demuxer: Demuxer?

    /// One demux queue per host so rapid load() calls don't fight over the same execution context.
    private let demuxQueue = DispatchQueue(label: "engine.audio.demux", qos: .userInitiated)

    /// #254: every demuxer reposition runs here, never on the main actor. See
    /// `Demuxer.seekBounded(to:anchorStreamIndex:timeout:on:isSuperseded:)` for why the main actor is
    /// the wrong thread for it. Serial and separate from `demuxQueue`, whose block never returns.
    private let seekQueue = DispatchQueue(label: "engine.audio.seek", qos: .userInitiated)

    /// Read-deadline budget for a reposition (#254). Matches `SoftwarePlaybackHost`.
    private static let seekBudgetSeconds: TimeInterval = 8.0

    /// True while a reposition is awaiting `seekQueue`; gates the 250 ms tick so it cannot republish
    /// the pre-seek synchronizer position over the target this seek already committed to.
    private var seekInFlight = false

    /// Transport intent for the reposition currently in flight (#292; mirrors
    /// `SoftwarePlaybackHost.inFlightSeekResumeIntent`). A seek entering while another is suspended in
    /// its off-main reposition (#254) must not read the `isPlaying` its predecessor cleared.
    private var inFlightSeekResumeIntent = false

    /// AE#1190: whether the seek in flight lands playing, valid only inside a seek window (see
    /// `SoftwarePlaybackHost.seekLandsPlaying`).
    var seekLandsPlaying: Bool { inFlightSeekResumeIntent }

    /// Guards playing/stop flags: read on demux thread every iteration, written on main actor.
    private let flagsLock = NSLock()
    nonisolated(unsafe) private var _isPlaying: Bool = false
    nonisolated(unsafe) private var _stopRequested: Bool = false

    /// Demux thread waits on this while paused so it doesn't busy-loop stacking up packets.
    private let demuxCondition = NSCondition()

    private var audioStreamIndex: Int32 = -1

    /// 250 ms mirror of currentTimeSeconds into published currentTime (matches SoftwarePlaybackHost).
    private var timeTimer: AnyCancellable?

    /// The speed the clock runs at. Locked because the demux loop reads it when it arms the clock.
    nonisolated(unsafe) private var _lastRate: Float = 1.0
    nonisolated private var lastRate: Float {
        get { flagsLock.lock(); defer { flagsLock.unlock() }; return _lastRate }
        set { flagsLock.lock(); _lastRate = newValue; flagsLock.unlock() }
    }

    /// Source-position seconds the host opened at; the demux loop resolves the master clock's anchor from it
    /// and the first decoded sample's PTS (`clockAnchor`). `.zero` on cold start, resume offset on a
    /// start-position load.
    private var initialClockTime: CMTime = .zero

    /// Where the clock is anchored for a first decoded sample at `firstPTS`, and the session zero the host
    /// then subtracts from the raw clock. The anchor stays `initialClockTime` for a source that starts where
    /// it was asked to (a resume lands within `SWClockAnchorPolicy.toleranceSeconds`), and moves to the
    /// sample for one whose timestamps start far past it: a clock at 0 under buffers stamped 3600 s never
    /// reaches them, and the back-pressure gate parks the loop against the gap (audit DEC-102).
    nonisolated static func clockAnchor(initialClockTime: CMTime, firstPTS: CMTime)
        -> (anchor: CMTime, sessionZeroSeconds: Double) {
        let resolution = SWClockAnchorPolicy.resolve(
            initialSeconds: initialClockTime.seconds,
            firstSampleSeconds: firstPTS.isValid ? firstPTS.seconds : Double.nan)
        let anchor = resolution.anchorSeconds == initialClockTime.seconds
            ? initialClockTime
            : CMTime(seconds: resolution.anchorSeconds, preferredTimescale: 90000)
        return (anchor, resolution.sessionZeroSeconds)
    }

    /// The position published for a raw synchronizer time.
    nonisolated static func publishedTime(raw: Double, sessionZeroSeconds: Double) -> Double {
        sessionZeroSeconds > 0 ? max(0, raw - sessionZeroSeconds) : raw
    }

    /// Latched once the first `play()` has spun up the demux loop.
    private var demuxLoopStarted: Bool = false

    /// True between pause() and next play() so play() resumes the synchronizer rate (mirrors SoftwarePlaybackHost.pausedByHost).
    private var pausedByHost: Bool = false

    /// #694: latched when end of media parks the clock (AE#374 on this host). Keeps `play()` from
    /// restarting a clock the source stopped; a seek clears it.
    private var didParkClockAtEnd = false

    /// Shared clock-armed latch (mirrors SoftwarePlaybackHost._clockArmed): demux loop arms once on first decoded
    /// packet; seek() anchors directly and sets this so the loop doesn't snap back to the stale initial anchor.
    nonisolated(unsafe) private var _clockArmed = false
    nonisolated private var clockArmed: Bool {
        get { flagsLock.lock(); defer { flagsLock.unlock() }; return _clockArmed }
        set { flagsLock.lock(); _clockArmed = newValue; flagsLock.unlock() }
    }

    /// Audit DEC-102: the offset between the source's own timestamps and the published position, set once by
    /// the demux loop when it anchors the clock on a first sample that lies past the load anchor (an Ogg
    /// radio stream's granule position, an audio-only TS that joined mid-broadcast). 0 for a source that
    /// starts where it was asked to. Same meaning and same policy as `SoftwarePlaybackHost.clockSessionZero`.
    nonisolated(unsafe) private var _sessionZeroSeconds: Double = 0
    nonisolated private var sessionZeroSeconds: Double {
        get { flagsLock.lock(); defer { flagsLock.unlock() }; return _sessionZeroSeconds }
        set { flagsLock.lock(); _sessionZeroSeconds = newValue; flagsLock.unlock() }
    }

    /// Bumped by every seek(); demux loop resets its enqueue high-water mark on change so the back-pressure
    /// gate can't park against a pre-seek mark after a backward seek.
    nonisolated(unsafe) private var _seekGeneration: UInt64 = 0
    nonisolated private var seekGeneration: UInt64 {
        flagsLock.lock(); defer { flagsLock.unlock() }; return _seekGeneration
    }

    /// Sync hop for seek(to:): NSLock is unavailable directly from async contexts.
    nonisolated private func bumpSeekGeneration() {
        flagsLock.lock(); _seekGeneration &+= 1; flagsLock.unlock()
    }

    nonisolated var isPlaying: Bool {
        get { flagsLock.lock(); defer { flagsLock.unlock() }; return _isPlaying }
        set {
            flagsLock.lock(); _isPlaying = newValue; flagsLock.unlock()
            demuxCondition.lock()
            demuxCondition.broadcast()
            demuxCondition.unlock()
        }
    }

    nonisolated var stopRequested: Bool {
        get { flagsLock.lock(); defer { flagsLock.unlock() }; return _stopRequested }
        set {
            flagsLock.lock(); _stopRequested = newValue; flagsLock.unlock()
            demuxCondition.lock()
            demuxCondition.broadcast()
            demuxCondition.unlock()
        }
    }

    // MARK: - Init

    init() {}

    // MARK: - Load

    func load(
        demuxer dem: Demuxer,
        startPosition: Double?,
        audioSourceStreamIndex: Int32?
    ) async throws {
        if stopRequested {
            dem.markClosed()
            BlockingWork.detached { dem.close() }
            throw CancellationError()
        }
        self.demuxer = dem
        self.duration = dem.duration

        let resolvedAudioIdx: Int32 = audioSourceStreamIndex ?? dem.audioStreamIndex
        guard resolvedAudioIdx >= 0, let aStream = dem.stream(at: resolvedAudioIdx) else {
            throw HostError.noAudioStream
        }

        let aCodecID = aStream.pointee.codecpar?.pointee.codec_id.rawValue ?? 0
        EngineLog.emit(
            "[AudioHost] session start: audioCodecID=\(aCodecID) "
            + "duration=\(String(format: "%.1f", dem.duration))s",
            category: .swPlayback
        )

        // The peeks behind an Atmos route read the head of the file, so this runs before the resume seek.
        let made = try await SoftwareAudioProducerFactory(
            objectAudioRendering: objectAudioRendering,
            rendersDTSXObjectAudio: rendersDTSXObjectAudio,
            audioShaping: audioShaping,
            audioBridgeMode: audioBridgeMode,
            normalizationGainDB: normalizationGainDB,
            dualLayerRoute: false,
            logPrefix: "[AudioHost]",
            isStopped: { [weak self] in self?.stopRequested ?? true },
            atmosPrimerWait: atmosPrimerWait
        ).make(demuxer: dem, streamIndex: resolvedAudioIdx, isLive: false)
        // A stop() can land on the suspensions above. It closed the demuxer, not the new producer.
        guard !stopRequested else {
            made.producer.close()
            return
        }
        let sourceChannels = aStream.pointee.codecpar?.pointee.ch_layout.nb_channels ?? 0
        self.audioDecoder = made.producer
        self.audioRoute = made.route
        self.audioRouteTakesAtmosActivator = made.route.takesAtmosOutputActivator(
            decodesWidePCM: WidePCMLayout.decodesWide(aStream.pointee.codecpar, shaping: audioShaping, mode: audioBridgeMode))
        self.audioShapingApplied = audioShaping.isActive(forSourceChannels: sourceChannels)
            && made.route.carriesShaping(audioShaping)
        self.audioStreamIndex = resolvedAudioIdx
        self.audioOutput = AudioOutput()
        self.audioOutput?.volume = volume

        if let start = startPosition, start.isFinite, start > 0 {
            // #254: same off-main, deadline-bounded reposition the transport seek uses. Also load()'s
            // only suspension point, so the only place a stop() can land mid-load.
            _ = await dem.seekBounded(to: start, timeout: Self.seekBudgetSeconds, on: seekQueue)
            guard !stopRequested else { return }
            initialClockTime = CMTime(seconds: start, preferredTimescale: 90000)
            currentTime = start
        } else {
            initialClockTime = .zero
        }
        // Only the compressed E-AC-3 JOC route waits here; the first enqueue is after load().
        await SoftwarePlaybackHost.awaitAtmosPrimer(for: made.route, wait: atmosPrimerWait)
        guard !stopRequested else { return }

        startTimeUpdates()
        isReady = true
        // Demux loop only spins up once play() fires.
    }

    // MARK: - Transport

    func play() {
        audioOutput?.setPlaybackEnabled(true)
        // Resume the synchronizer a pause() froze (rate 0). Guarded on demuxLoopStarted so a pause() before
        // first play() doesn't eager-start the un-anchored synchronizer (would tick the clock through spin-up
        // and drop the first samples; clock is armed off the first decoded sample).
        switch RendererClockResume.onPlay(
            hostPaused: pausedByHost,
            clockArmed: clockArmed && demuxLoopStarted,
            synchronizerRate: audioOutput?.rate ?? 0,
            // This host has no rebuffer that stops the clock.
            rebuffering: false,
            parkedAtEndOfMedia: didParkClockAtEnd
        ) {
        case .resumeHostPause:
            pausedByHost = false
            // Armed, not just started: a pause and play before the first sample would otherwise start
            // the un-anchored synchronizer (#107). The arm starts it at lastRate itself.
            if clockArmed {
                audioOutput?.setRate(lastRate)
            }
        case .restartStalledClock:
            // AE#549, same wedge as the software host: a system interruption stops this clock without
            // going through pause(), and until now no door here could start it again.
            if let aOut = audioOutput {
                EngineLog.emit(
                    "[AudioHost] AE#549: the clock stopped without a pause of ours; restarting at "
                    + "\(String(format: "%.3f", aOut.currentTimeSeconds))s rate=\(lastRate) "
                    + "(was \(aOut.rate), renderer self-flushes=\(aOut.automaticFlushCount))",
                    category: .swPlayback
                )
                aOut.seekClock(to: aOut.currentTime, rate: lastRate)
            }
        case .none:
            break
        }
        if !demuxLoopStarted {
            demuxLoopStarted = true
            startDemuxLoop()
        }
        // Demux loop calls seekClock(to:rate:) on the first decoded packet so master-clock time-zero aligns
        // with that sample's PTS. Eager-starting against an empty queue would drop the first samples (silent gap).
        rate = lastRate
        isPlaying = true
        inFlightSeekResumeIntent = true
    }

    #if DEBUG
    /// AE#549 drill, same shape as the software host: stop the master clock behind the host's back.
    func stallClockForTesting() -> Bool {
        guard let aOut = audioOutput, clockArmed, demuxLoopStarted else { return false }
        aOut.pause()
        return true
    }

    var clockRateForTesting: Float? { audioOutput?.rate }
    var resumeRateForTesting: Float { lastRate }
    var clockSecondsForTesting: Double? { audioOutput?.currentTimeSeconds }
    var isClockArmedForTesting: Bool { clockArmed }
    var sessionZeroForTesting: Double { sessionZeroSeconds }
    var outputVolumeForTesting: Float? { audioOutput?.volume }
    #endif

    func pause() {
        // Stops the clock, and also covers the moment before it arms. The demux loop can be between
        // reading the rate and arming, and a disabled output arms at 0 instead of starting a clock
        // this pause meant to stop.
        audioOutput?.setPlaybackEnabled(false)
        pausedByHost = true
        rate = 0
        isPlaying = false
        inFlightSeekResumeIntent = false
    }

    func setRate(_ newRate: Float) {
        // #436: zero is a pause, not a speed; see SoftwarePlaybackHost.setRate.
        if newRate == 0 {
            pause()
            return
        }
        lastRate = newRate
        rate = newRate
        // Never rate-change the un-anchored synchronizer (#107 on the software host). The arming
        // seekClock reads lastRate, and the correction after it covers a rate that lands in between.
        // A paused or ended session keeps the rate for the next play() and does not start (#730).
        if clockArmed, isPlaying {
            audioOutput?.setRate(newRate)
        }
    }

    func setResumeRate(_ rate: Float) {
        guard rate != 0 else { return }
        lastRate = rate
    }

    /// #254: the demuxer reposition is awaited off the main actor, for the reason
    /// `Demuxer.seekBounded(to:anchorStreamIndex:timeout:on:isSuperseded:)` documents. Same defect as
    /// `SoftwarePlaybackHost.seek`, same shape, only without the video half.
    @discardableResult
    func seek(to seconds: Double) async -> Demuxer.RepositionOutcome {
        guard let dem = demuxer else { return .stalled }
        // Drop the demux loop's enqueue high-water mark; after a backward seek the stale mark would park the
        // back-pressure gate until the clock walked back up to the pre-seek position (minutes of silence).
        // Hoisted above the reposition (#254): it is also the fence the reposition tests for supersession,
        // and it invalidates in-flight packets from the moment the seek starts rather than after it.
        bumpSeekGeneration()
        let generation = seekGeneration
        didParkClockAtEnd = false
        // #292: inside another seek's window `isPlaying` is that seek's parked flag, not the transport's
        // intent. Inherit what it captured, and hand the same value on to whoever supersedes this one.
        let wasPlaying = SeekResumeIntent.resolve(isPlaying: isPlaying,
                                                  seekInFlight: seekInFlight,
                                                  inFlightIntent: inFlightSeekResumeIntent)
        inFlightSeekResumeIntent = wasPlaying
        isPlaying = false

        audioDecoder?.flush()
        audioOutput?.flush()

        // `seconds` is the published axis; the demuxer and the synchronizer clock speak the source's own
        // timestamps, so the target is carried over before it reaches either (audit DEC-102).
        let sourceSeconds = SWClockAnchorPolicy.sourceSeconds(
            forSession: seconds, sessionZeroSeconds: sessionZeroSeconds)
        currentTime = seconds
        seekInFlight = true
        let outcome = await dem.seekBounded(
            to: sourceSeconds, timeout: Self.seekBudgetSeconds, on: seekQueue,
            isSuperseded: { [weak self] in self?.seekGeneration != generation })
        guard seekGeneration == generation, !stopRequested else { return .superseded }
        seekInFlight = false
        if outcome == .stalled {
            EngineLog.emit(
                "[AudioHost] reposition to \(String(format: "%.2f", seconds))s did not complete within "
                + "\(String(format: "%.0f", Self.seekBudgetSeconds))s; read position is undefined",
                category: .swPlayback
            )
        }
        currentTime = seconds

        let targetTime = CMTime(seconds: sourceSeconds, preferredTimescale: 90000)
        guard demuxLoopStarted else {
            // Cold seek (no play() yet): stash target so the loop's first decoded packet anchors there, not at .zero.
            initialClockTime = targetTime
            return outcome
        }
        // #292: read the intent at the landing, not what this seek captured on entry, so a `pause()` or
        // `play()` issued during the reposition still decides (mirrors SoftwarePlaybackHost).
        if inFlightSeekResumeIntent {
            audioOutput?.seekClock(to: targetTime, rate: lastRate)
            isPlaying = true
        } else {
            // Paused seek: anchor at target rate 0 so play() resumes from the SEEK position not the stale
            // pre-seek clock (mirrors SoftwarePlaybackHost's VOD path).
            audioOutput?.seekClock(to: targetTime, rate: 0)
            pausedByHost = true
        }
        // Clock is now positioned; demux loop must not re-arm it at the stale initial anchor.
        clockArmed = true
        return outcome
    }

    func stop() {
        let held = stopDetachingDemuxer()
        held?.close()
    }

    func stopDetachingDemuxer() -> Demuxer? {
        demuxer?.markClosed()
        stopRequested = true
        isPlaying = false
        seekInFlight = false
        timeTimer?.cancel()
        timeTimer = nil

        audioOutput?.stop()
        audioOutput = nil
        audioDecoder?.close()
        audioDecoder = nil
        let heldDemuxer = demuxer
        demuxer = nil

        isReady = false
        return heldDemuxer
    }

    /// From `LoadOptions.objectAudioRendering` (AE#781): how a TrueHD Atmos, DTS:X or E-AC-3 JOC
    /// track is delivered. `.off` keeps the PCM decode every audio-only session had.
    var objectAudioRendering: ObjectAudioRendering = .off
    /// From `LoadOptions.rendersDTSXObjectAudio`: false keeps DTS on the PCM decode (AE#1060).
    var rendersDTSXObjectAudio = true
    /// The route the session's track took, `.pcm` until a load picked one.
    private(set) var audioRoute: SoftwareAtmosRoute = .pcm
    /// The route needs `AtmosOutputActivator` on tvOS (`SoftwareAtmosRoute.takesAtmosOutputActivator`).
    private(set) var audioRouteTakesAtmosActivator = false
    /// AE#923: whether `audioShaping` reaches the output on this session's route.
    private(set) var audioShapingApplied = false
    /// `LiveTelemetry.objectAudio` for a rendered bed, nil on every other route.
    var objectAudioActivity: ObjectAudioActivity? { audioDecoder?.objectAudioActivity }
    /// How the host waits for the Atmos decoder registration. Replaced by tests.
    var atmosPrimerWait: @MainActor () async -> Void = { await AtmosDecoderPrimer.shared.ensurePrimed() }

    /// #660: held here, not only on the output, because the engine sets it before `load()` builds one.
    /// AE#923: the host's audio shaping, handed to the decoder when the session opens.
    var audioShaping = AudioShaping()

    /// From `LoadOptions.audioBridgeMode`: a 7.1.4 or 9.1.6 PCM bed plays at full width only under
    /// `.lossless` (`WidePCMLayout`).
    var audioBridgeMode: AudioBridgeMode = .surroundCompat

    /// Sodalite#242: the track's loudness correction in dB, nil for none. Live: reaches the running
    /// decoder, which ramps to it over one buffer.
    var normalizationGainDB: Double? {
        didSet { audioDecoder?.normalizationGainDB = normalizationGainDB }
    }

    /// What the normalization stage did over this session.
    var normalizationStatistics: NormalizationGainProcessor.Statistics? { audioDecoder?.normalizationStatistics }

    var normalizationReport: NormalizationGainReport? {
        let stats = normalizationStatistics
        if let decoder = audioDecoder, !decoder.appliesNormalization {
            guard let requested = normalizationGainDB.map(NormalizationGainProcessor.clampedGainDB) else { return nil }
            return NormalizationGainReport(requestedDB: requested, appliedDB: 0, host: .ffmpeg, stage: .none,
                                           note: "the E-AC-3 Atmos route hands the track to the system decoder, "
                                               + "so no stage of the engine's sees its PCM")
        }
        guard let requested = normalizationGainDB.map(NormalizationGainProcessor.clampedGainDB) else {
            // Cleared mid-session: the stage ran and stays at 0 dB.
            guard stats != nil else { return nil }
            return NormalizationGainReport(requestedDB: 0, appliedDB: 0, host: .ffmpeg, stage: .decoder,
                                           statistics: stats, note: nil)
        }
        return NormalizationGainReport(requestedDB: requested, appliedDB: requested, host: .ffmpeg,
                                       stage: .decoder, statistics: stats, note: nil)
    }

    var volume: Float = 1.0 {
        didSet { audioOutput?.volume = volume }
    }

    // MARK: - Demux loop

    private func startDemuxLoop() {
        guard let dem = demuxer else { return }
        let aDec = audioDecoder
        let aOut = audioOutput
        let aIdx = audioStreamIndex
        let condition = demuxCondition
        let initialClock = initialClockTime
        // Read when the clock arms, not when the loop starts: a host setRate between play() and the
        // first decoded sample is the speed the clock has to start at (same rule as the software host).
        let armingRate: @Sendable () -> Float = { [weak self] in self?.lastRate ?? 1.0 }
        let getIsPlaying: @Sendable () -> Bool = { [weak self] in self?.isPlaying ?? false }
        let getStopRequested: @Sendable () -> Bool = { [weak self] in self?.stopRequested ?? true }
        let getClockArmed: @Sendable () -> Bool = { [weak self] in self?.clockArmed ?? true }
        let setClockArmed = makeClockArmCallback(audioOutput: aOut)
        let getSeekGeneration: @Sendable () -> UInt64 = { [weak self] in self?.seekGeneration ?? 0 }
        let onClockAnchored: @Sendable (Double) -> Void = { [weak self] zero in self?.sessionZeroSeconds = zero }
        let onError: @Sendable (String, PlaybackErrorKind?) -> Void = { [weak self] msg, kind in
            Task { @MainActor [weak self] in
                self?.failure = PlaybackErrorInfo(kind: kind ?? .audioSessionFailed, message: msg)
            }
        }
        let onEnd: @Sendable (UInt64, Double) -> Void = { [weak self] generation, lastEnqueuedEnd in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == generation else { return }
                self.parkClockAtEndOfMedia(lastEnqueuedEnd: lastEnqueuedEnd)
                self.didReachEnd = true
                self.isPlaying = false
            }
        }

        demuxQueue.async {
            Self.runDemuxLoop(
                demuxer: dem,
                audioDecoder: aDec,
                audioOutput: aOut,
                audioStreamIndex: aIdx,
                condition: condition,
                initialClockTime: initialClock,
                armingRate: armingRate,
                isPlaying: getIsPlaying,
                stopRequested: getStopRequested,
                clockArmed: getClockArmed,
                armClock: setClockArmed,
                onClockAnchored: onClockAnchored,
                seekGeneration: getSeekGeneration,
                onError: onError,
                onEnd: onEnd
            )
        }
    }

    /// Latches the clock armed for the demux loop and reconciles the transport on the main actor.
    ///
    /// The loop reads the rate, arms the clock and latches a statement later, while `setRate` and
    /// `pause()` only touch a clock they find armed. A call landing between the two would be lost
    /// (AE#1186), so the main actor applies what the transport says now. The revision makes any clock
    /// command issued after the arm win over this correction. Same shape as the software host's.
    private func makeClockArmCallback(audioOutput aOut: AudioOutput?) -> @Sendable () -> Void {
        { [weak self] in
            guard let self, let aOut else { return }
            let generation = self.seekGeneration
            let revision = aOut.clockCommandRevision
            self.clockArmed = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.audioOutput === aOut, self.seekGeneration == generation else { return }
                // A short file can reach its end before this runs. It may still play its queued
                // tail, but an explicit pause before the arm wins.
                guard self.pausedByHost || (!self.didParkClockAtEnd && !self.didReachEnd) else { return }
                // `setRate` skips a rate the output already commanded, so an arm that read the
                // right rate costs nothing here.
                aOut.setRate(self.isPlaying ? self.lastRate : 0, ifRevision: revision)
            }
        }
    }

    /// Audio-only demux loop: reads packets, decodes audio, enqueues CMSampleBuffers, anchors the clock once on
    /// the first decoded packet. Non-audio discarded; EOF flushes decoder and signals end.
    nonisolated private static func runDemuxLoop(
        demuxer: Demuxer,
        audioDecoder: (any SoftwareAudioProducing)?,
        audioOutput: AudioOutput?,
        audioStreamIndex: Int32,
        condition: NSCondition,
        initialClockTime: CMTime,
        armingRate: @Sendable () -> Float,
        isPlaying: @Sendable () -> Bool,
        stopRequested: @Sendable () -> Bool,
        clockArmed: @Sendable () -> Bool,
        armClock: @Sendable () -> Void,
        onClockAnchored: @Sendable (Double) -> Void,
        seekGeneration: @Sendable () -> UInt64,
        onError: @Sendable (String, PlaybackErrorKind?) -> Void,
        onEnd: @Sendable (UInt64, Double) -> Void
    ) {
        // Clock-armed latch is SHARED with the host: anchor the clock exactly once on the first decoded packet.
        // seekClock is NOT idempotent (re-sets rate+time), so per-packet calls would snap the clock back ~47x/sec
        // and freeze playback. seek() arms it itself so the loop doesn't override the seek anchor.

        // Bound how far the demuxer runs ahead of the clock. Without this the loop bursts the ENTIRE file's
        // packets, hits readPacket()==nil (demuxer EOF) in ~1-2s, fires onEnd() while audio is still playing out
        // of the renderer, and the host advances early. Pacing to maxBufferAhead lands demuxer-EOF near actual
        // playback end and bounds decoded-PCM memory in the renderer.
        let maxBufferAhead: Double = 8.0
        // Source-time seconds of the last sample handed to the renderer. lastEnqueuedEnd and currentTimeSeconds
        // share the source-PTS timeline (the clock is anchored on the source axis, see `clockAnchor`), so their
        // difference is seconds queued ahead.
        var lastEnqueuedEnd: Double = 0
        var seenSeekGeneration = seekGeneration()

        func demuxIteration() -> Bool {
            if !isPlaying() {
                condition.lock()
                while !isPlaying() && !stopRequested() {
                    autoreleasepool {
                        _ = condition.wait(until: Date(timeIntervalSinceNow: 0.5))
                    }
                }
                condition.unlock()
                return true
            }

            // A seek invalidates the enqueue high-water mark: a stale pre-seek value after a backward seek
            // would park the gate below until the clock walked back up.
            let gen = seekGeneration()
            if gen != seenSeekGeneration {
                seenSeekGeneration = gen
                lastEnqueuedEnd = 0
            }

            // Back-pressure: once the clock runs, don't outrun it by more than maxBufferAhead. Skipped until
            // the clock is armed so the initial buffer can prime.
            if clockArmed(), let aOut = audioOutput {
                while !stopRequested() && isPlaying()
                    && (lastEnqueuedEnd - aOut.currentTimeSeconds) > maxBufferAhead {
                    autoreleasepool {
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                }
                if stopRequested() { return false }
            }

            // Audit DEC-106: read before the packet, so a flush landing anywhere after this retires every
            // buffer decided on below, inside `enqueue`, where the comparison is atomic with the enqueue.
            let epochBeforeRead = audioOutput?.epoch ?? 0
            // The same for the producer: the APAC one anchors a whole run on the packet it takes first,
            // so a packet read before a seek's flush must not reach it after (AE#492 for audio).
            let feedEpochBeforeRead = audioDecoder?.feedEpoch ?? 0
            let packet: UnsafeMutablePointer<AVPacket>?
            do {
                packet = try demuxer.readPacket()
            } catch {
                // Audit SEG-104: a stop closes the demuxer, which aborts a parked read. That is the
                // stop arriving, not a playback failure.
                if stopRequested() { return false }
                EngineLog.emit("[AudioHost] demux read failed: \(error)", category: .swPlayback)
                onError("Playback error: \(error.localizedDescription)", PlaybackErrorKind.decryptionKind(of: error))
                return false
            }

            guard let packet else {
                // Drain decoder-delay frames + the sub-threshold tail and enqueue them before flush()
                // discards pending; extend the high-water mark so the playthrough wait below covers the
                // tail. flush() alone dropped the final ~21ms+ of every audio-only title.
                if let aDec = audioDecoder, let aOut = audioOutput,
                   seekGeneration() == seenSeekGeneration {
                    // Audit DEC-2: a seek's flush can land inside the drain, as in `decode` below.
                    let drained = aDec.endOfStream()
                    let tail = seekGeneration() == seenSeekGeneration ? drained : []
                    var tailAccepted = true
                    for buf in tail {
                        guard aOut.enqueue(sampleBuffer: buf, ifEpoch: epochBeforeRead) else {
                            tailAccepted = false
                            break
                        }
                    }
                    if tailAccepted, let last = tail.last {
                        let end = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(last))
                            + CMTimeGetSeconds(CMSampleBufferGetDuration(last))
                        if end.isFinite, end > lastEnqueuedEnd { lastEnqueuedEnd = end }
                    }
                }
                audioDecoder?.flush()
                // Demuxer EOF is NOT end-of-track: renderer still has up to maxBufferAhead seconds queued.
                // Wait for the clock to play through before signaling end, else host advances seconds early.
                var seekedAway = false
                while !stopRequested()
                    && (audioOutput?.currentTimeSeconds ?? lastEnqueuedEnd) < lastEnqueuedEnd - 0.25 {
                    autoreleasepool {
                        // A seek during the drain re-positions the demuxer so EOF no longer holds. Without this check
                        // the drain played silence up to the stale high-water mark then fired onEnd(), skipping the seek.
                        if seekGeneration() != seenSeekGeneration {
                            seekedAway = true
                        } else {
                            Thread.sleep(forTimeInterval: 0.1)
                        }
                    }
                    if seekedAway { break }
                }
                if seekedAway { return true }
                if seekGeneration() != seenSeekGeneration { return true }
                onEnd(seenSeekGeneration, lastEnqueuedEnd)
                return false
            }

            // A seek landed while this packet was in flight: it predates the seek's renderer flush, so enqueueing
            // would park a stale-position buffer in the fresh queue. Discard and re-read at the new position.
            if seekGeneration() != seenSeekGeneration {
                av_packet_unref(packet)
                av_packet_free_safe(packet)
                return true
            }

            if packet.pointee.stream_index == audioStreamIndex,
               let aDec = audioDecoder, let aOut = audioOutput {
                let buffers = aDec.decode(packet: packet, epoch: feedEpochBeforeRead)
                // Audit DEC-2 (the AE#491 rule on the audio-only host): the seek's flush can land
                // inside `decode`, so the buffers are checked out again.
                if seekGeneration() != seenSeekGeneration {
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    return true
                }
                for buf in buffers {
                    guard aOut.enqueue(sampleBuffer: buf, ifEpoch: epochBeforeRead) else {
                        av_packet_unref(packet)
                        av_packet_free_safe(packet)
                        return true
                    }
                }
                if let last = buffers.last {
                    let end = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(last))
                        + CMTimeGetSeconds(CMSampleBufferGetDuration(last))
                    if end.isFinite, end > lastEnqueuedEnd { lastEnqueuedEnd = end }
                }
                if !clockArmed(), !buffers.isEmpty {
                    let resolved = clockAnchor(
                        initialClockTime: initialClockTime,
                        firstPTS: CMSampleBufferGetPresentationTimeStamp(buffers[0]))
                    if resolved.sessionZeroSeconds > 0 {
                        EngineLog.emit(
                            "[AudioHost] clock anchored at the first sample: "
                            + "anchor=\(String(format: "%.3f", resolved.anchor.seconds))s "
                            + "(load anchor \(String(format: "%.3f", initialClockTime.seconds))s, "
                            + "sessionZero=\(String(format: "%.3f", resolved.sessionZeroSeconds))s)",
                            category: .swPlayback
                        )
                        // Before the clock moves, so no tick can publish the raw position in between.
                        onClockAnchored(resolved.sessionZeroSeconds)
                    }
                    aOut.seekClock(to: resolved.anchor, rate: armingRate())
                    armClock()
                }
            }

            av_packet_unref(packet)
            av_packet_free_safe(packet)
            return true
        }

        while !stopRequested() {
            let keepGoing: Bool = autoreleasepool {
                demuxIteration()
            }
            if !keepGoing { break }
        }
    }

    /// #694: stop the master clock on the last sample instead of letting it free-run past the end
    /// (AE#374 on the software host). The playthrough wait in the demux loop releases up to 0.25 s
    /// before the last enqueued sample, so the park is deferred by what is still queued: parking stops
    /// the renderer too and an immediate park would cut that tail. Either way the clock stops on the
    /// last sample, not where it stands when the park runs.
    private func parkClockAtEndOfMedia(lastEnqueuedEnd: Double) {
        guard !didParkClockAtEnd else { return }
        didParkClockAtEnd = true
        guard clockArmed, let aOut = audioOutput else { return }
        let tail = SoftwareEndOfMediaClock.tailPlayoutSeconds(
            clockSeconds: aOut.currentTimeSeconds,
            lastAudioPts: lastEnqueuedEnd
        )
        guard tail > 0 else { return parkClockNow(notAfter: lastEnqueuedEnd) }
        let generation = seekGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(tail * 1_000_000_000))
            guard let self, self.seekGeneration == generation, self.didParkClockAtEnd else { return }
            self.parkClockNow(notAfter: lastEnqueuedEnd)
        }
    }

    private func parkClockNow(notAfter latest: Double) {
        guard !stopRequested, let aOut = audioOutput else { return }
        aOut.pause(notAfter: latest)
        rate = 0
        EngineLog.emit(
            "[AudioHost] end of media: clock parked at "
            + "\(String(format: "%.3f", aOut.currentTimeSeconds))s",
            category: .swPlayback
        )
    }

    // MARK: - Time updates

    private func startTimeUpdates() {
        timeTimer = Timer.publish(every: 0.25, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, let aOut = self.audioOutput else { return }
                // #254: a reposition in flight holds `currentTime` at its target; the synchronizer is
                // still on the pre-seek anchor and would drag the published position backwards.
                guard !self.seekInFlight else { return }
                let t = aOut.currentTimeSeconds
                if t.isFinite, t >= 0 {
                    self.currentTime = Self.publishedTime(raw: t, sessionZeroSeconds: self.sessionZeroSeconds)
                }
            }
    }

    // MARK: - Errors

    enum HostError: Error, LocalizedError {
        case noAudioStream

        var errorDescription: String? {
            switch self {
            case .noAudioStream: return "Source has no audio stream"
            }
        }
    }
}
