import Foundation

/// Thread-safe mirror of the active session's starvation inputs for extractor yield closures,
/// which run on the extractor's decode queue off the main actor. MainActor writes (load / stop /
/// telemetry tick), off-main reads. The session reference stays weak so a dangling extractor
/// from a previous session can never gate or retain a torn-down pipeline.
final class ExtractorYieldState: @unchecked Sendable {
    private let lock = NSLock()
    /// A pipeline is playing and stills must defer to it. Set on every playback path; before
    /// Sodalite#118 only the loopback session set it, so a transcode or software session had no gate.
    private var _active = false
    private weak var _session: HLSVideoEngine?
    /// Consecutive 1 Hz ticks with a healthy pipeline; any thin or unknown tick resets the run.
    /// Hysteresis against post-load buffer spikes (#93 startup).
    private var _consecutiveHealthyTicks = 0

    func activate(session: HLSVideoEngine) {
        lock.lock()
        _active = true
        _session = session
        _consecutiveHealthyTicks = 0
        lock.unlock()
    }

    /// Remote HLS and the software host: no producer session to ask about restarts, only ticks.
    func activatePipeline() {
        lock.lock()
        _active = true
        _session = nil
        _consecutiveHealthyTicks = 0
        lock.unlock()
    }

    func deactivate() {
        lock.lock()
        _active = false
        _session = nil
        _consecutiveHealthyTicks = 0
        lock.unlock()
    }

    func recordTick(healthy: Bool) {
        lock.lock()
        _consecutiveHealthyTicks = healthy ? _consecutiveHealthyTicks + 1 : 0
        lock.unlock()
    }

    /// The native paths' tick: AVPlayer's forward buffer against the floor. nil (unknown) is unhealthy.
    func setForwardBuffer(_ seconds: Double?) {
        recordTick(healthy: (seconds ?? -1) >= FrameExtractor.yieldMinForwardBufferSeconds)
    }

    /// The reader runway a playing software session needs before stills may use the link: the decoded
    /// cushion is a fraction of a second and only empties once the stall has happened, so the bytes
    /// fetched ahead of the demuxer are the early warning on a thin line.
    static let softwareMinimumReaderRunwayBytes = 4 * 1_048_576

    /// A software tick's verdict; nil leaves the healthy run as it is.
    func recordSoftwareTick(_ healthy: Bool?) {
        guard let healthy else { return }
        recordTick(healthy: healthy)
    }

    /// The software path has no forward buffer in seconds (the pump is renderer-back-pressured). A
    /// paused pipeline cannot starve; after a paused seek it holds one frame and a zero cushion, and
    /// gating on that cost every scrub preview until play. A playing one is healthy while its cushion
    /// is not empty, its reader runway (when it has a reader) is deep enough, and it is not rebuffering.
    /// A seek or a load gives no verdict: resetting the run there held every preview back for three
    /// seconds after each seek. Live is not held to the runway, because near the edge the reader only
    /// has what the origin sent so far, a few MB at most, and every DVR preview would stand back.
    static func softwareTickVerdict(state: PlaybackState, isLive: Bool, isRebuffering: Bool,
                                    displayCushionSeconds: Double?, readerWindowAheadBytes: Int?) -> Bool? {
        guard !isRebuffering else { return false }
        switch state {
        case .paused: return true
        case .seeking, .loading: return nil
        case .playing: break
        default: return false
        }
        guard (displayCushionSeconds ?? 0) > 0 else { return false }
        if isLive { return true }
        return (readerWindowAheadBytes ?? Int.max) >= softwareMinimumReaderRunwayBytes
    }

    /// Session returned outside the lock so its own lock-guarded accessors are never
    /// nested under this one.
    func snapshot() -> (active: Bool, session: HLSVideoEngine?, consecutiveHealthyTicks: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (_active, _session, _consecutiveHealthyTicks)
    }

    func shouldYieldNow() -> Bool {
        let snap = snapshot()
        guard snap.active else { return false }
        return FrameExtractor.shouldYield(
            restartInFlight: snap.session?.restartInFlight ?? false,
            consecutiveHealthyTicks: snap.consecutiveHealthyTicks
        )
    }
}

extension AetherEngine {
    /// Vends a `FrameExtractor` for the currently loaded source, or nil if nothing
    /// loaded. URL sources use URL + HTTP headers; custom IOReader sources use an
    /// independent reader clone (nil when the reader is forward-only / one-shot).
    /// Caller owns the extractor's lifecycle (engine does not retain it); call
    /// shutdown() for prompt teardown, else the idle-close timer cleans up.
    /// Session-coupled: elective thumbnail decodes yield while the playback pipeline
    /// is starved (#93 startup). For arbitrary items with no active session (Recents),
    /// construct FrameExtractor(url:httpHeaders:) directly.
    public func makeFrameExtractor() -> FrameExtractor? {
        if isCustomSource {
            // Scrub preview runs a second demuxer concurrently with playback, so it
            // needs an independent reader; nil (scrub skipped) if the source can't clone.
            guard let clone = customReader?.makeIndependentReader() else { return nil }
            // The selected disc title applies here too (AE#1170): a disc folder or a custom ISO
            // reader is recognized like a URL image, and without the id the stills came from the
            // main title whatever was playing.
            return FrameExtractor(reader: clone, formatHint: customFormatHint,
                                  selectTitleID: activeDiscTitleID,
                                  decryption: loadedOptions.decryption,
                                  yieldWhile: sessionYieldSignal())
        }
        guard let url = loadedURL else { return nil }
        // For a disc image, pin the extractor to the currently-selected title so stills follow the
        // title switch instead of always decoding the default one (AE#105). The host rebuilds the
        // extractor when the disc title changes.
        return FrameExtractor(url: url, requestHeaderStore: sessionRequestHeaders,
                              selectTitleID: activeDiscTitleID,
                              decryption: loadedOptions.decryption,
                              sourceByteStore: sourceByteStore,
                              yieldWhile: sessionYieldSignal())
    }

    /// Session-coupled extractor over a reader the host opened for stills, or nil if nothing is loaded
    /// (the reader then stays the caller's). A still reads one keyframe here and there, so a host that
    /// serves its own bytes may want to fetch them differently than for playback;
    /// `makeIndependentReader()` cannot say that, since subtitles and attachments open their readers
    /// through it too. The extractor decrypts with the session's keys (`LoadOptions.decryption`) and
    /// yields to playback like `makeFrameExtractor()`. It owns the reader and closes it when the
    /// extractor itself is released; `shutdown()` closes only the decoder.
    ///
    /// While a disc plays (a `DiscDirectoryReader` or an ISO), `timedStill` gives none for it: a title id
    /// numbers the titles one reader found, so it does not name the playing title on another. Use
    /// `makeFrameExtractor()`.
    ///
    /// The reader must carry the loaded source's timestamps: the same file, or the video file of a
    /// source that keeps its audio in another.
    public func makeFrameExtractor(reader: IOReader, formatHint: String? = nil) -> FrameExtractor? {
        guard loadedURL != nil else { return nil }
        return FrameExtractor(hostReader: reader, formatHint: formatHint,
                              decryption: loadedOptions.decryption,
                              yieldWhile: sessionYieldSignal())
    }

    /// Session-coupled extractor over a HOST-chosen URL: stills often come from the original
    /// file even while playback runs a different representation (e.g. a transcode), so the
    /// extraction URL cannot be derived from the loaded one. The yield coupling is the same
    /// as `makeFrameExtractor()`: the extractor's link traffic defers to a starved pipeline.
    ///
    /// While `url` and `httpHeaders` are the ones the session loaded with, the extractor reads the bytes
    /// that session shares (`LoadOptions.sharesSourceBytes`), also when it was built before the load.
    /// On a one-request origin it does not, and sends its own requests.
    public func makeFrameExtractor(url: URL, httpHeaders: [String: String] = [:]) -> FrameExtractor {
        FrameExtractor(url: url, httpHeaders: httpHeaders, sessionByteStores: sessionByteStores,
                       yieldWhile: sessionYieldSignal())
    }

    /// The keyframe still for a position on the session's axis, the one `seek(to:)` takes and
    /// `currentTime` publishes, with the time of the frame it shows on that same axis. `extractor` is
    /// one of this session's (`makeFrameExtractor()` or `makeFrameExtractor(reader:formatHint:)`),
    /// which by itself only knows the source's timestamps. On a source that does not start
    /// at 0 the two can differ, by an amount that depends on the route.
    ///
    /// `.yielded` is worth asking again: playback needs the line, a newer request took over, or the
    /// session is still loading or was rebuilt meanwhile. `.unavailable` is this request's answer: no
    /// picture came out, which a failed read can cause as well as the source itself, or the session has
    /// no fixed relation to the source's timestamps (live, remote HLS played by AVPlayer, a source that
    /// only reads front to back, audio only, nothing loaded).
    public func timedStill(atSeconds seconds: Double, from extractor: FrameExtractor,
                           maxWidth: Int = 320) async -> TimedStill {
        guard seconds.isFinite, seconds >= 0 else { return TimedStill(outcome: .unavailable) }
        let generation = loadGeneration
        let axis = stillAxis
        let origin: Double
        switch axis {
        case .origin(let settled): origin = settled
        case .unsettled: return TimedStill(outcome: .yielded)
        case .unrelated: return TimedStill(outcome: .unavailable)
        }
        // The session knows it plays a disc, and nothing says which of its titles another reader opens.
        guard discTitles.isEmpty || !extractor.readsHostReader else { return TimedStill(outcome: .unavailable) }
        let still = await extractor.timedThumbnail(
            at: PresentationAxis.source(displayTime: seconds, origin: origin), maxWidth: maxWidth)
        // A rebuild can change the route and the software clock can settle on another zero, and either
        // moves the axis the caller is on.
        guard generation == loadGeneration, axis == stillAxis else { return TimedStill(outcome: .yielded) }
        return TimedStill(outcome: still.outcome, actualSeconds: still.actualSeconds.map {
            PresentationAxis.display(sourcePTS: $0, origin: origin)
        })
    }

    /// How the session's axis relates to the timestamps a second reader of the source decodes.
    enum StillAxis: Equatable {
        /// The source PTS shown at session second 0.
        case origin(Double)
        /// A load or an internal rebuild has not settled it yet.
        case unsettled
        /// There is no such single PTS.
        case unrelated
    }

    var stillAxis: StillAxis {
        // A source that only reads front to back may restart its timestamps at a seam. Playback folds
        // them into one axis, which a second reader cannot repeat (#368).
        guard !isLive, !isSequentialOrigin, isSourceSeekable != false else { return .unrelated }
        // A rebuild clears the disc titles and the route with the old session, and puts them back at its end.
        guard !sessionPreservingReloadInFlight else { return .unsettled }
        switch videoRoute {
        case .loopback:
            // A disc title's origin arrives with the producer's first shift.
            return latchedPresentationOrigin.map(StillAxis.origin) ?? .unsettled
        case .software:
            return softwareHost.map { .origin($0.sourceSeconds(forSession: 0)) } ?? .unsettled
        case .none:
            return state == .loading ? .unsettled : .unrelated
        case .remoteBypass, .audio:
            return .unrelated
        }
    }

    /// Starvation signal for session-coupled extractors. Reads live state at call time (the
    /// host may build the extractor before the session finishes wiring); no active pipeline
    /// means no gate.
    private func sessionYieldSignal() -> (@Sendable () -> Bool) {
        let state = extractorYieldState
        return { state.shouldYieldNow() }
    }
}
