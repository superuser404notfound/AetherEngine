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
        #expect(LiveResumeClamp(skippedSeconds: 1, behindLiveSeconds: 0).cause == .pause)
    }

    @Test("AE#1304: a late publish still catches up, an item with an old playlist waits")
    func step() {
        func step(_ played: Double, _ lead: Double?, _ cause: LiveResumeClamp.Cause = .stall) -> LiveReloadPolicy.CatchUpStep {
            LiveReloadPolicy.catchUpStep(played: played, reachableLead: lead, targetDuration: 3, cause: cause)
        }
        #expect(step(0.4, 13) == .wait)
        #expect(step(0.5, 13) == .seek)
        // The first publish came 4.09 s after the stall on a busy CI runner, with 13 s of backlog there.
        #expect(step(4.09, 13) == .seek)
        // The item still ended where the swap loaded it, 0.5 s ahead, and the one catch-up went there.
        #expect(step(0.5, 0.5, .outage) == .wait)
        #expect(step(4, 0.5, .outage) == .wait)
        #expect(step(4, 9, .outage) == .seek)
        // A quiet source: nothing to catch up to, so the pending one ends with its window.
        #expect(step(3, nil) == .wait)
        #expect(step(3.1, nil) == .retire)
        #expect(step(6, nil, .outage) == .wait)
        #expect(step(6.1, nil, .outage) == .retire)
    }

    @Test("AE#1304: a pause and a new session discard a pending recovery")
    func cancelRecovery() throws {
        let engine = try AetherEngine()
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
        let engine = try AetherEngine()
        defer { feed.close(); engine.stop() }
        var options = LoadOptions(isLive: true, dvrWindowSeconds: mode == .dvr ? 120 : nil)
        if mode == .optOut { options.rejoinsLiveEdgeAfterStall = false }
        options.suppressDisplayCriteria = true
        try await engine.load(source: .custom(feed, formatHint: "flv"), options: options)
        let host = try #require(engine.nativeHost)
        var moves: [LiveResumeClamp] = []
        let subscription = engine.liveResumeClamped.sink { moves.append($0) }
        defer { subscription.cancel() }
        let item = host.itemGeneration
        if !outage {
            // Refresh the source finalize clock once playback is rolling so slow startup cannot
            // trip the outage ENDLIST threshold (4.5 s) before the ordinary buffering stall.
            try await waitFor { host.renderedTime > 2.5 }
            feed.release(upTo: stage1Refresh)
        } else {
            try await waitFor { host.renderedTime > 1 }
        }
        // A slow playlist refresh can briefly stall at the first gate (3.99 s on CI).
        // Drain the segment released above before handing the producer its backlog.
        // The stall leg races the outage close: the producer calls the source late after
        // 1.5 x TARGETDURATION (4.5 s) of silence, and a green run reaches the stall 3.40 s after
        // the last cut. A slow start spends that margin and the window closes instead, so
        // waiting for the stall alone hung until the time limit. Either path must keep the
        // contract below, so the test follows the one the engine took.
        // The close can also come before the refresh lands, when a slow start leaves the source
        // quiet that long. The window then runs out with the refresh 3.9 s old, the source counts
        // as back, and the item is swapped at once with no watcher (seen in a full-suite run).
        // The place the viewer had, so read off the item they watched: an item swapped in since reads
        // 0 until it renders, and the landing below was then sampled before the catch-up had run.
        var held = host.renderedTime
        try await waitFor {
            if host.itemGeneration == item { held = host.renderedTime }
            return engine.liveOutageResumeWatcher != nil || host.itemGeneration != item
                || (!outage && engine.isBuffering && host.renderedTime > 5)
        }
        let viaOutage = engine.liveOutageResumeWatcher != nil || host.itemGeneration != item
        let seekGenBefore = engine.currentSeekGeneration
        let duration = try #require(engine.liveTargetDurationSeconds)
        feed.release(upTo: stage2)
        let realTime = Self.deliverInRealTime(after: 28, bytes: bytes) { feed.release(upTo: $0) }
        defer { realTime.cancel() }
        // Wait for recovery to land and playback to roll. Progress alone does not say the catch-up ran:
        // plain playback covers the same distance before a starved publish gets to it.
        let advance = mode == .liveOnly ? duration : 1
        try await waitFor {
            (mode != .liveOnly || !moves.isEmpty)
                && host.timeControlStatus == .playing && !host.seekInFlight && host.renderedTime > held + advance
        }
        let landed = host.avPlayer.currentTime().seconds
        // Generations are allocated across all hosts, including other tests on this runner.
        let landedItem = host.itemGeneration
        #expect((landedItem != item) == viaOutage)
        let edgeAtLanding = try #require(engine.nativeVideoSession?.residentCeilingOutputSeconds())
        let itemEdgeAtLanding = host.seekableEnd
        let target = edgeAtLanding - 3 * duration
        let expected = mode == .liveOnly ? target : held
        // Sampled once the wait above sees the playhead past its bar, which a loaded machine reaches
        // late (2.76 s past the held place in one full-suite run). A wrong outcome is a whole backlog
        // away, so the side of the midpoint between the held place and the target decides.
        let movedToLive = landed > (held + target) / 2
        // Release fresh segments after landing and roll past the catch-up window (0.5 s..duration)
        // so any jump-induced re-arming would visibly trigger a second jump.
        feed.release(upTo: bytes.count)
        try await waitFor {
            host.timeControlStatus == .playing && !host.seekInFlight && host.renderedTime > landed + 1.5
        }
        let settled = host.avPlayer.currentTime().seconds
        let jumps = engine.currentSeekGeneration - seekGenBefore
        let pendingAfter = engine.pendingLiveCatchUp != nil || engine.liveCatchUpAfterOutageSwap != nil
        let summary = Comment(rawValue:
            "custom outage=\(outage) viaOutage=\(viaOutage) mode=\(mode) held=\(String(format: "%.2f", held)) "
            + "edge=\(String(format: "%.2f", edgeAtLanding)) itemEdge=\(String(format: "%.2f", itemEdgeAtLanding)) "
            + "expected=\(String(format: "%.2f", expected)) landed=\(String(format: "%.2f", landed)) "
            + "settled=\(String(format: "%.2f", settled)) jumps=\(jumps) pendingAfter=\(pendingAfter)")
        #expect(movedToLive == (mode == .liveOnly), summary)
        #expect(landed < edgeAtLanding, summary)
        if !viaOutage {
            // On the stall path nothing but the catch-up seeks or swaps.
            #expect(host.itemGeneration == landedItem, summary)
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
        // playhead did not go to the next target, a whole backlog on, whatever a loaded machine costs
        // the sample (2 s late in one full-suite run).
        #expect(settled - landed < 1.5 + 2 * duration, "no second catch-up jump after fresh segments arrive. \(summary)")
    }

    @Test("AE#1304: an outage swap that beat its backlog still catches up once the new item plays")
    func outageSwapBeforeBacklog() async throws {
        let bytes = try LiveLoopbackFLVFixture.data()
        let feed = StagedFeed(bytes: bytes,
                              initialLimit: LiveLoopbackFLVFixture.byteOffset(in: bytes, atSeconds: 11))
        let engine = try AetherEngine()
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
        try await waitFor { host.itemGeneration != item }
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
        let engine = try AetherEngine()
        defer { origin.stop(); engine.stop() }
        var options = LoadOptions(isLive: true)
        options.suppressDisplayCriteria = true
        try await engine.load(url: origin.url, options: options)
        let host = try #require(engine.nativeHost)
        var moves: [LiveResumeClamp] = []
        let subscription = engine.liveResumeClamped.sink { moves.append($0) }
        defer { subscription.cancel() }
        let item = host.itemGeneration
        try await waitFor { host.renderedTime > 2.5 }
        origin.release(upTo: stage1Refresh)
        // Same race with the outage close as the custom-reader stall leg above, all three ways.
        // The place the viewer had, so read off the item they watched: an item swapped in since reads
        // 0 until it renders, and the landing below was then sampled before the catch-up had run.
        var held = host.renderedTime
        try await waitFor {
            if host.itemGeneration == item { held = host.renderedTime }
            return engine.liveOutageResumeWatcher != nil || host.itemGeneration != item
                || (engine.isBuffering && host.renderedTime > 5)
        }
        let viaOutage = engine.liveOutageResumeWatcher != nil || host.itemGeneration != item
        let seekGenBefore = engine.currentSeekGeneration
        let duration = try #require(engine.liveTargetDurationSeconds)
        origin.release(upTo: stage2)
        let realTime = Self.deliverInRealTime(after: 28, bytes: bytes) { origin.release(upTo: $0) }
        defer { realTime.cancel() }
        try await waitFor {
            !moves.isEmpty && host.timeControlStatus == .playing && !host.seekInFlight
                && host.renderedTime > held + duration
        }
        let landed = host.avPlayer.currentTime().seconds
        let edgeAtLanding = try #require(engine.nativeVideoSession?.residentCeilingOutputSeconds())
        let itemEdgeAtLanding = host.seekableEnd
        let expected = edgeAtLanding - 3 * duration
        let movedToLive = landed > (held + expected) / 2
        origin.release(upTo: bytes.count)
        try await waitFor {
            host.timeControlStatus == .playing && !host.seekInFlight && host.renderedTime > landed + 1.5
        }
        let settled = host.avPlayer.currentTime().seconds
        let jumps = engine.currentSeekGeneration - seekGenBefore
        let pendingAfter = engine.pendingLiveCatchUp != nil || engine.liveCatchUpAfterOutageSwap != nil
        let summary = Comment(rawValue:
            "http viaOutage=\(viaOutage) held=\(String(format: "%.2f", held)) "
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
        // playhead did not go to the next target, a whole backlog on, whatever a loaded machine costs
        // the sample (2 s late in one full-suite run).
        #expect(settled - landed < 1.5 + 2 * duration, "no second catch-up jump after fresh segments arrive. \(summary)")
    }
}
