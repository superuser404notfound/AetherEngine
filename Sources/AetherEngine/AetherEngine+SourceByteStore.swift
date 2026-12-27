import Foundation

/// `LoadOptions.sharesSourceBytes`: when the session makes its store of source bytes and when it
/// ends it. The store itself is `SourceByteStore`; the readers find it on their open profile.
extension AetherEngine {

    /// Whether a load with these options on this URL gets a store. HTTP(S) VOD read by the engine's
    /// own reader only: live windows move, a custom reader does its own I/O, and `nativeRemoteHLS`
    /// hands the URL to AVPlayer. A `sequentialOrigin` or `heldSourceConnection` session gets one too:
    /// its one request writes into it and side readers read only from it.
    nonisolated static func sharesSourceBytes(url: URL, options: LoadOptions, isCustomSource: Bool) -> Bool {
        guard options.sharesSourceBytes, !isCustomSource, !options.isLive, !options.nativeRemoteHLS
        else { return false }
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    /// Ends the previous load's store and makes this load's, when the options ask for one. Called
    /// once per `load()`, before the first open, so every reader of the session finds it.
    /// `keepExisting` reuses a live store for the same source across session-preserving reloads
    /// (`reloadAtCurrentPosition`, software escalation, AirPlay swap).
    func makeSourceByteStoreIfShared(url: URL, options: LoadOptions, keepExisting: Bool = false) {
        // A validator rejection and a discovered one-request origin both belong to the
        // session. Replacing a disabled store here would forget both.
        if keepExisting, let existing = sourceByteStore,
           Self.sharesSourceBytes(url: url, options: options, isCustomSource: isCustomSource) {
            if Self.sideReadersReadStoreOnly(options) { existing.forbidSideFetches() }
            return
        }
        endSourceByteStore()
        guard Self.sharesSourceBytes(url: url, options: options, isCustomSource: isCustomSource) else { return }
        let store = SourceByteStore.forSession(url: url, memoryBudgetBytes: options.sourceByteStoreMemoryBytes)
        if Self.sideReadersReadStoreOnly(options) { store.forbidSideFetches() }
        sourceByteStore = store
        sessionByteStores.set(store, for: url, headers: sessionRequestHeaders)
    }

    /// An origin that takes one request by contract: the playback reader's request is the only one, and
    /// every side reader reads the store (`SourceByteStore.sideFetchesAllowed`). The reader also sets
    /// this itself when it finds an undeclared origin sequential.
    nonisolated static func sideReadersReadStoreOnly(_ options: LoadOptions) -> Bool {
        options.heldSourceConnection || options.sequentialOrigin
    }

    /// Ends the session's store: its bytes are freed and its readers fall back to the network.
    /// `keepsSharing` puts an empty store in its place for the same source, for a teardown the
    /// session rebuilds from (the background), so the rebuild shares again without holding the
    /// old bytes while suspended.
    /// `keepsSideFetchBan` is for a failure: the session's readers may still be mounted, and on a
    /// one-request origin they must not all ask it for bytes the moment the store ends.
    /// Every other end is a teardown, after which the failed session's readers are closed, so it lifts
    /// a ban an earlier failure kept.
    func endSourceByteStore(keepsSharing: Bool = false, keepsSideFetchBan: Bool = false) {
        if !keepsSideFetchBan {
            sourceByteStoreEndedByFailure?.liftSideFetchBan()
            sourceByteStoreEndedByFailure = nil
        }
        guard let store = sourceByteStore else { return }
        if keepsSharing && !store.isEnabled { return }
        // Before the end, so no extractor opens on a store that is about to go.
        sessionByteStores.clear()
        let storeOnly = !store.sideFetchesAllowed
        store.end(keepsSideFetchBan: keepsSideFetchBan)
        if keepsSideFetchBan { sourceByteStoreEndedByFailure = store }
        sourceByteStore = nil
        guard keepsSharing, let url = loadedURL else { return }
        makeSourceByteStoreIfShared(url: url, options: loadedOptions)
        if storeOnly { sourceByteStore?.forbidSideFetches() }
    }
}

/// Where an extractor on a host-chosen URL finds the session's store. It asks at every open, off the
/// main actor, because a host builds its extractor before `load()` makes the store.
final class SessionByteStoreLookup: @unchecked Sendable {
    private let lock = NSLock()
    private var current: (url: URL, headers: RequestHeaderStore, store: SourceByteStore)?

    func set(_ store: SourceByteStore, for url: URL, headers: RequestHeaderStore) {
        lock.withLock { current = (url, headers, store) }
    }
    func clear() { lock.withLock { current = nil } }

    /// The running session's store when `url` is the URL it loaded, byte for byte. Another URL may be
    /// another file (the original beside a transcode), whose length would turn the store off. So may
    /// other headers: a request without the session's sign-in can bring a login page, and its bytes
    /// would become the session's.
    ///
    /// Nil on a one-request origin. Side readers read only the store there, and a film-wide scan
    /// (`PictureAreaScanner`) would lose every sample playback has not reached. The host's extractor
    /// keeps its own requests, as without the option.
    func store(for url: URL, headers: [String: String]) -> SourceByteStore? {
        guard let current = lock.withLock({ current }),
              current.url.absoluteString == url.absoluteString, current.headers.current == headers,
              current.store.sideFetchesAllowed else { return nil }
        return current.store
    }
}

extension AetherEngine {
    /// The memprobe field for the session's store: `store=<held>/<peak>MB hit=<served>MB`, plus
    /// `off` once validators disabled it. Empty without a store.
    nonisolated static func sourceByteStoreFragment(_ status: SourceByteStore.Status?) -> String {
        guard let status else { return "" }
        let mb = { (bytes: Int64) in bytes / 1_048_576 }
        return "store=\(mb(Int64(status.allocatedBytes)))/\(mb(Int64(status.peakAllocatedBytes)))MB "
            + "storeHitMB=\(mb(status.hitBytes)) " + (status.isEnabled ? "" : "storeOff ")
    }
}
