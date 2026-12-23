import Foundation

/// #551: bytes fetched for a source the engine is not playing yet.
///
/// The head always starts at byte zero, which is what makes it useful before anything is known
/// about the container: it is the box chain, the EBML header, and the run of media that follows
/// them. The tail is the 64 KB suffix, present only where the origin has already shown it serves
/// suffix ranges, and it carries its own start because only the origin's `Content-Range` knows
/// where the source ends.
struct PrewarmedSource: Sendable {
    let head: ResidentSpan
    let tail: ResidentSpan?
    /// The total size out of the warming response's `Content-Range`, seeded into `fileSize` and
    /// `SourceContentLengthCache` on adoption so the later open neither probes for it nor waits on
    /// a response header to learn it. Not optional: a source whose size the warm did not resolve
    /// cannot be adopted without putting the open back on the network, so it is never stored.
    let contentLength: Int64
    /// The headers the warm was fetched with. The URL is only half of a request: an origin that
    /// varies on Referer, User-Agent or Authorization can answer two different bodies, and two
    /// different sizes, under one URL. A session whose headers differ therefore does not adopt
    /// these bytes, because nothing here could tell that they are the wrong ones.
    let requestHeaders: [String: String]
    /// The URL that actually served the warm, redirects followed, or nil where none were.
    ///
    /// A resolver URL that 302s to a signed edge target is the shape half of IPTV is built out of,
    /// and the warm resolves that chain. Without this the session resolves it a second time, which
    /// on the reporting origin in AE#551 round 2 cost 3.2 s of redirect TTFB the warm had already
    /// paid. The session adopts it as its pinned target (#12), so the existing expiry ladder is
    /// what handles a lease that has since run out.
    let resolvedURL: URL?
    /// AE#860: the head response's `Content-Type`. A warm open decides before its own connection
    /// has answered, so an extensionless disc image is recognized from this.
    var contentType: String? = nil
    /// Which warm made this entry, so that warm can take back its own when it is cancelled.
    let warmID = UUID()
    /// The bytes at the position a load is expected to resume at, when the warm was given one.
    var warmedStart: WarmedStart? = nil

    var byteCount: Int { head.data.count + (tail?.data.count ?? 0) + (warmedStart?.span.data.count ?? 0) }
}

/// Handle to an in-flight prewarm registered with `SourcePrewarmStore`. If `AVIOReader.open()`
/// arrives before the warm finishes and at least `SourcePrewarmStore.inFlightAdoptionMinimumBytes`
/// have been buffered, the open snapshots those bytes `[0, receivedBytes)` and cancels the warm
/// cleanly instead of discarding everything already received.
final class InFlightPrewarm: @unchecked Sendable {
    let earlyTail = EarlyTailState()
    let requestHeaders: [String: String]
    private let lock = NSLock()
    private var snapshotProvider: ((Int) -> PrewarmedSource?)?
    private var cancelHandler: (() -> Void)?
    private var adopted = false
    private var finished = false

    init(requestHeaders: [String: String]) {
        self.requestHeaders = requestHeaders
    }

    func attach(snapshot: @escaping (Int) -> PrewarmedSource?, cancel: @escaping () -> Void) {
        lock.lock()
        if !adopted && !finished {
            snapshotProvider = snapshot
            cancelHandler = cancel
        }
        lock.unlock()
    }

    func adoptIfReady(minimumBytes: Int, matchingHeaders: [String: String]?) -> PrewarmedSource? {
        lock.lock()
        guard !adopted && !finished else {
            lock.unlock()
            return nil
        }
        if let matchingHeaders, matchingHeaders != requestHeaders {
            lock.unlock()
            return nil
        }
        guard let provider = snapshotProvider, let snapshot = provider(minimumBytes) else {
            lock.unlock()
            return nil
        }
        adopted = true
        let cancel = cancelHandler
        snapshotProvider = nil
        cancelHandler = nil
        lock.unlock()
        earlyTail.cancel()
        cancel?()
        return snapshot
    }

    func finish() {
        lock.lock()
        finished = true
        snapshotProvider = nil
        cancelHandler = nil
        lock.unlock()
    }

    func finishIfNotAdopted() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !adopted else { return false }
        finished = true
        snapshotProvider = nil
        cancelHandler = nil
        return true
    }

    var wasAdopted: Bool {
        lock.lock(); defer { lock.unlock() }
        return adopted
    }
}

/// Process-wide, URL-keyed store of prewarmed source bytes (#551).
///
/// Shaped after `SourceContentLengthCache`, which memoizes the same kind of fact about the same
/// kind of key, and bounded the same way.
///
/// **Adoption takes the entry.** A session that has adopted the bytes holds them in its own reader
/// for as long as it needs them, so a copy left here would hold megabytes for an item that is now
/// playing, and the cap would be spent on sources nobody is going to open again. Taking is also
/// what keeps the store free of an expiry policy: an entry lives until it is used or displaced.
///
/// Thread-safe: a host warms off the main actor while a reader adopts on the demuxer's thread.
final class SourcePrewarmStore: @unchecked Sendable {

    static let shared = SourcePrewarmStore()

    /// Across all entries, not per entry. A host warming three items ahead on a series is the case
    /// this bounds; `prewarmByteBudget` bounds one call.
    static let defaultTotalByteCap = 64 * 1024 * 1024

    /// Minimum received bytes before an in-flight prewarm is snapshot-adopted by an arriving `open()`.
    static let inFlightAdoptionMinimumBytes = 256 * 1024

    private let lock = NSLock()
    private let totalByteCap: Int
    private var entries: [String: PrewarmedSource] = [:]
    /// Active in-flight warms keyed by URL, for partial adoption when `open()` arrives mid-fetch.
    private var inFlight: [String: InFlightPrewarm] = [:]
    /// Start spans still arriving for a stored entry, keyed by URL.
    private var inFlightStarts: [String: InFlightWarmedStart] = [:]
    /// Recency, least recent first. Only `store` writes it: a take removes the entry outright, so
    /// there is no read recency to track.
    private var order: [String] = []
    private var _retainedBytes = 0

    /// The one hoard of bytes in the engine that no session owns.
    ///
    /// Every other cache belongs to a playing session and dies with it; these belong to an item
    /// nobody has asked to play, and a host that warms three of them and plays none holds them
    /// until it remembers to say otherwise. So this is the one place a memory-pressure hook is
    /// worth its weight: under pressure, bytes whose only purpose is to make a future start faster
    /// are the cheapest thing in the process to give back.
    private let pressureSource: DispatchSourceMemoryPressure

    init(totalByteCap: Int = SourcePrewarmStore.defaultTotalByteCap) {
        self.totalByteCap = totalByteCap
        pressureSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility))
        pressureSource.setEventHandler { [weak self] in
            guard let self, self.retainedBytes > 0 else { return }
            EngineLog.emit(
                "[SourcePrewarm] memory pressure: dropping \(self.retainedBytes) warmed bytes (#551)",
                category: .demux)
            self.clear()
        }
        pressureSource.resume()
    }

    deinit {
        pressureSource.cancel()
    }

    var retainedBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return _retainedBytes
    }

    enum CommitResult {
        case stored
        case adoptedInFlight
        case exceedsCap
    }

    /// Returns whether the entry was accepted. An entry larger than the whole cap is refused rather
    /// than made room for: evicting every other source for one that still does not fit would spend
    /// the store to hold nothing.
    @discardableResult
    func store(_ source: PrewarmedSource, for url: URL) -> Bool {
        let key = url.absoluteString
        lock.lock(); defer { lock.unlock() }
        return storeLocked(source, forKey: key)
    }

    func commitCompleted(_ source: PrewarmedSource,
                         replacing handle: InFlightPrewarm,
                         for url: URL) -> CommitResult {
        let key = url.absoluteString
        lock.lock(); defer { lock.unlock() }
        if inFlight[key] === handle {
            inFlight.removeValue(forKey: key)
        }
        guard handle.finishIfNotAdopted() else { return .adoptedInFlight }
        return storeLocked(source, forKey: key) ? .stored : .exceedsCap
    }

    private func storeLocked(_ source: PrewarmedSource, forKey key: String) -> Bool {
        guard source.byteCount <= totalByteCap else { return false }
        removeLocked(key)
        while _retainedBytes + source.byteCount > totalByteCap, let oldest = order.first {
            removeLocked(oldest)
        }
        entries[key] = source
        order.append(key)
        _retainedBytes += source.byteCount
        return true
    }

    /// Drops the entry of a warm that was cancelled after its head was stored. One made since stays.
    func discard(warmID: UUID, for url: URL) {
        let key = url.absoluteString
        lock.lock(); defer { lock.unlock() }
        if entries[key]?.warmID == warmID { removeLocked(key) }
    }

    /// Announces a start span on its way for a stored entry. False when that entry is already gone, and
    /// then there is nothing to fetch it for.
    func registerInFlightStart(_ handle: InFlightWarmedStart, for url: URL) -> Bool {
        let key = url.absoluteString
        lock.lock(); defer { lock.unlock() }
        guard entries[key] != nil else { return false }
        inFlightStarts[key] = handle
        return true
    }

    /// Adds a finished start span to its entry. False when the entry was adopted, displaced or cleared
    /// meanwhile, or when it would no longer fit the cap with the span. `warmed` nil ends a failed fetch.
    @discardableResult
    func commitStart(_ warmed: WarmedStart?, replacing handle: InFlightWarmedStart, for url: URL) -> Bool {
        let key = url.absoluteString
        lock.lock(); defer { lock.unlock() }
        guard inFlightStarts[key] === handle else { return false }
        inFlightStarts.removeValue(forKey: key)
        guard let warmed, var entry = entries[key] else { return false }
        entry.warmedStart = warmed
        guard entry.byteCount <= totalByteCap else { return false }
        return storeLocked(entry, forKey: key)
    }

    func registerInFlight(_ handle: InFlightPrewarm, for url: URL) {
        let key = url.absoluteString
        lock.lock()
        inFlight[key] = handle
        lock.unlock()
    }

    func unregisterInFlight(_ handle: InFlightPrewarm, for url: URL) {
        let key = url.absoluteString
        lock.lock()
        if inFlight[key] === handle {
            inFlight.removeValue(forKey: key)
        }
        lock.unlock()
    }

    /// The adoption path. Returns a completed entry (removing it), or snapshots and cancels an
    /// in-flight warm once it has buffered at least `inFlightAdoptionMinimumBytes`.
    func take(for url: URL, matchingHeaders: [String: String]? = nil) -> PrewarmedSource? {
        let key = url.absoluteString
        lock.lock()
        if var hit = entries[key] {
            let arriving = inFlightStarts.removeValue(forKey: key)
            removeLocked(key)
            lock.unlock()
            if hit.warmedStart == nil { hit.warmedStart = arriving?.takePartial() }
            return hit
        }
        let pending = inFlight[key]
        lock.unlock()
        guard let pending else { return nil }
        if let adopted = pending.adoptIfReady(
            minimumBytes: Self.inFlightAdoptionMinimumBytes,
            matchingHeaders: matchingHeaders) {
            unregisterInFlight(pending, for: url)
            return adopted
        }
        lock.lock(); defer { lock.unlock() }
        if let hit = entries[key], matchingHeaders == nil || hit.requestHeaders == matchingHeaders {
            removeLocked(key)
            return hit
        }
        return nil
    }

    /// Whether a source is warm, without consuming it. For diagnostics and tests; the playback path
    /// uses `take`.
    func isWarm(for url: URL) -> Bool {
        let key = url.absoluteString
        lock.lock(); defer { lock.unlock() }
        return entries[key] != nil
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        inFlight.removeAll()
        let arriving = Array(inFlightStarts.values)
        inFlightStarts.removeAll()
        defer { arriving.forEach { _ = $0.takePartial() } }
        order.removeAll()
        _retainedBytes = 0
    }

    private func removeLocked(_ key: String) {
        guard let existing = entries.removeValue(forKey: key) else { return }
        _retainedBytes -= existing.byteCount
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
    }
}
