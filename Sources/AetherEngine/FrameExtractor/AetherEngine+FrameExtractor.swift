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

    /// `localFile` is for stills read from a disk in this device. They take no link from the session, and
    /// the native path leaves the decode to AVPlayer. Every seek empties the forward buffer, and holding
    /// local stills back for it froze the picture under a second swipe (AetherPlayer#21). Where the
    /// session decodes on the CPU itself (the software host, the AirPlay video transcode) the gate stays.
    func shouldYieldNow(localFile: Bool = false) -> Bool {
        let snap = snapshot()
        guard snap.active else { return false }
        if localFile, let session = snap.session, session.videoTranscodeStatus == nil { return false }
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
                              yieldWhile: sessionYieldSignal(reading: url))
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
                       yieldWhile: sessionYieldSignal(reading: url))
    }

    /// Starvation signal for session-coupled extractors. Reads live state at call time (the
    /// host may build the extractor before the session finishes wiring); no active pipeline
    /// means no gate.
    private func sessionYieldSignal(reading url: URL? = nil) -> (@Sendable () -> Bool) {
        let state = extractorYieldState
        let localFile = url.map(Self.isOnLocalDisk) ?? false
        return { state.shouldYieldNow(localFile: localFile) }
    }

    /// A file on a mounted network share comes over a link like any stream, also behind a symlink, whose
    /// own volume would answer otherwise.
    nonisolated static func isOnLocalDisk(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? false
    }
}
