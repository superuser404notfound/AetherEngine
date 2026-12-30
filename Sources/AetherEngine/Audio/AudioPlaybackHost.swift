import Foundation
import AVFoundation
import CoreMedia
import Combine
import os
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
    /// AE#1288: bumps once per crossing into a joined item, after `duration` and the route describe it.
    @Published private(set) var crossedIntoNext: Int = 0
    /// The handover token of the item the last crossing went into, set before `crossedIntoNext` bumps.
    private(set) var lastCrossedToken: String?
    /// Called with the handover token when an open next item turns out to need another audio route than
    /// the item before it (`joinKeepsOutputRoute`). The engine takes it back and stages it as a fallback.
    var nextItemJoinsAsFallback: ((String?) -> Void)?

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

    /// Guards playing/stop/rate flags and wakes the paused demux thread.
    private nonisolated let transport = RendererTransportFlags()

    /// The clock second of the last sample, once the demux loop drains the last item with nothing to
    /// join. The renderer clock runs on past it until the end parks it, and a main actor held up (a tick
    /// or the end's own task late) published that overrun: 4.5 s into a 1.6 s item. Time is published up
    /// to here and no further. A seek or a join takes it back. Stamped with the seek generation the loop
    /// read under, so a value written just after a seek cleared it is ignored instead of trusted.
    private nonisolated let mediaEndOnClock = OSAllocatedUnfairLock<(generation: UInt64, end: Double)?>(initialState: nil)

    private var audioStreamIndex: Int32 = -1

    /// The items this session plays and the next one it was handed, shared with the demux loop (AE#1288).
    nonisolated let chain = AudioJoinChain()

    /// Reports the network phase of a next item the loop opens at the join, as `load` did for the first.
    var networkPhaseSink: (@Sendable (ReaderNetworkPhase) -> Void)?

    /// 250 ms mirror of currentTimeSeconds into published currentTime (matches SoftwarePlaybackHost).
    private var timeTimer: AnyCancellable?

    /// The speed the clock runs at. Locked because the demux loop reads it when it arms the clock.
    nonisolated private var lastRate: Float {
        get { transport.lastRate }
        set { transport.lastRate = newValue }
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
        get { transport.lock.lock(); defer { transport.lock.unlock() }; return _clockArmed }
        set { transport.lock.lock(); _clockArmed = newValue; transport.lock.unlock() }
    }

    /// Audit DEC-102: the offset between the source's own timestamps and the published position, set once by
    /// the demux loop when it anchors the clock on a first sample that lies past the load anchor (an Ogg
    /// radio stream's granule position, an audio-only TS that joined mid-broadcast). 0 for a source that
    /// starts where it was asked to. Same meaning and same policy as `SoftwarePlaybackHost.clockSessionZero`.
    nonisolated(unsafe) private var _sessionZeroSeconds: Double = 0
    nonisolated private var sessionZeroSeconds: Double {
        get { transport.lock.lock(); defer { transport.lock.unlock() }; return _sessionZeroSeconds }
        set { transport.lock.lock(); _sessionZeroSeconds = newValue; transport.lock.unlock() }
    }

    /// Bumped by every seek(); demux loop resets its enqueue high-water mark on change so the back-pressure
    /// gate can't park against a pre-seek mark after a backward seek.
    nonisolated(unsafe) private var _seekGeneration: UInt64 = 0
    nonisolated private var seekGeneration: UInt64 {
        transport.lock.lock(); defer { transport.lock.unlock() }; return _seekGeneration
    }

    /// Seeks started and seeks landed (AE#1288 review). A read made while they differ ran against a
    /// reposition still in flight, so an end of file from it may be stale and must not start a join.
    nonisolated(unsafe) private var _seeksStarted: UInt64 = 0
    nonisolated(unsafe) private var _seeksLanded: UInt64 = 0
    nonisolated private var seekWindow: (started: UInt64, landed: UInt64) {
        transport.lock.lock(); defer { transport.lock.unlock() }
        return (_seeksStarted, _seeksLanded)
    }
    nonisolated private func beginSeekWindow() -> UInt64 {
        transport.lock.lock(); defer { transport.lock.unlock() }
        _seeksStarted &+= 1
        return _seeksStarted
    }
    nonisolated private func endSeekWindow(_ number: UInt64) {
        transport.lock.lock(); _seeksLanded = max(_seeksLanded, number); transport.lock.unlock()
    }

    /// Sync hop for seek(to:): NSLock is unavailable directly from async contexts.
    nonisolated private func bumpSeekGeneration() {
        transport.lock.lock(); _seekGeneration &+= 1; transport.lock.unlock()
    }

    nonisolated var isPlaying: Bool {
        get { transport.isPlaying }
        set { transport.isPlaying = newValue }
    }

    nonisolated var stopRequested: Bool {
        get { transport.stopRequested }
        set { transport.stopRequested = newValue }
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

        let resolvedAudioIdx: Int32 = audioSourceStreamIndex.flatMap { dem.isSelectableAudioStream($0) ? $0 : nil }
            ?? dem.audioStreamIndex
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
        let made = try await makeProducer(demuxer: dem, streamIndex: resolvedAudioIdx,
                                          normalizationGainDB: normalizationGainDB)
        // A stop() can land on the suspensions above. It closed the demuxer, not the new producer.
        guard !stopRequested else {
            made.producer.close()
            return
        }
        self.audioDecoder = made.producer
        self.audioRoute = made.route
        self.audioRouteTakesAtmosActivator = made.takesAtmosActivator
        self.audioStreamIndex = resolvedAudioIdx
        var itemRoute = made.route
        #if DEBUG
        if let route = loadedRouteOverrideForTesting { itemRoute = route }
        #endif
        chain.setActive(AudioHostItem(
            demuxer: dem, producer: made.producer, streamIndex: resolvedAudioIdx, route: itemRoute,
            takesAtmosActivator: made.takesAtmosActivator, duration: dem.duration,
            normalizationGainDB: normalizationGainDB, timeline: nil, ptsShift: .zero, token: nil))
        self.audioOutput = AudioOutput()
        self.audioOutput?.onBurstOutputFailed = bitstreamOutputFailed
        #if os(iOS) || os(tvOS)
        self.audioOutput?.setNamesBurstMediaClock(bitstreamPassthrough.namesMediaClock)
        #endif
        if case .bitstream = made.route { self.audioOutput?.keepsBurstsAcrossPause = true }
        self.audioOutput?.volume = volume
        if made.route == .pcm {
            audioOutput?.allowVarispeed()
            audioOutput?.setVarispeed(Double(varispeed))
        }

        if let start = startPosition, start.isFinite, start > 0 {
            // #254: same off-main, deadline-bounded reposition the transport seek uses. One of several
            // suspension points in load() (the producer's peeks and the primer wait are others), and a
            // stop() during any of them closes the demuxer: nothing reads `dem` or `aStream` after one
            // without the stop check.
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
        #if DEBUG
        audioOutput?.enqueueObserverForTesting = enqueueObserverForTesting
        #endif

        startTimeUpdates()
        isReady = true
        // Demux loop only spins up once play() fires.
    }

    /// The producer for one item, the same for the item a session opens with and for every item it
    /// joins (AE#1288), with the same factory and the same shaping, bridge and object-audio options.
    func makeProducer(demuxer dem: Demuxer, streamIndex: Int32,
                              normalizationGainDB gain: Double?) async throws -> AudioProducerBuild {
        let made = try await SoftwareAudioProducerFactory(
            objectAudioRendering: objectAudioRendering,
            bitstreamPassthrough: bitstreamPassthrough,
            rendersDTSXObjectAudio: rendersDTSXObjectAudio,
            audioShaping: audioShaping,
            audioBridgeMode: audioBridgeMode,
            normalizationGainDB: gain,
            dualLayerRoute: false,
            logPrefix: "[AudioHost]",
            isStopped: { [weak self] in self?.stopRequested ?? true },
            atmosPrimerWait: atmosPrimerWait
        ).make(demuxer: dem, streamIndex: streamIndex, isLive: false)
        let decodesWide = dem.stream(at: streamIndex)?.pointee.codecpar.map {
            WidePCMLayout.decodesWide($0, shaping: audioShaping, mode: audioBridgeMode)
        } ?? false
        return AudioProducerBuild(
            producer: made.producer, route: made.route,
            takesAtmosActivator: made.route.takesAtmosOutputActivator(decodesWidePCM: decodesWide))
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
            RendererClockResume.restartStalledClock(
                audioOutput: audioOutput, rate: lastRate, logPrefix: "[AudioHost]"
            )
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
        let seekNumber = beginSeekWindow()
        defer { endSeekWindow(seekNumber) }
        bumpSeekGeneration()
        let generation = seekGeneration
        didParkClockAtEnd = false
        mediaEndOnClock.withLock { $0 = nil }
        // AE#1288. Before the crossing the loop may already read the next item. A seek sends it back
        // to the item the clock plays, and the next one waits again for that item's end.
        let reverted = chain.revertAhead()
        reverted.displaced?.close()
        // Only woken here. The loop may be inside this read, and a reader closed under it fails the
        // read, which reads as a playback error. The loop closes the item once it is out.
        reverted.interrupting?.interruptParkedPacketRead()
        if reverted.reverted {
            EngineLog.emit("[AudioHost] AE#1288 seek before the join: the next item is pending again", category: .swPlayback)
        }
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
        // timestamps, so the target is carried over before it reaches either (audit DEC-102). A joined
        // item publishes its own time, and its samples sit shifted on the renderer timeline (AE#1288).
        let sourceSeconds: Double
        let clockSeconds: Double
        if let timeline = chain.active?.timeline {
            sourceSeconds = timeline.sourceSeconds(itemTime: seconds)
            clockSeconds = timeline.timelineSeconds(itemTime: seconds)
        } else {
            sourceSeconds = SWClockAnchorPolicy.sourceSeconds(
                forSession: seconds, sessionZeroSeconds: sessionZeroSeconds)
            clockSeconds = sourceSeconds
        }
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

        let targetTime = CMTime(seconds: clockSeconds, preferredTimescale: 90000)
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

    /// See `SoftwarePlaybackHost.stopDetachingDemuxer(retiresAudioInBackground:)`.
    func stopDetachingDemuxer(retiresAudioInBackground: Bool = false) -> Demuxer? {
        demuxer?.markClosed()
        stopRequested = true
        // AE#1288: the host owns every next item it was handed, so they close with it. A demuxer the
        // loop is still opening is only unblocked here; the loop closes it once the open returns.
        let joined = chain.stop()
        joined.inFlight?.markClosed()
        joined.ahead?.close()
        joined.pending?.close()
        joined.closing.forEach { $0.close() }
        isPlaying = false
        seekInFlight = false
        timeTimer?.cancel()
        timeTimer = nil

        if retiresAudioInBackground {
            audioOutput?.retireInBackground()
        } else {
            audioOutput?.stop()
        }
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
    var bitstreamPassthrough: BitstreamPassthroughPolicy = .off
    /// Told when the bursts fell back to the renderer (`AudioOutput.onBurstOutputFailed`).
    var bitstreamOutputFailed: (@Sendable (BurstOutputFailure) -> Void)? {
        didSet { audioOutput?.onBurstOutputFailed = bitstreamOutputFailed }
    }
    /// From `LoadOptions.rendersDTSXObjectAudio`: false keeps DTS on the PCM decode (AE#1060).
    var rendersDTSXObjectAudio = true
    /// The route the session's track took, `.pcm` until a load picked one.
    private(set) var audioRoute: SoftwareAtmosRoute = .pcm
    /// `AudioOutput.burstOutputRuns`.
    var burstOutputRuns: Bool { audioOutput?.burstOutputRuns ?? false }
    /// The route needs `AtmosOutputActivator` on tvOS (`SoftwareAtmosRoute.takesAtmosOutputActivator`).
    private(set) var audioRouteTakesAtmosActivator = false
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
                                           note: "the gain arrived after the track took an E-AC-3 Atmos route, "
                                               + "which no engine stage applies it on")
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

    /// The speed whose pitch follows, on top of `rate` (`AudioOutput.setVarispeed`). Held here because the
    /// engine sets it before `load()` builds an output.
    var varispeed: Float = 1 {
        didSet { audioOutput?.setVarispeed(Double(varispeed)) }
    }
    /// Only decoded PCM can be resampled. nil until `load()` knows the route.
    var supportsVarispeed: Bool? { audioOutput == nil ? nil : audioRoute == .pcm }

    // MARK: - Demux loop

    private func startDemuxLoop() {
        guard demuxer != nil else { return }
        let aOut = audioOutput
        let joinChain = chain
        let buildProducer = makeJoinProducerBuilder()
        let phaseSink = networkPhaseSink
        let condition = transport.condition
        let initialClock = initialClockTime
        // Read when the clock arms, not when the loop starts: a host setRate between play() and the
        // first decoded sample is the speed the clock has to start at (same rule as the software host).
        let armingRate: @Sendable () -> Float = { [weak self] in self?.lastRate ?? 1.0 }
        let getIsPlaying: @Sendable () -> Bool = { [weak self] in self?.isPlaying ?? false }
        let getStopRequested: @Sendable () -> Bool = { [weak self] in self?.stopRequested ?? true }
        let getClockArmed: @Sendable () -> Bool = { [weak self] in self?.clockArmed ?? true }
        let setClockArmed = makeClockArmCallback(audioOutput: aOut)
        let getSeekGeneration: @Sendable () -> UInt64 = { [weak self] in self?.seekGeneration ?? 0 }
        let mediaEnd = mediaEndOnClock
        let noteMediaEnd: @Sendable ((generation: UInt64, end: Double)?) -> Void = { end in mediaEnd.withLock { $0 = end } }
        let getSeekWindow: @Sendable () -> (started: UInt64, landed: UInt64) = { [weak self] in
            self?.seekWindow ?? (0, 0)
        }
        let onClockAnchored: @Sendable (Double) -> Void = { [weak self] zero in self?.sessionZeroSeconds = zero }
        let onError: @Sendable (String, PlaybackErrorKind?) -> Void = { [weak self] msg, kind in
            Task { @MainActor [weak self] in
                self?.failure = PlaybackErrorInfo(kind: kind ?? .audioSessionFailed, message: msg)
            }
        }
        let onEnd: @Sendable (UInt64, Double) -> Void = { [weak self] generation, lastEnqueuedEnd in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == generation else { return }
                // A joined item shorter than a tick can end before the tick saw the clock cross into it.
                if let crossing = self.chain.cross(clock: 0, force: true) {
                    let clock = min(self.audioOutput?.currentTimeSeconds ?? 0, lastEnqueuedEnd)
                    self.didCross(crossing.old, into: crossing.new, clock: clock)
                }
                self.parkClockAtEndOfMedia(lastEnqueuedEnd: lastEnqueuedEnd)
                self.didReachEnd = true
                self.isPlaying = false
            }
        }

        demuxQueue.async {
            Self.runDemuxLoop(
                chain: joinChain,
                audioOutput: aOut,
                buildProducer: buildProducer,
                networkPhaseSink: phaseSink,
                condition: condition,
                initialClockTime: initialClock,
                armingRate: armingRate,
                isPlaying: getIsPlaying,
                stopRequested: getStopRequested,
                clockArmed: getClockArmed,
                armClock: setClockArmed,
                onClockAnchored: onClockAnchored,
                seekGeneration: getSeekGeneration,
                seekWindow: getSeekWindow,
                onError: onError,
                noteMediaEnd: noteMediaEnd,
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
    /// the first decoded packet. Non-audio discarded; EOF flushes decoder, then joins the next item (AE#1288)
    /// or signals end.
    nonisolated private static func runDemuxLoop(
        chain: AudioJoinChain,
        audioOutput: AudioOutput?,
        buildProducer: @escaping @Sendable (Demuxer, Int32, Double?) -> AudioProducerBuild?,
        networkPhaseSink: (@Sendable (ReaderNetworkPhase) -> Void)?,
        condition: NSCondition,
        initialClockTime: CMTime,
        armingRate: @Sendable () -> Float,
        isPlaying: @Sendable () -> Bool,
        stopRequested: @Sendable () -> Bool,
        clockArmed: @Sendable () -> Bool,
        armClock: @Sendable () -> Void,
        onClockAnchored: @Sendable (Double) -> Void,
        seekGeneration: @Sendable () -> UInt64,
        seekWindow: @Sendable () -> (started: UInt64, landed: UInt64),
        onError: @Sendable (String, PlaybackErrorKind?) -> Void,
        noteMediaEnd: @Sendable ((generation: UInt64, end: Double)?) -> Void,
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
        // Timeline seconds of the last sample handed to the renderer. `mark.end` and currentTimeSeconds
        // share one axis (the clock is anchored on the source axis, see `clockAnchor`, and a joined item's
        // buffers are shifted onto it), so their difference is seconds queued ahead.
        var mark = AudioEnqueueMark()
        var seenSeekGeneration = seekGeneration()
        // The seek window at the last read, see `seekWindow`.
        var windowAtRead = seekWindow()

        func joinNext() -> AudioJoinOutcome {
            let atRead = windowAtRead
            return joinPendingItem(
                chain: chain, audioOutput: audioOutput, buildProducer: buildProducer,
                networkPhaseSink: networkPhaseSink, generation: seenSeekGeneration, isPlaying: isPlaying,
                seekSettled: { atRead.started == atRead.landed && seekWindow().started == atRead.started },
                stopRequested: stopRequested, seekGeneration: seekGeneration, clockArmed: clockArmed, mark: &mark)
        }

        /// End of file of the item the loop reads. Joins the next one, or waits for the clock and signals end.
        func finishItem() -> Bool {
            while !stopRequested() {
                // A seek during the drain re-positions the demuxer so EOF no longer holds. Without this check
                // the drain played silence up to the stale high-water mark then fired onEnd(), skipping the seek.
                if seekGeneration() != seenSeekGeneration { return true }
                // Polled while the tail plays out, so a next item handed over late still joins. A joined item
                // is read on at once, without the play-through wait.
                switch joinNext() {
                case .joined, .supersededBySeek:
                    noteMediaEnd(nil)
                    return true
                case .stopped: return false
                case .notJoined:
                    // Only for the generation that read up to it; a seek since then moved the end.
                    if seekGeneration() == seenSeekGeneration { noteMediaEnd((seenSeekGeneration, mark.end)) }
                }
                // Demuxer EOF is NOT end-of-track: renderer still has up to maxBufferAhead seconds queued.
                // Wait for the clock to play through before signaling end, else host advances seconds early.
                // A paused session with a next item staged does not end here, it joins on play.
                let joinWaitsForPlay = !isPlaying() && (chain.hasPending || chain.isCommitted)
                if !joinWaitsForPlay, (audioOutput?.seconds(untilSource: mark.end) ?? 0) <= 0.25 { break }
                autoreleasepool {
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            if stopRequested() { return false }
            if seekGeneration() != seenSeekGeneration { return true }
            onEnd(seenSeekGeneration, mark.end)
            return false
        }

        /// Closes the network items a seek took back from the join, on this thread, out of their reads.
        func closeRevertedItems() {
            for item in chain.takeClosing() { item.close() }
        }

        /// Whether `item` is still the one to read and no seek moved the loop since it read.
        func readsCurrentItem(_ item: AudioHostItem) -> Bool {
            seekGeneration() == seenSeekGeneration && chain.reading?.demuxer === item.demuxer
        }

        func demuxIteration() -> Bool {
            closeRevertedItems()
            if !isPlaying() {
                condition.lock()
                while !isPlaying() && !stopRequested() {
                    autoreleasepool {
                        _ = condition.wait(until: Date(timeIntervalSinceNow: 0.5))
                    }
                    closeRevertedItems()
                }
                condition.unlock()
                return true
            }

            // A seek invalidates the enqueue high-water mark: a stale pre-seek value after a backward seek
            // would park the gate below until the clock walked back up.
            let gen = seekGeneration()
            if gen != seenSeekGeneration {
                seenSeekGeneration = gen
                mark.end = 0
            }

            // Back-pressure: once the clock runs, don't outrun it by more than maxBufferAhead. Skipped until
            // the clock is armed so the initial buffer can prime.
            if clockArmed(), let aOut = audioOutput {
                while !stopRequested() && isPlaying()
                    && (mark.end - aOut.currentTimeSeconds) > maxBufferAhead {
                    autoreleasepool {
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    closeRevertedItems()
                }
                if stopRequested() { return false }
            }

            // Read per iteration. A join switches it, and a seek before the crossing switches it back.
            guard let item = chain.reading else { return false }
            // Audit DEC-106: read before the packet, so a flush landing anywhere after this retires every
            // buffer decided on below, inside `enqueue`, where the comparison is atomic with the enqueue.
            let epochBeforeRead = audioOutput?.epoch ?? 0
            // The same for the producer: the APAC one anchors a whole run on the packet it takes first,
            // so a packet read before a seek's flush must not reach it after (AE#492 for audio).
            let feedEpochBeforeRead = item.producer.feedEpoch
            windowAtRead = seekWindow()
            let packet: UnsafeMutablePointer<AVPacket>?
            do {
                packet = try item.demuxer.readPacket()
            } catch {
                // Audit SEG-104: a stop closes the demuxer, which aborts a parked read. That is the
                // stop arriving, not a playback failure.
                if stopRequested() { return false }
                // AE#1288: a seek took this item back from the join and woke the read. The loop reads
                // the item the seek left it on.
                if !readsCurrentItem(item) { return true }
                EngineLog.emit("[AudioHost] demux read failed: \(error)", category: .swPlayback)
                onError("Playback error: \(error.localizedDescription)", PlaybackErrorKind.decryptionKind(of: error))
                return false
            }

            // The same for a woken read that came back as an end of file or with a packet.
            guard readsCurrentItem(item) else {
                if let packet {
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                }
                return true
            }

            guard let packet else {
                // Drain decoder-delay frames + the sub-threshold tail and enqueue them before flush()
                // discards pending; extend the high-water mark so the playthrough wait below covers the
                // tail. flush() alone dropped the final ~21ms+ of every audio-only title.
                if let aOut = audioOutput, seekGeneration() == seenSeekGeneration {
                    // Audit DEC-2: a seek's flush can land inside the drain, as in `decode` below.
                    let drained = item.producer.endOfStream()
                    let tail = seekGeneration() == seenSeekGeneration ? drained : []
                    for raw in tail {
                        let buf = item.shifted(raw)
                        guard aOut.enqueue(sampleBuffer: buf, ifEpoch: epochBeforeRead) else { break }
                        mark.note(buf)
                    }
                }
                item.producer.flush()
                return finishItem()
            }

            // A seek landed while this packet was in flight: it predates the seek's renderer flush, so enqueueing
            // would park a stale-position buffer in the fresh queue. Discard and re-read at the new position.
            if seekGeneration() != seenSeekGeneration {
                av_packet_unref(packet)
                av_packet_free_safe(packet)
                return true
            }

            if packet.pointee.stream_index == item.streamIndex, let aOut = audioOutput {
                let decoded = item.producer.decode(packet: packet, epoch: feedEpochBeforeRead)
                // Audit DEC-2 (the AE#491 rule on the audio-only host): the seek's flush can land
                // inside `decode`, so the buffers are checked out again.
                if seekGeneration() != seenSeekGeneration {
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    return true
                }
                let buffers = decoded.map { item.shifted($0) }
                for buf in buffers {
                    guard aOut.enqueue(sampleBuffer: buf, ifEpoch: epochBeforeRead) else {
                        av_packet_unref(packet)
                        av_packet_free_safe(packet)
                        return true
                    }
                }
                if let last = buffers.last { mark.note(last) }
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
            clockSeconds: lastEnqueuedEnd - aOut.seconds(untilSource: lastEnqueuedEnd),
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
        guard !stopRequested,
              RendererClockResume.parkClockNow(audioOutput: audioOutput, notAfter: latest, logPrefix: "[AudioHost]")
        else { return }
        rate = 0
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
                let raw = aOut.currentTimeSeconds
                guard raw.isFinite, raw >= 0 else { return }
                let generation = self.seekGeneration
                let end = self.mediaEndOnClock.withLock { $0 }.flatMap { $0.generation == generation ? $0.end : nil }
                let t = min(raw, end ?? .infinity)
                // AE#1288: the join is when the clock passes the boundary, not when the loop, which
                // runs up to 8 s ahead, switched items.
                if let crossing = self.chain.cross(clock: t) { self.didCross(crossing.old, into: crossing.new, clock: t) }
                if let timeline = self.chain.active?.timeline {
                    self.currentTime = timeline.itemTime(timeline: t)
                } else {
                    self.currentTime = Self.publishedTime(raw: t, sessionZeroSeconds: self.sessionZeroSeconds)
                }
            }
    }

    // MARK: - Join (AE#1288)

    /// The audio tracks of the item the clock plays, read from its demuxer.
    var activeAudioTrackInfos: [TrackInfo] { demuxer?.audioTrackInfos() ?? [] }
    var activeAudioStreamIndex: Int32 { audioStreamIndex }

    private func didCross(_ old: AudioHostItem?, into new: AudioHostItem, clock: Double) {
        demuxer = new.demuxer
        audioDecoder = new.producer
        audioStreamIndex = new.streamIndex
        audioRoute = new.route
        audioRouteTakesAtmosActivator = new.takesAtmosActivator
        normalizationGainDB = new.normalizationGainDB
        duration = new.duration
        // Before the bump, so a sink reacting to the crossing already reads the new item's time.
        if let timeline = new.timeline, clock.isFinite { currentTime = timeline.itemTime(timeline: clock) }
        old?.close()
        lastCrossedToken = new.token
        EngineLog.emit("[AudioHost] AE#1288 crossed into the joined item at "
                       + "\(String(format: "%.3f", new.timeline?.boundarySeconds ?? 0))s", category: .swPlayback)
        crossedIntoNext &+= 1
    }

    #if DEBUG
    private var enqueueObserverForTesting: (@Sendable (CMSampleBuffer) -> Void)?
    func setEnqueueObserverForTesting(_ observer: @escaping @Sendable (CMSampleBuffer) -> Void) {
        enqueueObserverForTesting = observer
        audioOutput?.enqueueObserverForTesting = observer
    }
    var joinTimelineForTesting: AudioJoinTimeline? { chain.lastCommittedTimeline }
    /// Stands in for the route a next item's producer chose, so a test can stage an item on another route.
    var joinRouteOverrideForTesting: (route: SoftwareAtmosRoute, takesAtmosActivator: Bool)?
    /// Stands in for the route the loaded item's producer chose, in the join's view only: the producer
    /// and the output keep what the track really needs.
    var loadedRouteOverrideForTesting: SoftwareAtmosRoute?
    var joinCommitsForTesting: Int { chain.commitCount }
    var hasPendingNextForTesting: Bool { chain.hasPending }
    var aheadForTesting: Bool { chain.hasAhead }
    var aheadDemuxerForTesting: Demuxer? { chain.aheadDemuxer }
    var pendingNextIsBuiltForTesting: Bool { chain.pendingIsBuilt }
    var pendingNextHoldsOpenDemuxerForTesting: Bool { chain.pendingHoldsOpenDemuxer }
    var lastSeekRevertForTesting: AudioJoinRevert? { chain.lastRevert }
    #endif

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

