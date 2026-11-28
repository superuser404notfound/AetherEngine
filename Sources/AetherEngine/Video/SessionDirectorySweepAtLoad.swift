import Foundation

/// AE#1148: the sweep every `load()` schedules. It lives apart from `SessionDirectoryLiveness.swift`
/// because it names `SegmentCache`, and the standalone packet-spool checks in `Scripts/` compile that
/// file without it.
extension SessionDirectoryLiveness {
    /// AE#1148: both sweeps used to run only where their owner builds a session directory, a
    /// `SegmentCache` (the native loopback route) or a disk packet spool. A process whose loads take
    /// the software path with the in-memory packet store (the tvOS default) or play audio only built
    /// neither, so a session killed mid-playback kept its segments (close to a gigabyte for a 4K
    /// title) in the temporary directory until a later native load. Every `load()` now runs both,
    /// whatever its route.
    static func sweepCrashRemnants(
        segmentsBase: URL = SegmentCache.defaultBaseDirectory,
        packetSpoolParent: URL = FileManager.default.temporaryDirectory,
        now: Date = Date()
    ) -> (segments: SweepResult, packetSpool: SweepResult) {
        let segments = SegmentCache.sweepStaleSessionDirs(baseDir: segmentsBase, currentSession: nil, now: now)
        let packetSpool = SoftwarePacketDiskFIFO.sweepStaleSessionDirs(parentDirectory: packetSpoolParent, now: now)
        return (segments, packetSpool)
    }

    private static let loadSweepQueue = DispatchQueue(label: "aether.stale-session-sweep", qos: .utility)
    private static let loadSweepLock = NSLock()
    nonisolated(unsafe) private static var loadSweepPending = false

    /// Runs `sweepCrashRemnants()` on a utility queue, off the load's path. A request made while one
    /// is still waiting to run joins it, so back-to-back loads cost one sweep.
    static func scheduleSweepAtLoad() {
        loadSweepLock.lock()
        let alreadyPending = loadSweepPending
        loadSweepPending = true
        loadSweepLock.unlock()
        guard !alreadyPending else { return }
        loadSweepQueue.async {
            loadSweepLock.lock()
            loadSweepPending = false
            loadSweepLock.unlock()
            let result = sweepCrashRemnants()
            let removed = result.segments.removedCount + result.packetSpool.removedCount
            let failures = result.segments.failureCount + result.packetSpool.failureCount
            guard removed > 0 || failures > 0 else { return }
            EngineLog.emit("[AetherEngine] AE#1148: stale sweep at load removed=\(removed) failures=\(failures)",
                           category: .session)
        }
    }
}
