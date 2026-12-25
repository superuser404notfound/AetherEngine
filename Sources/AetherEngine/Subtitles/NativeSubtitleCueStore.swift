// Sources/AetherEngine/Subtitles/NativeSubtitleCueStore.swift
import Foundation

/// A native mov_text subtitle track exposed to hosts after load (#55). `ordinal` is the 0-based index into the muxer's text tracks and matches the `group.options` position in the AVPlayer legible group. `language` is the ISO 639 tag (nil when absent); `displayName` is the locale display name of `language`, or "Subtitle <n>" fallback.
public struct NativeSubtitleTrack: Sendable, Equatable {
    public let ordinal: Int
    public let language: String?
    public let displayName: String

    /// Count of tracks in `tracks[0..<ordinal]` sharing `tracks[ordinal]`'s language; used by `setNativeSubtitleSelected` to disambiguate same-language AVMediaSelectionOptions (e.g. eng "Full" vs eng "SDH"). Returns 0 when out of range or no language.
    public static func sameLanguageRank(of ordinal: Int, in tracks: [NativeSubtitleTrack]) -> Int {
        guard ordinal < tracks.count, let lang = tracks[ordinal].language else { return 0 }
        return tracks[0..<ordinal].filter { $0.language == lang }.count
    }
}

/// Sole owner of the decoded-cue array backing the native mov_text track (#55). Text `SubtitleCue`s only, never packet data, so footprint is bounded by cue count (leak guard). Producer drains `cuesInWindow` per segment cut to build mov_text samples on the AVPlayer axis.
final class NativeSubtitleCueStore: @unchecked Sendable {
    private let lock = NSLock()
    private var cues: [SubtitleCue] = []
    private var shiftSeconds: Double = 0
    private var finished = false
    /// Sodalite#32: the pump tap and a side reader can feed the same store concurrently (and a producer
    /// restart re-reads a region), so appends dedup on (start, end, text, placement) instead of trusting the source.
    private var seenKeys: Set<String> = []
    /// Highest cue end appended (source axis). `cues.last` stopped being the read head once two feeders
    /// with different positions share the store.
    private var maxCueEndSeconds: Double = 0

    /// AE#1052: a bitmap rendition has no tap or reader behind it. Only the OCR worker or a sidecar
    /// fill puts cues in, and only while one of them runs on this store.
    let fillsOnDemand: Bool
    private var runningFills = 0

    init(fillsOnDemand: Bool = false) { self.fillsOnDemand = fillsOnDemand }

    func fillStarted() { lock.lock(); runningFills += 1; lock.unlock() }
    func fillEnded() { lock.lock(); runningFills = max(0, runningFills - 1); lock.unlock() }

    /// Whether a request for this store is worth holding for cues. A bitmap store nothing fills would
    /// hold every request for the whole readiness wait and hand back nothing anyway; on tvOS that held
    /// the loopback connection AVPlayer also loads video on, and a seek never landed.
    var waitsForFill: Bool {
        lock.lock(); defer { lock.unlock() }
        return !fillsOnDemand || runningFills > 0
    }

    /// Set once the first request found nothing filling the store, so the log says it once.
    func noteServedWithoutFill() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if notedWithoutFill { return false }
        notedWithoutFill = true
        return true
    }
    private var notedWithoutFill = false

    /// An empty segment from this store is expected rather than a lost race: a menu marker, or a
    /// bitmap store nothing fills. The server keeps its empty-segment warning for the other case.
    var servesEmptyByDesign: Bool { servesSilently || !waitsForFill }

    private static func key(start: Double, end: Double, text: String) -> String {
        let start = SourceTimestampBounds.clampedSeconds(start), end = SourceTimestampBounds.clampedSeconds(end)
        return "\(Int((start * 1000).rounded()))|\(Int((end * 1000).rounded()))|\(text)"
    }

    func setShiftSeconds(_ s: Double) { lock.lock(); shiftSeconds = s; lock.unlock() }

    /// Set once the reader has read the track to EOF, so a whole-program .vtt consumer knows every cue is present (Sodalite#32).
    func markFinished() { lock.lock(); finished = true; externalFill = .none; lock.unlock() }
    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }

    /// AE#1052: the rendition is a menu marker, so the server answers with no cues while the store
    /// keeps filling (or keeps what an earlier PiP fill left) for the next time it is the display.
    var servesSilently: Bool {
        get { lock.lock(); defer { lock.unlock() }; return silent }
        set { lock.lock(); silent = newValue; lock.unlock() }
    }
    private var silent = false

    /// AE#984: where a load-declared sidecar's whole-file fill stands. Only that fill sets it; a store
    /// fed by the pump tap or a side reader stays `.none` and keeps its own readiness rules.
    enum ExternalFill: Equatable, Sendable {
        case none
        /// The decode is running: a whole-program `.vtt` is answered "not yet" (404) so AVPlayer
        /// asks again, instead of holding the request, which stalls its media loading as well.
        case pending
        /// The decode gave up: the `.vtt` is served as it stands (empty), at once, so a selected
        /// rendition never strands the A/V session.
        case failed
    }
    private var externalFill: ExternalFill = .none

    func markExternalFillPending() {
        lock.lock(); if !finished { externalFill = .pending }; lock.unlock()
    }
    func markExternalFillFailed() {
        lock.lock(); if !finished { externalFill = .failed }; lock.unlock()
    }
    var externalFillState: ExternalFill { lock.lock(); defer { lock.unlock() }; return externalFill }

    /// AE#984: set by the fill queue that owns this store's decode. A rendition request that finds the
    /// decode still running calls it, because the engine's own select never asks for a pending one:
    /// something else (AVKit's menu) selected the track, so its sidecar should go next.
    var onRequestWhilePending: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return requestWhilePendingHandler }
        set { lock.lock(); requestWhilePendingHandler = newValue; lock.unlock() }
    }
    private var requestWhilePendingHandler: (@Sendable () -> Void)?

    /// AE#984: whether the last whole-program answer for this rendition was "not yet". AVPlayer stops
    /// asking after enough of them, so a later select has to deselect and reselect to make it fetch.
    func noteRefusedWhilePending() {
        lock.lock(); refusedWhilePending = true; let handler = requestWhilePendingHandler; lock.unlock()
        handler?()
    }
    func noteServed() { lock.lock(); refusedWhilePending = false; lock.unlock() }
    var wasRefusedWhilePending: Bool { lock.lock(); defer { lock.unlock() }; return refusedWhilePending }
    private var refusedWhilePending = false

    /// AE#984: what a whole-program `.vtt` request gets from this store right now.
    enum WholeProgramServe: Equatable, Sendable {
        /// Every cue is in: serve the file.
        case complete
        /// A sidecar fill is still running: answer 404 at once, AVPlayer retries the segment.
        case retryLater
        /// A sidecar fill failed: serve what there is (nothing) at once.
        case failedFill
        /// No sidecar fill involved: the caller's own bounded wait applies.
        case waitForReader
    }
    var wholeProgramServe: WholeProgramServe {
        lock.lock(); defer { lock.unlock() }
        if finished { return .complete }
        switch externalFill {
        case .pending: return .retryLater
        case .failed: return .failedFill
        case .none: return .waitForReader
        }
    }

    /// The closed caption tap's fill: its whole buffer, which is sorted and holds nothing twice, so
    /// it is taken over as it is. `newCues` nil keeps the cues and moves `coverage` only.
    func replaceCues(_ newCues: [SubtitleCue]?, coverage newCoverage: SubtitleHarvestCoverage? = nil) {
        lock.lock(); defer { lock.unlock() }
        coverage = newCoverage
        guard let newCues else { return }
        cues = newCues
        seenKeys.removeAll(keepingCapacity: true)
        maxCueEndSeconds = newCues.reduce(0) { max($0, $1.endTime) }
    }

    /// AE#1380: the stretches its feeder read (source axis). A tap keeps cues from everywhere it has
    /// been, so its last cue says nothing about the playhead. nil for the stores fed forwards by a
    /// reader of their own, where the highest cue end is the read head.
    private var coverage: SubtitleHarvestCoverage?

    /// How far the track is read without a gap from `sourceSeconds` on (AVPlayer seconds). A run that
    /// has not got there yet counts with where it is, so a caller sees it stall once the track has no
    /// more packets. 0 when nothing leads there or no cue is in yet.
    func readHead(fromSource sourceSeconds: Double) -> Double {
        lock.lock(); defer { lock.unlock() }
        guard !cues.isEmpty else { return 0 }
        guard let coverage else { return maxCueEndSeconds - shiftSeconds }
        if let span = coverage.span(containing: sourceSeconds) { return span.through - shiftSeconds }
        guard let run = coverage.openSpan(of: .pump), run.through > run.from,
              run.from <= sourceSeconds else { return 0 }
        return run.through - shiftSeconds
    }

    /// Whether the feeder is about to reach this window (AVPlayer seconds), so that holding its
    /// request for a moment gets it cues.
    func isAboutToCover(start: Double, end: Double, horizon: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let coverage else {
            let head = cues.isEmpty ? 0 : maxCueEndSeconds - shiftSeconds
            return head < end && (end <= head + horizon || head <= 0)
        }
        let from = start + shiftSeconds, through = end + shiftSeconds
        guard !coverage.covers(from: from, through: through), let run = coverage.openSpan(of: .pump) else {
            return false
        }
        return through > run.through && through <= run.through + horizon
    }

    func appendCues(_ extra: [SubtitleCue]) {
        lock.lock(); defer { lock.unlock() }
        appendLocked(extra)
    }

    private func appendLocked(_ extra: [SubtitleCue]) {
        for c in extra {
            guard let t = c.text else { continue }
            // Two `\pos` anchors are two lines: stereo 3D ASS draws each line once per eye.
            let key = Self.key(start: c.startTime, end: c.endTime, text: t) + "|\(String(describing: c.placement))"
            guard seenKeys.insert(key).inserted else { continue }
            cues.append(c)
            if c.endTime > maxCueEndSeconds { maxCueEndSeconds = c.endTime }
        }
    }

    /// AE#1127: true for the first caller only, so a route rebuild does not decode a track's header
    /// events into the same store again.
    private var headerEventsClaimed = false
    func claimHeaderEventFill() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if headerEventsClaimed { return false }
        headerEventsClaimed = true
        return true
    }

    func clear() {
        lock.lock()
        cues.removeAll(keepingCapacity: false)
        seenKeys.removeAll(keepingCapacity: false)
        headerEventsClaimed = false
        maxCueEndSeconds = 0
        finished = false
        lock.unlock()
    }

    var cueCount: Int { lock.lock(); defer { lock.unlock() }; return cues.count }

    /// Snapshot of all text cues sorted by start, source axis (the overlay backfill on selection,
    /// Sodalite#32 Phase 2: the tap has already harvested the produced region when the user enables
    /// subtitles, so the overlay starts fully populated instead of waiting on a side demuxer).
    func snapshotCues() -> [SubtitleCue] {
        lock.lock(); defer { lock.unlock() }
        return cues.sortedByStart(\.startTime)
    }

    /// Cues overlapping `[start, end)` in AVPlayer-axis seconds, text only,
    /// sorted by start.
    func cuesInWindow(start: Double, end: Double) -> [(start: Double, end: Double, text: String)] {
        lock.lock()
        let snapshot = cues
        let shift = shiftSeconds
        lock.unlock()
        var out: [(start: Double, end: Double, text: String)] = []
        var served: Set<String> = []
        for c in snapshot {
            guard let t = c.text else { continue }
            let s = c.startTime - shift
            let e = c.endTime - shift
            // WebVTT carries no placement, so a line the store keeps once per anchor is served once.
            if e > start && s < end, served.insert(Self.key(start: c.startTime, end: c.endTime, text: t)).inserted {
                out.append((max(0, s), max(0, e), t))
            }
        }
        return out.sortedByStart { $0.start }
    }

    /// All text cues, shift-applied, sorted by start (whole-program VOD .vtt source). #15.
    func allCues() -> [(start: Double, end: Double, text: String)] {
        cuesInWindow(start: 0, end: .greatestFiniteMagnitude)
    }

    /// Highest cue end seen (shift-applied AVPlayer seconds), or 0 if empty. Marks how far ANY feeder
    /// (pump tap or side reader) has covered; the .vtt handler waits on this so AVPlayer gets cues
    /// instead of an empty segment when it fetches ahead of the coverage (#15).
    func readMaxCueEnd() -> Double {
        lock.lock(); defer { lock.unlock() }
        guard !cues.isEmpty else { return 0 }
        return maxCueEndSeconds - shiftSeconds
    }
}
