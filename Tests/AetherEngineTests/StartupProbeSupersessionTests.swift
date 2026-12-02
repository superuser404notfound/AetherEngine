import Foundation
import Testing
@testable import AetherEngine

/// Regression coverage for early supersession of the overlapped startup probe.
/// When `probe.open(...)` finishes while `awaitAudioSessionCategoryConfigured()` is still suspended,
/// `probeTask` drops its reference to `probe`, leaving the open `Demuxer` owned solely on `MainActor`.
/// Superseding the load before `checkLoadCurrent(gen)` must detach `probe.close()` after `probeTask`
/// finishes unwinding instead of letting `Demuxer.deinit` close synchronously on the main thread.
@Suite("Early supersession closes the startup probe off the main thread", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct StartupProbeSupersessionTests {

    @MainActor
    private final class AsyncGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var isWaiting = false

        func wait() async {
            if released { return }
            isWaiting = true
            await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }

        func release() {
            released = true
            let pending = continuation
            continuation = nil
            pending?.resume()
        }
    }

    private final class ProbeCloseRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _probeTaskCompleted = false
        private var _closeCount = 0
        private var _closedOnMainThread: Bool? = nil
        private var _readExitedBeforeClose = false

        var probeTaskCompleted: Bool { lock.withLock { _probeTaskCompleted } }
        var closeCount: Int { lock.withLock { _closeCount } }
        var closedOnMainThread: Bool? { lock.withLock { _closedOnMainThread } }
        var readExitedBeforeClose: Bool { lock.withLock { _readExitedBeforeClose } }

        func noteProbeTaskCompleted() {
            lock.withLock { _probeTaskCompleted = true }
        }

        func noteProbeClosed(readExited: Bool = false) {
            let onMain = Thread.isMainThread
            lock.withLock {
                _closeCount += 1
                _closedOnMainThread = onMain
                _readExitedBeforeClose = readExited
            }
        }
    }

    /// Parks `read()` until `testRelease()` is called so the test can verify that `probe.close()`
    /// waits for `probeTask` to unwind off-main without blocking `MainActor`.
    private final class HeldOpenReader: IOReader, @unchecked Sendable {
        private let condition = NSCondition()
        private var arrivals = 0
        private var released = false
        private var exited = false

        var entered: Bool { condition.withLock { arrivals > 0 } }
        var hasExitedRead: Bool { condition.withLock { exited } }

        func testRelease() {
            condition.withLock {
                released = true
                condition.broadcast()
            }
        }

        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            condition.lock()
            defer {
                exited = true
                condition.unlock()
            }
            arrivals += 1
            let deadline = Date().addingTimeInterval(60)
            while !released, condition.wait(until: deadline) {}
            return -1
        }

        func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
        func close() {}
        func cancel() {}
        func makeIndependentReader() -> IOReader? { nil }
        var discImageProbeEnabled: Bool { false }
    }

    @Test("Stopping after probe.open finishes during audio session setup closes the probe off-main")
    func stoppedAfterProbeOpensClosesOffMain() async throws {
        let fixture = try ProbeTestFixtures.hdr10Plus()
        let engine = try AetherEngine()
        let gate = AsyncGate()
        let recorder = ProbeCloseRecorder()
        defer {
            gate.release()
            engine.audioSessionCategoryWaitForTesting = nil
            engine.probeTaskCompletedForTesting = nil
            engine.earlySupersededProbeCloseObserverForTesting = nil
            engine.stop()
        }

        engine.audioSessionCategoryWaitForTesting = { await gate.wait() }
        engine.probeTaskCompletedForTesting = { recorder.noteProbeTaskCompleted() }
        engine.earlySupersededProbeCloseObserverForTesting = { recorder.noteProbeClosed() }

        let loadTask = Task { @MainActor in
            _ = try await engine.load(source: .custom(DataIOReader(data: fixture), formatHint: "mp4"))
        }

        // Wait until the load is suspended on audio-session setup and probeTask has already returned.
        try await waitFor { gate.isWaiting && recorder.probeTaskCompleted }
        weak let weakProbe = engine.inFlightProbeDemuxer
        #expect(weakProbe != nil)
        #expect((weakProbe?.videoStreamIndex ?? -1) >= 0)

        engine.stop()
        gate.release()

        await #expect(throws: CancellationError.self) { try await loadTask.value }
        try await waitFor { recorder.closeCount == 1 && weakProbe == nil }

        #expect(recorder.closedOnMainThread == false)
        #expect(engine.inFlightProbeDemuxer == nil)
        #expect(engine.state == .idle)
        #expect(engine.errorInfo == nil)
    }

    @Test("Superseding with a second load after probe.open finishes closes the stale probe off-main")
    func supersededBySecondLoadAfterProbeOpensClosesOffMain() async throws {
        let fixture = try ProbeTestFixtures.hdr10Plus()
        let engine = try AetherEngine()
        let gate = AsyncGate()
        let recorder = ProbeCloseRecorder()
        defer {
            gate.release()
            engine.audioSessionCategoryWaitForTesting = nil
            engine.probeTaskCompletedForTesting = nil
            engine.earlySupersededProbeCloseObserverForTesting = nil
            engine.stop()
        }

        engine.audioSessionCategoryWaitForTesting = { await gate.wait() }
        engine.probeTaskCompletedForTesting = { recorder.noteProbeTaskCompleted() }
        engine.earlySupersededProbeCloseObserverForTesting = { recorder.noteProbeClosed() }

        let firstLoad = Task { @MainActor in
            _ = try await engine.load(source: .custom(DataIOReader(data: fixture), formatHint: "mp4"))
        }

        try await waitFor { gate.isWaiting && recorder.probeTaskCompleted }
        weak let weakProbe = engine.inFlightProbeDemuxer
        #expect(weakProbe != nil)
        #expect((weakProbe?.videoStreamIndex ?? -1) >= 0)

        // Let the superseding load run normally while the first load stays parked on category setup.
        engine.audioSessionCategoryWaitForTesting = nil
        engine.probeTaskCompletedForTesting = nil
        let secondProbe = try await engine.load(source: .custom(DataIOReader(data: fixture), formatHint: "mp4"))
        #expect(secondProbe != nil)

        gate.release()

        await #expect(throws: CancellationError.self) { try await firstLoad.value }
        try await waitFor { recorder.closeCount == 1 && weakProbe == nil }

        #expect(recorder.closedOnMainThread == false)
        #expect(engine.loadedURL != nil)
        #expect(engine.state != .idle)
        #expect(engine.errorInfo == nil)
    }

    @Test("Early supersession while probe.open is still blocked awaits probeTask before closing off-main")
    func supersededWhileProbeBlockedWaitsForProbeTaskBeforeClosingOffMain() async throws {
        let engine = try AetherEngine()
        let gate = AsyncGate()
        let reader = HeldOpenReader()
        let recorder = ProbeCloseRecorder()
        defer {
            reader.testRelease()
            gate.release()
            engine.audioSessionCategoryWaitForTesting = nil
            engine.earlySupersededProbeCloseObserverForTesting = nil
            engine.stop()
        }

        engine.audioSessionCategoryWaitForTesting = { await gate.wait() }
        engine.earlySupersededProbeCloseObserverForTesting = {
            recorder.noteProbeClosed(readExited: reader.hasExitedRead)
        }

        let loadTask = Task { @MainActor in
            _ = try await engine.load(source: .custom(reader, formatHint: "mpegts"))
        }

        try await waitFor { gate.isWaiting && reader.entered }
        weak let weakProbe = engine.inFlightProbeDemuxer
        #expect(weakProbe != nil)

        engine.stop()
        gate.release()

        // MainActor unwinds immediately with CancellationError while the detached close awaits probeTask.
        await #expect(throws: CancellationError.self) { try await loadTask.value }
        #expect(recorder.closeCount == 0)

        reader.testRelease()
        try await waitFor { recorder.closeCount == 1 && weakProbe == nil }

        #expect(recorder.closedOnMainThread == false)
        #expect(recorder.readExitedBeforeClose)
        #expect(engine.inFlightProbeDemuxer == nil)
        #expect(engine.state == .idle)
        #expect(engine.errorInfo == nil)
    }

    @Test("Post-category channel-zap supersession during avformat_find_stream_info closes Demuxer off MainActor")
    func postCategorySupersessionDuringFindStreamInfoClosesProbeOffMainActor() async throws {
        // Simulates load #2+ (category already configured, so awaitAudioSessionCategoryConfigured does not suspend):
        // first read delivers PAT/PMT + initial TS packets so avformat_open_input succeeds immediately under formatHint "mpegts",
        // and second read parks inside avformat_find_stream_info until cancelled/closed.
        final class StreamInfoParkingTSReader: IOReader, @unchecked Sendable {
            private let head = TinyTransportStreamFixture.data.prefix(3 * 188)
            private let condition = NSCondition()
            private var servedHead = false
            private var parkedInStreamInfo = false
            private var closed = false

            var isParkedInStreamInfo: Bool { condition.withLock { parkedInStreamInfo } }

            func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
                guard let buffer, size > 0 else { return -1 }
                condition.lock()
                if !servedHead {
                    servedHead = true
                    let count = min(Int(size), head.count)
                    head.copyBytes(to: buffer, count: count)
                    condition.unlock()
                    return Int32(count)
                }
                parkedInStreamInfo = true
                condition.broadcast()
                let deadline = Date().addingTimeInterval(30)
                while !closed, condition.wait(until: deadline) {}
                condition.unlock()
                return -1
            }

            func seek(offset: Int64, whence: Int32) -> Int64 { -1 }

            func cancel() {
                condition.withLock {
                    closed = true
                    condition.broadcast()
                }
            }

            func close() { cancel() }
            var discImageProbeEnabled: Bool { false }
        }

        final class TeardownThreadBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _threads: [Bool] = []
            func record(onMain: Bool) { lock.withLock { _threads.append(onMain) } }
            var threads: [Bool] { lock.withLock { _threads } }
        }

        let engine = try AetherEngine()
        defer {
            engine.probeCreatedForTesting = nil
            engine.stop()
        }
        // Settle categoryConfigured so load #2 runs awaitAudioSessionCategoryConfigured() without suspending.
        let warmupFixture = try ProbeTestFixtures.hdr10Plus()
        _ = try await engine.load(source: .custom(DataIOReader(data: warmupFixture), formatHint: "mp4"))
        engine.stop()

        let teardownBox = TeardownThreadBox()
        engine.probeCreatedForTesting = { probe in
            probe.onResourceTeardownForTesting = { onMain in
                teardownBox.record(onMain: onMain)
            }
        }

        let reader = StreamInfoParkingTSReader()
        defer { reader.cancel() }

        var liveOpts = LoadOptions()
        liveOpts.isLive = true
        liveOpts.autoplay = false
        let zapTask = Task { @MainActor in
            _ = try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: liveOpts)
        }

        try await waitFor { reader.isParkedInStreamInfo }
        weak let weakProbe = engine.inFlightProbeDemuxer
        #expect(weakProbe != nil)

        // Supersede while probeTask is parked inside probeStreams (avformat_find_stream_info).
        engine.stop()
        reader.cancel()

        await #expect(throws: CancellationError.self) { try await zapTask.value }
        try await waitFor { !teardownBox.threads.isEmpty && weakProbe == nil }
        #expect(teardownBox.threads == [false],
                "Demuxer resource teardown ran on MainActor during post-category channel-zap supersession: \(teardownBox.threads)")
    }

    @Test("Native audio-only dispatch and pre-host loadSoftware/loadAudio supersession close preopened Demuxer off MainActor")
    func nativeAudioOnlyLoadClosesPreopenedProbeOffMainActor() async throws {
        final class TeardownThreadBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _threads: [Bool] = []
            func reset() { lock.withLock { _threads.removeAll() } }
            func record(onMain: Bool) { lock.withLock { _threads.append(onMain) } }
            var threads: [Bool] { lock.withLock { _threads } }
        }

        let tsData = try LongGOPTransportStreamFixture.data()
        let tinyM4ABase64 = [
            "AAAAHGZ0eXBNNEEgAAACAE00QSBpc29taXNvMgAAAAhmcmVlAAAAQ21kYXTcAExhdmM2My4xLjEwMgAC",
            "MEAOARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwAAAyZtb292AAAAbG12aGQA",
            "AAAAAAAAAAAAAAAAALuAAAAlgAABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAA",
            "AAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAACUXRyYWsAAABcdGtoZAAAAAMA",
            "AAAAAAAAAAAAAAEAAAAAAAAlgAAAAAAAAAAAAAAAAQEAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAA",
            "AAAAAAAAAEAAAAAAAAAAAAAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAJYAAAAQAAAEAAAAAAclt",
            "ZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAALuAAAApgFXEAAAAAAAtaGRscgAAAAAAAAAAc291bgAAAAAA",
            "AAAAAAAAAFNvdW5kSGFuZGxlcgAAAAF0bWluZgAAABBzbWhkAAAAAAAAAAAAAAAkZGluZgAAABxkcmVm",
            "AAAAAAAAAAEAAAAMdXJsIAAAAAEAAAE4c3RibAAAAGpzdHNkAAAAAAAAAAEAAABabXA0YQAAAAAAAAAB",
            "AAAAAAAAAAAAAQAQAAAAALuAAAAAAAA2ZXNkcwAAAAADgICAJQABAASAgIAXQBUAAAAAAH0AAAAIVAWA",
            "gIAFEYhW5QAGgICAAQIAAAAgc3R0cwAAAAAAAAACAAAACgAABAAAAAABAAABgAAAABxzdHNjAAAAAAAA",
            "AAEAAAABAAAACwAAAAEAAABAc3RzegAAAAAAAAAAAAAACwAAABMAAAAEAAAABAAAAAQAAAAEAAAABAAA",
            "AAQAAAAEAAAABAAAAAQAAAAEAAAAFHN0Y28AAAAAAAAAAQAAACwAAAAac2dwZAEAAAByb2xsAAAAAgAA",
            "AAH//wAAABxzYmdwAAAAAHJvbGwAAAABAAAACwAAAAEAAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxy",
            "AAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2",
            "ZjYzLjEuMTAy",
        ].joined()
        let m4aData = try #require(Data(base64Encoded: tinyM4ABase64))
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/song.m4a", m4aData, contentType: "audio/mp4")

        let teardownBox = TeardownThreadBox()
        let engine = try AetherEngine()
        defer {
            engine.probeCreatedForTesting = nil
            engine.beforeSoftwareHostBuildForTesting = nil
            engine.beforeAudioHostBuildForTesting = nil
            engine.stop()
        }
        engine.probeCreatedForTesting = { probe in
            probe.onResourceTeardownForTesting = { onMain in
                teardownBox.record(onMain: onMain)
            }
        }

        // 1. URL audioOnly load taking the AVPlayer (useNativeAudio == true) branch at AetherEngine.swift:5899.
        let songURL = try #require(URL(string: "\(origin.baseURL)/song.m4a"))
        var nativeAudioOpts = LoadOptions()
        nativeAudioOpts.audioOnly = true
        nativeAudioOpts.autoplay = false
        _ = try await engine.load(url: songURL, options: nativeAudioOpts)
        #expect(engine.playbackBackend == .audio)
        #expect(engine.activeAudioDecoder == "AVPlayer")
        try await waitFor { !teardownBox.threads.isEmpty }
        #expect(teardownBox.threads == [false],
                "useNativeAudio closed preopened probe Demuxer on MainActor: \(teardownBox.threads)")
        engine.stop()

        // 2. Pre-host supersession inside loadSoftware while owning preopenedDemuxer.
        teardownBox.reset()
        let swGate = AsyncGate()
        defer { swGate.release() }
        engine.beforeSoftwareHostBuildForTesting = { await swGate.wait() }
        var swOpts = LoadOptions()
        swOpts.preferredDecodePath = .software
        swOpts.autoplay = false
        let swLoadTask = Task { @MainActor in
            _ = try await engine.load(source: .custom(DataIOReader(data: tsData), formatHint: "mpegts"), options: swOpts)
        }
        try await waitFor { swGate.isWaiting }
        engine.stop()
        swGate.release()
        await #expect(throws: CancellationError.self) { try await swLoadTask.value }
        try await waitFor { !teardownBox.threads.isEmpty }
        #expect(teardownBox.threads == [false],
                "loadSoftware pre-host supersession closed preopenedDemuxer on MainActor: \(teardownBox.threads)")
        engine.beforeSoftwareHostBuildForTesting = nil

        // 3. Pre-host supersession inside loadAudio (custom audioOnly FFmpeg path) while owning preopenedDemuxer.
        teardownBox.reset()
        let audioGate = AsyncGate()
        defer { audioGate.release() }
        engine.beforeAudioHostBuildForTesting = { await audioGate.wait() }
        var swAudioOpts = LoadOptions()
        swAudioOpts.audioOnly = true
        swAudioOpts.preferredDecodePath = .software
        swAudioOpts.autoplay = false
        let audioLoadTask = Task { @MainActor in
            _ = try await engine.load(source: .custom(DataIOReader(data: tsData), formatHint: "mpegts"), options: swAudioOpts)
        }
        try await waitFor { audioGate.isWaiting }
        engine.stop()
        audioGate.release()
        await #expect(throws: CancellationError.self) { try await audioLoadTask.value }
        try await waitFor { !teardownBox.threads.isEmpty }
        #expect(teardownBox.threads == [false],
                "loadAudio pre-host supersession closed preopenedDemuxer on MainActor: \(teardownBox.threads)")
        engine.beforeAudioHostBuildForTesting = nil

        // 4. Post-handoff failure inside SoftwarePlaybackHost.load (noVideoStream on audio-only M4A handed
        // directly to loadSoftware) detaches Demuxer close off MainActor and clears softwareHost.
        teardownBox.reset()
        let audioOnlyProbe = Demuxer()
        audioOnlyProbe.onResourceTeardownForTesting = { onMain in
            teardownBox.record(onMain: onMain)
        }
        try audioOnlyProbe.open(reader: DataIOReader(data: m4aData), formatHint: "mp4")
        await #expect(throws: (any Error).self) {
            try await engine.loadSoftware(
                url: URL(string: "aether-custom://source")!,
                startPosition: nil,
                audioSourceStreamIndex: nil,
                preopenedDemuxer: audioOnlyProbe,
                requiresDeinterlaceWarmup: false,
                autostarts: false,
                generation: engine.loadGeneration
            )
        }
        try await waitFor { !teardownBox.threads.isEmpty }
        #expect(teardownBox.threads == [false],
                "failed SoftwarePlaybackHost.load leaked or closed Demuxer on MainActor: \(teardownBox.threads)")
        #expect(engine.softwareHost == nil)
    }
}
