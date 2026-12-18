import Foundation
import Testing
@testable import AetherEngine

/// AE#451: `SegmentCache.init` sweeps sibling session dirs by AGE alone. A directory's creation
/// date is its session's START time, so a session an hour in is indistinguishable from a crashed
/// one, and a second engine constructed in the same process (or a second non-sandboxed process,
/// which shares NSTemporaryDirectory with the first) deletes a running session's segments.
@Suite("AE#451 stale-session sweep liveness")
struct Issue451SessionSweepLivenessTests {

    private func makeBase() -> URL {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ae451-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// Backdate a directory past the one-hour cutoff the sweep uses.
    @discardableResult
    private func backdate(_ url: URL, seconds: TimeInterval = 7200) -> Bool {
        let past = Date().addingTimeInterval(-seconds)
        try? FileManager.default.setAttributes([.creationDate: past], ofItemAtPath: url.path)
        let read = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        return read.map { $0 < Date().addingTimeInterval(-3600) } ?? false
    }

    @Test("A crashed sibling older than the cutoff is still swept")
    func deadSiblingIsSwept() {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let dead = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dead, withIntermediateDirectories: true)
        #expect(backdate(dead), "the fixture must actually be older than the cutoff")

        let c = SegmentCache(baseDirectory: base)
        defer { c.close() }

        #expect(!FileManager.default.fileExists(atPath: dead.path),
                "an unheld directory past the cutoff is exactly what the sweep exists for")
    }

    /// Audit NAT-201: the software packet spool shares the sweep. Unrelated entries in a busy temporary
    /// directory do not use up its budget, and the one-hour age applies instead of one day.
    @Test("The packet spool sweep reaches an old spool behind 100 unrelated entries and spares a leased one")
    func packetSpoolRemnantIsSweptBehindUnrelatedEntries() throws {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        for index in 0..<100 {
            try FileManager.default.createDirectory(
                at: base.appendingPathComponent("unrelated-\(index)", isDirectory: true),
                withIntermediateDirectories: true)
        }
        let prefix = SoftwarePacketDiskFIFO.directoryPrefix
        let dead = base.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        let live = base.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        for url in [dead, live] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            #expect(backdate(url))
        }
        let lease = try SessionDirectoryLiveness.acquireExclusive(sessionDir: live)
        defer { Darwin.close(lease) }

        let result = SoftwarePacketDiskFIFO.sweepStaleSessionDirs(parentDirectory: base)

        #expect(!FileManager.default.fileExists(atPath: dead.path))
        #expect(FileManager.default.fileExists(atPath: live.path))
        #expect(result.removedCount == 1)
    }

    /// The spool sweeps on every software session start, so it has to stay off the shared temporary
    /// directory: a non-sandboxed process shares that directory with every other process of the user,
    /// and a walk of one holding 80k entries took 8 s, all of it before the first frame.
    @Test("The packet spool keeps its session directories in a folder of its own")
    func packetSpoolLivesInItsOwnFolder() throws {
        let (store, _, claim) = try #require(try SoftwarePlaybackHost.makePacketStore(
            storage: .disk, forwardSegments: 10, claims: RetentionClaims()))
        defer { try? store.close(); claim?.release() }
        let fifo = try #require(store as? SoftwarePacketDiskFIFO)
        let parent = fifo.storageDirectory.deletingLastPathComponent().standardizedFileURL
        #expect(parent == SoftwarePacketDiskFIFO.defaultParentDirectory.standardizedFileURL)
        #expect(parent != FileManager.default.temporaryDirectory.standardizedFileURL)
    }

    @Test("A sibling younger than the cutoff is spared")
    func youngSiblingIsSpared() {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let young = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: young, withIntermediateDirectories: true)

        let c = SegmentCache(baseDirectory: base)
        defer { c.close() }

        #expect(FileManager.default.fileExists(atPath: young.path))
    }

    @Test("A LIVE sibling older than the cutoff survives a second cache's sweep")
    func liveSiblingSurvivesTheSweep() {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let live = SegmentCache(baseDirectory: base)
        defer { live.close() }
        live.store(index: 0, data: Data(repeating: 0xAA, count: 128))
        #expect(live.peekURL(index: 0) != nil)

        // An hour into a film: the directory's creation date is the session's start.
        #expect(backdate(live.sessionDir), "the fixture must actually be older than the cutoff")

        let second = SegmentCache(baseDirectory: base)
        defer { second.close() }

        #expect(FileManager.default.fileExists(atPath: live.sessionDir.path),
                "the running session's directory must survive a sibling's construction")
        #expect(live.peekURL(index: 0) != nil,
                "and its stored segments with it")
    }

    @Test("A stale marker nobody holds does not protect a dead directory")
    func unheldMarkerDoesNotProtect() {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let dead = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dead, withIntermediateDirectories: true)
        // Same file a live session would leave behind, but no process holds it.
        FileManager.default.createFile(atPath: dead.appendingPathComponent("session.lock").path,
                                       contents: Data())
        #expect(backdate(dead))

        let c = SegmentCache(baseDirectory: base)
        defer { c.close() }

        #expect(!FileManager.default.fileExists(atPath: dead.path),
                "liveness is the held lock, not the file's presence")
    }

    /// The second half: bookkeeping outlives the file, and every consumer of "is it stored"
    /// inherits the lie. The server's file path answers a 404 the #50 in-range rule forbids,
    /// and AVPlayer treats a 404 on a VOD segment as terminal.
    @Test("A segment whose file vanished stops answering 'stored'")
    func vanishedFileStopsAnsweringStored() {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let c = SegmentCache(baseDirectory: base)
        defer { c.close() }
        c.store(index: 4, data: Data(repeating: 0xBB, count: 512))
        #expect(c.peekURL(index: 4) != nil)
        #expect(c.totalBytes == 512)

        // Whatever removed it (a sibling's sweep, the OS reclaiming tmp) is outside this class.
        if let url = c.peekURL(index: 4) { try? FileManager.default.removeItem(at: url) }

        #expect(c.peekURL(index: 4) == nil,
                "a URL handed to a response must name a file that exists")
        #expect(c.peek(index: 4) == nil)
        #expect(c.totalBytes == 0, "the byte ledger must drop what the disk no longer holds")
    }

    @Test("The blocking fetch path drops a vanished entry instead of failing every retry")
    func fetchDropsAVanishedEntry() {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let c = SegmentCache(baseDirectory: base)
        defer { c.close() }
        c.store(index: 2, data: Data(repeating: 0xDD, count: 64))
        if let url = c.peekURL(index: 2) { try? FileManager.default.removeItem(at: url) }

        // The serve that finds nothing answers a retriable 503; without dropping the entry, the
        // next fetch takes the same branch and the producer is never asked to make it again.
        #expect(c.fetch(index: 2, timeout: 0.05) == nil)
        #expect(c.peekURL(index: 2) == nil)
        #expect(c.count == 0)

        c.store(index: 2, data: Data(repeating: 0xEE, count: 96))
        #expect(c.fetch(index: 2, timeout: 0.05)?.count == 96,
                "and the index is producible again")
    }

    @Test("A store into a session directory that vanished re-creates it")
    func storeRecreatesAVanishedSessionDirectory() {
        let base = makeBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let c = SegmentCache(baseDirectory: base)
        defer { c.close() }

        try? FileManager.default.removeItem(at: c.sessionDir)

        c.store(index: 7, data: Data(repeating: 0xCC, count: 256))
        #expect(c.peekURL(index: 7) != nil,
                "a session must stay writable after something else deleted its directory")
        #expect(c.peek(index: 7)?.count == 256)
    }

    /// AE#1148: the sweep a load runs needs no segment cache or disk spool of its own, so a process
    /// whose loads take the software path with the memory store, or play audio only, still clears a
    /// killed session's directories.
    @Test("AE#1148: the sweep at load takes dead segment and spool directories and spares held ones")
    func sweepAtLoadTakesDeadSessionsOfBothKinds() throws {
        let segmentsBase = makeBase()
        let spoolParent = makeBase()
        defer {
            try? FileManager.default.removeItem(at: segmentsBase)
            try? FileManager.default.removeItem(at: spoolParent)
        }
        let deadSegments = segmentsBase.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let liveSegments = segmentsBase.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let prefix = SoftwarePacketDiskFIFO.directoryPrefix
        let deadSpool = spoolParent.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        let unrelated = spoolParent.appendingPathComponent("unrelated", isDirectory: true)
        for url in [deadSegments, liveSegments, deadSpool, unrelated] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            #expect(backdate(url))
        }
        try Data(count: 1024).write(to: deadSegments.appendingPathComponent("seg-1-1.m4s"))
        let lease = try SessionDirectoryLiveness.acquireExclusive(sessionDir: liveSegments)
        defer { Darwin.close(lease) }

        let result = SessionDirectoryLiveness.sweepCrashRemnants(
            segmentsBase: segmentsBase, packetSpoolParent: spoolParent)

        #expect(!FileManager.default.fileExists(atPath: deadSegments.path))
        #expect(!FileManager.default.fileExists(atPath: deadSpool.path))
        #expect(FileManager.default.fileExists(atPath: liveSegments.path),
                "a held marker is a live session, whichever sweep looks at it")
        #expect(FileManager.default.fileExists(atPath: unrelated.path),
                "the spool sweep only takes its own prefixed directories in the shared temporary directory")
        #expect(result.segments.removedCount == 1)
        #expect(result.packetSpool.removedCount == 1)
    }

    /// The sweep at load looks for spools where the spool puts them: a dead spool in
    /// `aether-software-packets/` goes without a caller naming that folder.
    @Test("AE#1148: the sweep at load finds dead spools in the spool's own folder by default")
    func sweepAtLoadLooksInTheSpoolFolder() throws {
        let segmentsBase = makeBase()
        defer { try? FileManager.default.removeItem(at: segmentsBase) }
        let parent = SoftwarePacketDiskFIFO.defaultParentDirectory
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let deadSpool = parent.appendingPathComponent(
            SoftwarePacketDiskFIFO.directoryPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: deadSpool, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: deadSpool) }
        #expect(backdate(deadSpool))

        // The folder is shared with every earlier run on this machine, and one sweep removes at most
        // eight dead spools, so sweep until this one is gone or a pass finds nothing left to remove.
        for _ in 0..<64 where FileManager.default.fileExists(atPath: deadSpool.path) {
            let result = SessionDirectoryLiveness.sweepCrashRemnants(segmentsBase: segmentsBase)
            if result.packetSpool.removedCount == 0 { break }
        }
        // Every engine load in this process schedules a sweep at load over the same folder. When that
        // sweep holds this spool's lease, a pass here spares it and removes nothing while the other one
        // is removing it. Wait for that lease (the sweep's own lock, so no timer), then look again.
        if FileManager.default.fileExists(atPath: deadSpool.path) {
            let marker = deadSpool.appendingPathComponent(SessionDirectoryLiveness.markerName).path
            let fd = open(marker, O_RDWR | O_CLOEXEC)   // no marker: no sweep has leased it
            if fd >= 0 {
                flock(fd, LOCK_EX)
                flock(fd, LOCK_UN)
                close(fd)
            }
            if FileManager.default.fileExists(atPath: deadSpool.path) {
                _ = SessionDirectoryLiveness.sweepCrashRemnants(segmentsBase: segmentsBase)
            }
        }

        #expect(!FileManager.default.fileExists(atPath: deadSpool.path))
    }

    @Test("AE#1148: the sweep at load spares a dead session younger than the cutoff")
    func sweepAtLoadSparesYoungSessions() throws {
        let segmentsBase = makeBase()
        let spoolParent = makeBase()
        defer {
            try? FileManager.default.removeItem(at: segmentsBase)
            try? FileManager.default.removeItem(at: spoolParent)
        }
        let young = segmentsBase.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: young, withIntermediateDirectories: true)

        let result = SessionDirectoryLiveness.sweepCrashRemnants(
            segmentsBase: segmentsBase, packetSpoolParent: spoolParent)

        #expect(FileManager.default.fileExists(atPath: young.path))
        #expect(result.segments.removedCount == 0)
    }

    /// AE#1148: the sweep tests above call `sweepCrashRemnants` directly. This one pins the wiring,
    /// so dropping the call from `loadSession` fails a test. A load that fails at the probe still
    /// schedules it, because the call is the first thing a load does.
    @Test("AE#1148: every load schedules the sweep, even one that fails at the probe")
    @MainActor
    func everyLoadSchedulesTheSweep() async throws {
        let engine = try AetherEngine()
        var scheduled = 0
        engine.sweepAtLoad = { scheduled += 1 }
        let missing = URL(fileURLWithPath: "/nonexistent-ae1148-\(UUID().uuidString).m4a")

        _ = try? await engine.load(url: missing)
        #expect(scheduled >= 1)
        let afterFirst = scheduled
        _ = try? await engine.load(url: missing)
        #expect(scheduled > afterFirst)
        engine.stop()
    }

    /// AE#1148: the spool half lists the whole temporary directory, so a zap every few seconds must not
    /// pay for it each time. Directories qualify only after an hour, so ten minutes loses nothing.
    @Test("AE#1148: the sweep at load runs at most once per interval")
    func sweepAtLoadIsThrottled() {
        var throttle = SessionDirectoryLiveness.LoadSweepThrottle()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let interval = SessionDirectoryLiveness.loadSweepInterval
        let first = throttle.admit(now: t0)
        let oneSecondLater = throttle.admit(now: t0.addingTimeInterval(1))
        let justInside = throttle.admit(now: t0.addingTimeInterval(interval - 1))
        let atInterval = throttle.admit(now: t0.addingTimeInterval(interval))
        let clockSteppedBack = throttle.admit(now: t0.addingTimeInterval(interval - 5))
        #expect(first)
        #expect(!oneSecondLater)
        #expect(!justInside)
        #expect(atInterval)
        #expect(clockSteppedBack, "a clock that stepped back must not stop the sweep for good")
    }
}
