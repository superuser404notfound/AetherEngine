import AVFoundation
import Combine
import Darwin
import Foundation
import Testing
@testable import AetherEngine

@Suite(.serialized, .timeLimit(.minutes(3)))
@MainActor
struct LiveLoopbackRecoveryTests {
    @Test("AE#1304: recovery uses the served hold-back and never seeks backward")
    func target() {
        #expect(LoadOptions().rejoinsLiveEdgeAfterStall)
        #expect(!LoadOptions(rejoinsLiveEdgeAfterStall: false).rejoinsLiveEdgeAfterStall)
        #expect(SessionOptionCorrection.knownFields.contains("rejoinsLiveEdgeAfterStall"))
        let range = 5794.95...5854.95
        func landing(_ held: Double, cushion: Double? = nil) -> Double? {
            LiveReloadPolicy.catchUpTarget(after: held, resident: range, targetDuration: 3, cushion: cushion)
        }
        #expect(landing(5820) == 5845.95)
        #expect(landing(5820, cushion: 15) == 5839.95)
        #expect(landing(5852.92) == nil)
        #expect(landing(5845.95) == nil)
        // Within one target duration of the target is the edge's own sawtooth: no seek.
        #expect(landing(5843.5) == nil)
        #expect(landing(5842.9) == 5845.95)
        // Only a stall at the source's newest segment is answered.
        #expect(LiveReloadPolicy.stallStartsAtEdge(playhead: 5.88, ceiling: 6, targetDuration: 3))
        #expect(LiveReloadPolicy.stallStartsAtEdge(playhead: 3, ceiling: 6, targetDuration: 3))
        #expect(!LiveReloadPolicy.stallStartsAtEdge(playhead: 20, ceiling: 60, targetDuration: 3))
        // AE#1328: a quiet source retires after one segment of playback; a backlog already in the
        // cache waits for AVPlayer's edge, up to four segments.
        #expect(!LiveReloadPolicy.stallCatchUpExpired(held: 5.9, playhead: 8.5, targetDuration: 3, backlogResident: false))
        #expect(LiveReloadPolicy.stallCatchUpExpired(held: 5.9, playhead: 9.9, targetDuration: 3, backlogResident: false))
        #expect(!LiveReloadPolicy.stallCatchUpExpired(held: 5.9, playhead: 9.9, targetDuration: 3, backlogResident: true))
        #expect(LiveReloadPolicy.stallCatchUpExpired(held: 5.9, playhead: 18.5, targetDuration: 3, backlogResident: true))
        // An item whose playlist predates the burst ends 0.5 s ahead: the catch-up waits for the reload.
        #expect(!LiveReloadPolicy.catchUpReachesTarget(playhead: 10.5, edge: 11, target: 19, targetDuration: 3))
        #expect(LiveReloadPolicy.catchUpReachesTarget(playhead: 10.5, edge: 17, target: 19, targetDuration: 3))
        #expect(LiveReloadPolicy.catchUpReachesTarget(playhead: 10.5, edge: 28, target: 19, targetDuration: 3))
        #expect(LiveResumeClamp(skippedSeconds: 1, behindLiveSeconds: 0).cause == .pause)
    }

    @Test("AE#1304: a pause and a new session discard a pending recovery")
    func cancelRecovery() throws {
        let engine = AetherEngine()
        engine.adoptSessionLiveness(from: LoadOptions(isLive: true))
        engine.pendingLiveCatchUp = (1, engine.currentSeekGeneration, 4, .stall)
        engine.liveCatchUpAfterOutageSwap = (1, engine.currentSeekGeneration, 4)
        engine.pause()
        #expect(engine.pendingLiveCatchUp == nil)
        #expect(engine.liveCatchUpAfterOutageSwap == nil)
        engine.pendingLiveCatchUp = (1, engine.currentSeekGeneration, 4, .stall)
        engine.liveCatchUpAfterOutageSwap = (1, engine.currentSeekGeneration, 4)
        engine.stop()
        #expect(engine.pendingLiveCatchUp == nil)
        #expect(engine.liveCatchUpAfterOutageSwap == nil)
    }

    // AE#1304. Feeds FLV bytes up to a gated offset, parking without EOF between stages
    // so the session can stall, recover from a burst, and keep receiving fresh segments.
    private final class StagedFeed: IOReader, @unchecked Sendable {
        private let bytes: Data
        private let gate = NSCondition()
        private var cursor = 0
        private var limit: Int
        private var closed = false
        let discImageProbeEnabled = false

        init(bytes: Data, initialLimit: Int) {
            self.bytes = bytes
            self.limit = initialLimit
        }

        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            guard let buffer else { return -1 }
            gate.lock()
            defer { gate.unlock() }
            while cursor == limit && !closed { gate.wait() }
            guard !closed else { return -1 }
            let count = min(Int(size), limit - cursor)
            bytes.copyBytes(to: buffer, from: cursor..<(cursor + count))
            cursor += count
            return Int32(count)
        }

        func release(upTo newLimit: Int) {
            gate.lock()
            if newLimit > limit { limit = min(newLimit, bytes.count) }
            gate.broadcast()
            gate.unlock()
        }

        func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
        func cancel() { close() }
        func close() {
            gate.lock()
            closed = true
            gate.broadcast()
            gate.unlock()
        }
    }

    // AE#1304. Local streaming HTTP-FLV origin with the same staged gating over a real TCP socket.
    private final class StagedHTTPFLVOrigin: @unchecked Sendable {
        let port: UInt16
        private let listener: LoopbackListener
        private let bytes: Data
        private let gate = NSCondition()
        private var limit: Int
        private var stopped = false
        private var activeSockets: [Int32] = []

        init?(bytes: Data, initialLimit: Int) {
            guard let listener = LoopbackListener(backlog: 8) else { return nil }
            self.listener = listener
            self.bytes = bytes
            self.limit = initialLimit
            self.port = listener.port
            listener.start { [self] fd in serve(fd); return true }
        }

        var url: URL { URL(string: "http://127.0.0.1:\(port)/live.flv")! }

        func release(upTo newLimit: Int) {
            gate.lock()
            if newLimit > limit { limit = min(newLimit, bytes.count) }
            gate.broadcast()
            gate.unlock()
        }

        // The serving thread owns its fd and closes it under the gate, after taking it out of
        // `activeSockets`. So a shutdown made under the gate only ever reaches a socket still
        // open here, never a number another suite has been handed since (see LoopbackListener).
        func stop() {
            gate.lock()
            stopped = true
            for fd in activeSockets { _ = shutdown(fd, SHUT_RDWR) }
            gate.broadcast()
            gate.unlock()
            listener.stop()
        }

        private func serve(_ fd: Int32) {
            gate.lock()
            if stopped { gate.unlock(); close(fd); return }
            activeSockets.append(fd)
            gate.unlock()
            Thread.detachNewThread { [self] in
                defer {
                    gate.lock()
                    activeSockets.removeAll { $0 == fd }
                    close(fd)
                    gate.unlock()
                }
                var req = [UInt8](repeating: 0, count: 4096)
                var got = 0
                while got < req.count {
                    let n = req.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, $0.count - got, 0) }
                    if n <= 0 { return }
                    got += n
                    if got >= 4, let s = String(bytes: req[..<got], encoding: .utf8), s.contains("\r\n\r\n") { break }
                }
                let header = Data("HTTP/1.1 200 OK\r\nContent-Type: video/x-flv\r\nConnection: close\r\n\r\n".utf8)
                guard Self.writeAll(header, to: fd) else { return }
                var cursor = 0
                while true {
                    gate.lock()
                    while cursor == limit && !stopped { gate.wait() }
                    let stopNow = stopped
                    let target = limit
                    gate.unlock()
                    if stopNow { return }
                    if cursor < target {
                        let chunk = bytes.subdata(in: cursor..<target)
                        guard Self.writeAll(chunk, to: fd) else { return }
                        cursor = target
                    }
                }
            }
        }

        private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                var written = 0
                while written < raw.count {
                    let n = send(fd, base + written, raw.count - written, 0)
                    if n <= 0 { return false }
                    written += n
                }
                return true
            }
        }
    }

    enum Mode: CaseIterable { case liveOnly, dvr, optOut }

    /// What `recovery(outage:mode:)` observes, written on the main actor by sinks on the engine's own
    /// reports: the stall, then each published time. The test task only waits for the last entry,
    /// so a runner that leaves it unscheduled cannot move a sample or a release.
    @MainActor private final class Observation {
        var held: Double?
        var itemAtStall: Int?
        var seekGenerationBefore: UInt64?
        var landingBar: Double?
        var landed: Double?
        var landedAt: ContinuousClock.Instant?
        var landedItem: Int?
        var edgeAtLanding: Double?
        var itemEdgeAtLanding: Double?
        var refreshed = false
        var settled: Double?
        var settledAt: ContinuousClock.Instant?
        var settledItem: Int?
        var jumps: UInt64?
        var pendingAfter: Bool?
        var moves: [LiveResumeClamp] = []
        var realTime: Task<Void, Never>?
    }

    /// Whether a live-only stall leg's catch-up has been decided: it jumped, or it ran out of time.
    /// The bar alone is not enough: a main actor back late first sees the playhead past it before
    /// the catch-up had its turn (AE#1328: landed 9.90 with the jump to 21 still to come).
    @MainActor private static func catchUpDecided(engine: AetherEngine, host: NativeAVPlayerHost, seen: Observation,
                                       stallLeg: Bool, mode: Mode) -> Bool {
        guard stallLeg, mode == .liveOnly else { return true }
        guard engine.pendingLiveCatchUp == nil else { return false }
        if let before = seen.seekGenerationBefore, engine.currentSeekGeneration != before { return true }
        guard let held = seen.held, let duration = engine.liveTargetDurationSeconds else { return false }
        return host.renderedTime - held > duration * LiveReloadPolicy.stallCatchUpHardLimitTargetDurations
    }

    /// How far the playhead got ahead of real time between two samples. Playing at rate 1 it is about
    /// zero, a stall makes it negative, and only a forward jump makes it large.
    private static func playheadLead(_ advanced: Double, over gap: Duration) -> Double {
        advanced - Double(gap.components.seconds) - Double(gap.components.attoseconds) / 1e18
    }

    /// After its backlog a live source goes on delivering in real time, and the tests have to as
    /// well. A burst followed by silence deadlocked the outage leg: the engine swaps once its 3 s
    /// poll finds the source cutting again, and a poll that a loaded machine ran 4.5 s after the
    /// burst found it late once more, while the test held the rest back until the swap had landed
    /// (full-suite run, the window ran out at 11:07:08.872, the backlog was cut 11 ms later, and no
    /// swap followed).
    private static func deliverInRealTime(after seconds: Double, bytes: Data,
                                          release: @escaping @Sendable (Int) -> Void) -> Task<Void, Never> {
        Task.detached {
            let start = ContinuousClock.now
            while true {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                let at = seconds + (ContinuousClock.now - start) / .seconds(1)
                release(LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: at))
            }
        }
    }

    @Test("AE#1304: live-only catches up once after a stall or a drained window, DVR and opt-out hold",
          arguments: [false, true], Mode.allCases)
    func recovery(outage: Bool, mode: Mode) async throws {
        let bytes = try LiveLoopbackFLVFixture.data()
        let stage1 = LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: outage ? 11 : 5)
        let stage1Refresh = LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: 6.5)
        let stage2 = LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: 28)
        let feed = StagedFeed(bytes: bytes, initialLimit: stage1)
        let engine = AetherEngine()
        // The fixture goes quiet after its backlog on purpose; these legs pin the catch-up against a
        // 3 x TARGETDURATION holdback, not the deeper one a join serves a source it takes as bursting.
        engine.liveBurstJoinsForTesting = false
        defer { feed.close(); engine.stop() }
        var options = LoadOptions(isLive: true, dvrWindowSeconds: mode == .dvr ? 120 : nil)
        if mode == .optOut { options.rejoinsLiveEdgeAfterStall = false }
        options.suppressDisplayCriteria = true
        // The stall leg is about the stall, so the outage clocks are lifted there. Shipped, the window
        // can close after 4.5 s of silence, and a slow start on a loaded runner spent that before the
        // stall came: the refresh then swapped the item ahead of the backlog, or a close after the
        // stall added a swap and its seek (both on CI, 2026-12-19).
        try await HLSVideoEngine.$liveStallClocksLiftedForTesting.withValue(!outage) {
            try await engine.load(source: .custom(feed, formatHint: "flv"), options: options)
        }
        #expect(engine.nativeVideoSession?.provider?.outageCloseSuppressed == !outage)
        let host = try #require(engine.nativeHost)
        let seen = Observation()
        let clampReport = engine.liveResumeClamped.sink { move in
            MainActor.assumeIsolated { if seen.settled == nil { seen.moves.append(move) } }
        }
        // The stall leg hands the producer its refresh and its backlog from the engine's own reports,
        // in the same main-actor turn, not from this task. A loaded runner left this task unscheduled
        // for tens of seconds between the stall and the release, and every engine clock shorter than
        // that gap (the producer's 35 s give-up, the item swap after a long stall) then decided the
        // test instead of the catch-up (full local run, 2026-12-19).
        let stallReport = engine.$isBuffering.sink { buffering in
            MainActor.assumeIsolated {
                // The rendered time keeps the first gate's brief wait (3.99 s on CI) from counting.
                guard !outage, buffering, seen.held == nil, host.renderedTime > 5 else { return }
                seen.held = host.renderedTime
                seen.itemAtStall = host.itemGeneration
                seen.seekGenerationBefore = engine.currentSeekGeneration
                // Without a duration yet, the test task sets the bar after its #require.
                if let duration = engine.liveTargetDurationSeconds {
                    seen.landingBar = host.renderedTime + (mode == .liveOnly ? duration : 1)
                }
                // @Published reports in willSet, before the engine's didSet arms the catch-up, so the
                // backlog follows in the next main-actor turn, as it did when the test task sent it.
                Task { @MainActor in
                    feed.release(upTo: stage2)
                    seen.realTime = Self.deliverInRealTime(after: 28, bytes: bytes) { feed.release(upTo: $0) }
                }
            }
        }
        // The landing and the settled place are sampled on the engine's published times for the same
        // reason: sampled late, a DVR viewer playing on from the held place reads as one moved to live.
        let timeReport = engine.clock.$currentTime.sink { _ in
            MainActor.assumeIsolated {
                // Move the stall past 5 s of playback, so the stall report cannot take the start for it.
                if !outage, !seen.refreshed, host.renderedTime > 2.5 {
                    seen.refreshed = true
                    feed.release(upTo: stage1Refresh)
                }
                guard host.timeControlStatus == .playing, !host.seekInFlight else { return }
                if let bar = seen.landingBar, seen.landed == nil, host.renderedTime > bar,
                   Self.catchUpDecided(engine: engine, host: host, seen: seen, stallLeg: !outage, mode: mode) {
                    seen.landed = host.avPlayer.currentTime().seconds
                    seen.landedAt = .now
                    seen.landedItem = host.itemGeneration
                    seen.edgeAtLanding = engine.nativeVideoSession?.residentCeilingOutputSeconds()
                    seen.itemEdgeAtLanding = host.seekableEnd
                    // Fresh segments after the catch-up has been decided (it opens 0.5 s after the
                    // stall and waits up to four target durations while a backlog is cached), so
                    // any jump-induced re-arming would visibly trigger a second jump.
                    feed.release(upTo: bytes.count)
                } else if let landed = seen.landed, seen.settled == nil, host.renderedTime > landed + 1.5,
                          let before = seen.seekGenerationBefore {
                    seen.settled = host.avPlayer.currentTime().seconds
                    seen.settledAt = .now
                    seen.settledItem = host.itemGeneration
                    seen.jumps = engine.currentSeekGeneration &- before
                    seen.pendingAfter = engine.pendingLiveCatchUp != nil || engine.liveCatchUpAfterOutageSwap != nil
                }
            }
        }
        defer { clampReport.cancel(); stallReport.cancel(); timeReport.cancel(); seen.realTime?.cancel() }
        // Each leg waits for its own event and compares against the item that was playing then. An
        // item rebuilt during a slow start is no outage (seen in a full local run: the item changed
        // before anything played, and the test took that for the outage leg). The outage leg's source
        // is down until the release below, so its swap cannot come first and the watcher is the sign.
        let viaOutage = outage
        if outage {
            try await waitFor { host.renderedTime > 1 }
            try await waitFor { engine.liveOutageResumeWatcher != nil }
        } else {
            try await waitFor { seen.held != nil }
            #expect(engine.liveOutageResumeWatcher == nil)
        }
        let duration = try #require(engine.liveTargetDurationSeconds)
        if !outage, seen.landingBar == nil, let held = seen.held {
            seen.landingBar = held + (mode == .liveOnly ? duration : 1)
        }
        if outage {
            // The outage leg: the engine is watching for the source, which comes back now.
            seen.itemAtStall = host.itemGeneration
            seen.held = host.renderedTime
            seen.seekGenerationBefore = engine.currentSeekGeneration
            seen.landingBar = host.renderedTime + (mode == .liveOnly ? duration : 1)
            feed.release(upTo: stage2)
            seen.realTime = Self.deliverInRealTime(after: 28, bytes: bytes) { feed.release(upTo: $0) }
        }
        try await waitFor { seen.settled != nil }
        let held = try #require(seen.held)
        let landed = try #require(seen.landed)
        let landedItem = try #require(seen.landedItem)
        let edgeAtLanding = try #require(seen.edgeAtLanding)
        let itemEdgeAtLanding = try #require(seen.itemEdgeAtLanding)
        let settled = try #require(seen.settled)
        let sampleGap = try #require(seen.settledAt) - #require(seen.landedAt)
        let jumps = try #require(seen.jumps)
        let pendingAfter = try #require(seen.pendingAfter)
        let moves = seen.moves
        // Generations are allocated across all hosts, including other tests on this runner.
        let itemAtStall = try #require(seen.itemAtStall)
        #expect((landedItem != itemAtStall) == viaOutage)
        let target = edgeAtLanding - 3 * duration
        let expected = mode == .liveOnly ? target : held
        // A wrong outcome is a whole backlog away, so the side of the midpoint between the held place
        // and the target decides.
        let movedToLive = landed > (held + target) / 2
        let summary = Comment(rawValue:
            "custom outage=\(outage) viaOutage=\(viaOutage) mode=\(mode) held=\(String(format: "%.2f", held)) "
            + "edge=\(String(format: "%.2f", edgeAtLanding)) itemEdge=\(String(format: "%.2f", itemEdgeAtLanding)) "
            + "expected=\(String(format: "%.2f", expected)) landed=\(String(format: "%.2f", landed)) "
            + "settled=\(String(format: "%.2f", settled)) jumps=\(jumps) pendingAfter=\(pendingAfter)")
        #expect(movedToLive == (mode == .liveOnly), summary)
        #expect(landed < edgeAtLanding, summary)
        if !viaOutage {
            // On the stall path nothing but the catch-up seeks or swaps.
            #expect(seen.settledItem == landedItem, summary)
            #expect(jumps == (mode == .liveOnly ? 1 : 0), summary)
        }
        // On the outage path the item belongs to the AE#446 swap, which may also replay its
        // fallback seek to the held place ("replaying deferred pre-ready seek", seen in a
        // full-suite run) or reload a fresh item that stalls under load. Neither moves the
        // viewer, so there the catch-up is judged by its events and the landing alone.
        if mode == .liveOnly {
            let move = try #require(moves.first, summary)
            #expect(moves.count == 1, summary)
            // The source runs on in real time, so the target the seek took and the edge sampled
            // after it are seconds apart. What holds at any time: the move cleared the one target
            // duration a catch-up needs, and skipped no more than the playhead travelled. An outage
            // swap reports its target, and AVPlayer joins at a segment start up to one before it
            // (target 17.00, landed 16.00).
            #expect(move.skippedSeconds > duration, summary)
            #expect(move.skippedSeconds <= landed - held + (viaOutage ? duration : 0), summary)
            // The item's own edge can lead the target by the segment its playlist has listed since.
            #expect(move.behindLiveSeconds < duration, summary)
            #expect(move.cause == (viaOutage ? .outage : .stall), summary)
        } else {
            #expect(moves.isEmpty, summary)
        }
        #expect(!pendingAfter, summary)
        // A second catch-up is a seek or a second event, both counted above. This bound only says the
        // playhead did not go to the next target, a whole backlog on: it may advance as far as real time
        // did between the two samples, not a segment further. A fixed bound read a main actor that came
        // back 8 s late as a jump (CI, PR #1324: landed 9.61, settled 17.56, no seek, no event).
        #expect(Self.playheadLead(settled - landed, over: sampleGap) < duration,
                "no second catch-up jump after fresh segments arrive. \(summary)")
    }

    @Test("AE#1304: a bursting source's catch-up target sits behind the HOLD-BACK it is served")
    func targetUsesBurstHoldBack() async throws {
        let bytes = try LiveLoopbackFLVFixture.data()
        // Quiet once its connect backlog landed, so the first serve takes it as bursting.
        let feed = StagedFeed(bytes: bytes,
                              initialLimit: LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: 28))
        let engine = AetherEngine()
        defer { feed.close(); engine.stop() }
        var options = LoadOptions(isLive: true)
        options.suppressDisplayCriteria = true
        try await engine.load(source: .custom(feed, formatHint: "flv"), options: options)
        try await waitFor { engine.nativeVideoSession?.provider?.burstHoldbackSeconds != nil }
        let served = try #require(engine.nativeVideoSession?.provider?.burstHoldbackSeconds)
        let resident = try #require(engine.residentLiveRangeSessionSeconds())
        let target = try #require(engine.liveCatchUpTarget(after: resident.lowerBound))
        #expect(abs(target - (resident.upperBound - served)) < 0.001,
                "target=\(target) resident=\(resident) served=\(served)")
    }

    @Test("AE#1304: an outage swap that beat its backlog still catches up once the new item plays")
    func outageSwapBeforeBacklog() async throws {
        let bytes = try LiveLoopbackFLVFixture.data()
        let feed = StagedFeed(bytes: bytes,
                              initialLimit: LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: 11))
        let engine = AetherEngine()
        // The fixture goes quiet after its backlog on purpose; these legs pin the catch-up against a
        // 3 x TARGETDURATION holdback, not the deeper one a join serves a source it takes as bursting.
        engine.liveBurstJoinsForTesting = false
        defer { feed.close(); engine.stop() }
        var options = LoadOptions(isLive: true)
        options.suppressDisplayCriteria = true
        try await engine.load(source: .custom(feed, formatHint: "flv"), options: options)
        let host = try #require(engine.nativeHost)
        var moves: [LiveResumeClamp] = []
        let subscription = engine.liveResumeClamped.sink { moves.append($0) }
        defer { subscription.cancel() }
        try await waitFor { host.renderedTime > 1 }
        try await waitFor { engine.liveOutageResumeWatcher != nil }
        let held = host.renderedTime
        let item = host.itemGeneration
        let duration = try #require(engine.liveTargetDurationSeconds)
        // One segment only: the source is cutting again, and nothing past the held place clears
        // HOLD-BACK, so the swap carries the place it held. The field shape (12:00:20.325).
        feed.release(upTo: LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: 12.5))
        // The engine asks every 3 s whether the source cuts again, and an answer that a busy machine reads late
        // finds it silent once more. So another segment follows whenever the swap has not come, a whole 2 s GOP
        // each time, since less cuts nothing. Two at most: more would clear HOLD-BACK, and the swap would go live.
        var fed = 12.5
        while try await !waitFor(upTo: .seconds(8), { host.itemGeneration != item }) {
            guard fed < 16.5 else { continue }
            fed += 2
            feed.release(upTo: LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: fed))
        }
        // The mark turns into the pending catch-up once the fresh item plays.
        #expect(engine.liveCatchUpAfterOutageSwap != nil || engine.pendingLiveCatchUp?.cause == .outage)
        // The backlog lands after the swap, and the source runs on.
        feed.release(upTo: LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: 28))
        let realTime = Self.deliverInRealTime(after: 28, bytes: bytes) { feed.release(upTo: $0) }
        defer { realTime.cancel() }
        try await waitFor { moves.count == 1 }
        try await waitFor { host.timeControlStatus == .playing && !host.seekInFlight }
        let landed = host.renderedTime
        let summary = Comment(rawValue: "held=\(held) landed=\(landed) moves=\(moves)")
        #expect(moves.first?.cause == .outage, summary)
        #expect(try #require(moves.first, summary).skippedSeconds > duration, summary)
        #expect(landed > held + duration, summary)
        #expect(engine.liveCatchUpAfterOutageSwap == nil, summary)
    }

    @Test("AE#1304: HTTP live-FLV stall catches up once without double-jumping")
    func httpStallCatchesUpOnce() async throws {
        let bytes = try LiveLoopbackFLVFixture.data()
        let stage1 = LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: 5)
        let stage1Refresh = LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: 6.5)
        let stage2 = LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: 28)
        let origin = try #require(StagedHTTPFLVOrigin(bytes: bytes, initialLimit: stage1))
        let engine = AetherEngine()
        // The fixture goes quiet after its backlog on purpose; these legs pin the catch-up against a
        // 3 x TARGETDURATION holdback, not the deeper one a join serves a source it takes as bursting.
        engine.liveBurstJoinsForTesting = false
        defer { origin.stop(); engine.stop() }
        var options = LoadOptions(isLive: true)
        options.suppressDisplayCriteria = true
        try await engine.load(url: origin.url, options: options)
        let host = try #require(engine.nativeHost)
        let item = host.itemGeneration
        try await waitFor { host.renderedTime > 2.5 }
        origin.release(upTo: stage1Refresh)
        // Same race with the outage close as the custom-reader stall leg above, all three ways.
        try await waitFor {
            engine.liveOutageResumeWatcher != nil || host.itemGeneration != item
                || (engine.isBuffering && host.renderedTime > 5)
        }
        let outageSeen = engine.liveOutageResumeWatcher != nil || host.itemGeneration != item
        let held = host.renderedTime
        let seekGenBefore = engine.currentSeekGeneration
        let duration = try #require(engine.liveTargetDurationSeconds)
        origin.release(upTo: stage2)
        let realTime = Self.deliverInRealTime(after: 28, bytes: bytes) { origin.release(upTo: $0) }
        defer { realTime.cancel() }
        // On the stall leg the landing waits until the catch-up is decided, as in catchUpDecided.
        try await waitFor {
            host.timeControlStatus == .playing && !host.seekInFlight && host.renderedTime > held + duration
                && (outageSeen || host.itemGeneration != item || engine.pendingLiveCatchUp == nil
                    && (engine.currentSeekGeneration != seekGenBefore
                        || host.renderedTime - held > duration * LiveReloadPolicy.stallCatchUpHardLimitTargetDurations))
        }
        // The outage close runs on the engine's clock, so the swap can still come after the stall was seen:
        // on a loaded runner the backlog reached the window too late (AE#1325). The path is known here.
        let viaOutage = outageSeen || host.itemGeneration != item
        let landed = host.avPlayer.currentTime().seconds
        let landedAt = ContinuousClock.now
        let edgeAtLanding = try #require(engine.nativeVideoSession?.residentCeilingOutputSeconds())
        let itemEdgeAtLanding = host.seekableEnd
        let expected = edgeAtLanding - 3 * duration
        let movedToLive = landed > (held + expected) / 2
        origin.release(upTo: bytes.count)
        try await waitFor {
            host.timeControlStatus == .playing && !host.seekInFlight && host.renderedTime > landed + 1.5
        }
        let settled = host.avPlayer.currentTime().seconds
        let sampleGap = ContinuousClock.now - landedAt
        let jumps = engine.currentSeekGeneration - seekGenBefore
        let pendingAfter = engine.pendingLiveCatchUp != nil || engine.liveCatchUpAfterOutageSwap != nil
        let summary = Comment(rawValue:
            "http viaOutage=\(viaOutage) seenAtStall=\(outageSeen) held=\(String(format: "%.2f", held)) "
            + "edge=\(String(format: "%.2f", edgeAtLanding)) itemEdge=\(String(format: "%.2f", itemEdgeAtLanding)) "
            + "expected=\(String(format: "%.2f", expected)) landed=\(String(format: "%.2f", landed)) "
            + "settled=\(String(format: "%.2f", settled)) jumps=\(jumps) pendingAfter=\(pendingAfter)")
        #expect((host.itemGeneration != item) == viaOutage, summary)
        #expect(movedToLive, summary)
        #expect(landed < edgeAtLanding, summary)
        // The outage path may seek twice over (the AE#454 fallback, then a catch-up after a swap
        // that beat its backlog); the custom-reader test above says why the count is the stall's.
        if !viaOutage { #expect(jumps == 1, summary) }
        #expect(!pendingAfter, summary)
        // A second catch-up is a seek or a second event, both counted above. This bound only says the
        // playhead did not go to the next target, a whole backlog on. Measured against the real time
        // between the samples, since this test takes them from its own task, which a loaded machine
        // runs late (2 s in one full-suite run).
        #expect(Self.playheadLead(settled - landed, over: sampleGap) < duration,
                "no second catch-up jump after fresh segments arrive. \(summary)")
    }
}
