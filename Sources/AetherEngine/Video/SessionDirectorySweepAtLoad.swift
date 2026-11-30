import Foundation
import os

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

    /// How often the sweep may run at all. Directories only qualify after an hour, so ten minutes loses
    /// nothing, and the spool half lists the whole temporary directory, which a channel zap every few
    /// seconds should not pay for each time.
    static let loadSweepInterval: TimeInterval = 600

    /// When the last sweep was scheduled. Nil until the first.
    struct LoadSweepThrottle {
        var lastScheduled: Date?

        mutating func admit(now: Date, interval: TimeInterval = loadSweepInterval) -> Bool {
            if let last = lastScheduled, now.timeIntervalSince(last) < interval, now >= last { return false }
            lastScheduled = now
            return true
        }
    }

    private static let loadSweepQueue = DispatchQueue(label: "aether.stale-session-sweep", qos: .utility)
    private static let loadSweepThrottle = OSAllocatedUnfairLock(initialState: LoadSweepThrottle())

    /// Runs `sweepCrashRemnants()` on a utility queue, off the caller's path, at most once per
    /// `loadSweepInterval`. A request inside that window, a running sweep included, is dropped.
    static func scheduleSweepAtLoad(now: Date = Date()) {
        guard loadSweepThrottle.withLock({ $0.admit(now: now) }) else { return }
        loadSweepQueue.async {
            let result = sweepCrashRemnants()
            let removed = result.segments.removedCount + result.packetSpool.removedCount
            let failures = result.segments.failureCount + result.packetSpool.failureCount
            guard removed > 0 || failures > 0 else { return }
            EngineLog.emit("[AetherEngine] AE#1148: stale sweep at load removed=\(removed) failures=\(failures)",
                           category: .session)
        }
    }
}
