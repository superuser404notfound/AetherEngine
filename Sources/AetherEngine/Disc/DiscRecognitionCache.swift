import Foundation

/// The reusable result of recognizing a DVD / Blu-ray disc structure, minus the reader-bound
/// `ConcatIOReader`. A cache hit rebuilds the reader over the caller's fresh `IOReader` from
/// `extents`, so none of the UDF / ISO9660 directory parse or the per-playlist (.mpls) / .IFO reads
/// have to run again.
struct DiscRecognition: Sendable {
    let formatHint: String
    let titles: [DiscTitle]
    let selectedTitleIndex: Int
    let extents: [(offset: Int64, length: Int64)]
    /// Per-clip presentation-offset spans for the selected multi-clip Blu-ray title; empty otherwise.
    /// Cached so a re-open (subtitle side demuxer, reload) rebuilds the same normalized timeline (AE#105).
    let clipTimeline: [ClipSpan]
    /// The selected title's EP-map seek table, cached with it so a re-open seeks the same way.
    let seekTable: DiscSeekTable?
    /// The selected DVD title's time map, cached so a re-open seeks the same way.
    let dvdTimeMap: DVDTimeMap?
    /// Blu-ray: what the title list leaves out (AE#1255), so a cache hit reports the same as the read.
    let playlistInventory: DiscPlaylistInventory?

    init(formatHint: String, titles: [DiscTitle], selectedTitleIndex: Int,
         extents: [(offset: Int64, length: Int64)], clipTimeline: [ClipSpan] = [],
         seekTable: DiscSeekTable? = nil, dvdTimeMap: DVDTimeMap? = nil,
         playlistInventory: DiscPlaylistInventory? = nil) {
        self.playlistInventory = playlistInventory
        self.seekTable = seekTable
        self.dvdTimeMap = dvdTimeMap
        self.formatHint = formatHint
        self.titles = titles
        self.selectedTitleIndex = selectedTitleIndex
        self.extents = extents
        self.clipTimeline = clipTimeline
    }
}

/// Memoizes `DiscReader.wrap` per source identity + selected title.
///
/// On a remote ISO every demuxer open re-runs disc recognition: the UDF / ISO9660 directory parse
/// plus a read of every `.mpls` (Blu-ray) or `.IFO` (DVD) over HTTP. The main pump does it at load,
/// and the subtitle side demuxer does it again on every track switch (#76), so a single subtitle
/// swap re-opens the "disc tray". Disc content at a URL is immutable within a session, so the parsed
/// title list and clip extents are safe to reuse: a hit skips straight to building the concat reader.
///
/// Thread-safe because the main demuxer and the subtitle side demuxer can open concurrently on
/// different threads. Entries are KB-scale (offset/length pairs + title metadata); a small LRU bounds
/// memory without needing explicit per-session eviction, though `AetherEngine` also clears it when a
/// new URL loads.
enum DiscRecognitionCache {
    /// One cache: the process-wide one, or a task's own (`scoped`).
    final class Store: @unchecked Sendable {
        fileprivate let lock = NSLock()
        fileprivate var entries: [String: DiscRecognition] = [:]
        fileprivate var order: [String] = []   // LRU recency, most-recent last
        init() {}
    }

    private static let shared = Store()
    /// A task's own cache, for tests that need a hit to survive: every engine load clears the shared
    /// one, and the test suite loads engines in parallel, so a cache-hit test failed whenever another
    /// test's load landed between its two reads.
    @TaskLocal static var scoped: Store?
    private static var current: Store { scoped ?? shared }
    private static let capacity = 6

    private static func compositeKey(_ key: String, selectTitleID: Int?) -> String {
        "\(key)#\(selectTitleID ?? -1)"
    }

    static func lookup(key: String, selectTitleID: Int?) -> DiscRecognition? {
        let ck = compositeKey(key, selectTitleID: selectTitleID)
        let s = current
        s.lock.lock(); defer { s.lock.unlock() }
        guard let hit = s.entries[ck] else { return nil }
        if let i = s.order.firstIndex(of: ck) { s.order.remove(at: i) }
        s.order.append(ck)
        return hit
    }

    /// The title list of any recognition cached for `key`, whichever title it opened. Every entry of one
    /// source lists the same titles, so a pick by playlist name can find its id here (AE#1171).
    static func titles(key: String) -> [DiscTitle]? {
        let prefix = "\(key)#"
        let s = current
        s.lock.lock(); defer { s.lock.unlock() }
        return s.order.last(where: { $0.hasPrefix(prefix) }).flatMap { s.entries[$0]?.titles }
    }

    static func store(key: String, selectTitleID: Int?, _ recognition: DiscRecognition) {
        let ck = compositeKey(key, selectTitleID: selectTitleID)
        let s = current
        s.lock.lock(); defer { s.lock.unlock() }
        if s.entries[ck] == nil, s.order.count >= capacity, let evict = s.order.first {
            s.order.removeFirst()
            s.entries[evict] = nil
        }
        s.entries[ck] = recognition
        if let i = s.order.firstIndex(of: ck) { s.order.remove(at: i) }
        s.order.append(ck)
    }

    static func clear() {
        let s = current
        s.lock.lock(); defer { s.lock.unlock() }
        s.entries.removeAll()
        s.order.removeAll()
    }
}
