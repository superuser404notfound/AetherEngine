import Testing
import Foundation
import AetherLibavutil
@testable import AetherEngine

/// `startRecording(to:from:)`: a recording that starts behind the live edge (AE#1257).
@Suite("Live recording from the playhead", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct LiveRecordingFromPlayheadTests {

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID().uuidString).ts")
    }

    /// A loopback session whose session axis equals the source axis (both shifts 0), fed `seconds`
    /// of 25 fps video with a keyframe every 2 s.
    private func makeEngine(lookback: Double?, seconds: Double) throws
        -> (AetherEngine, AetherEngine.TestRecordingHost) {
        let engine = try AetherEngine()
        let host = AetherEngine.TestRecordingHost()
        engine._testSetLiveRoute(isLive: true, route: .loopback)
        engine._testRecordingHostOverride = host
        if let lookback {
            host.recordingTap.enableLookback(seconds: lookback, videoStreamIndex: 0,
                                             timeBases: [0: AVRational(num: 1, den: 90_000)])
        }
        for n in 0..<Int(seconds * 25) { LiveRecordingLookbackTapTests.tap(frame: n, into: host.recordingTap) }
        return (engine, host)
    }

    private func writer(of engine: AetherEngine) throws -> LiveRecordingWriter {
        try #require(engine.activeRecording)
    }

    @Test("a point behind the edge starts the file at the keyframe at or before it")
    func fromBehindEdgeStartsAtThatKeyframe() async throws {
        let (engine, host) = try makeEngine(lookback: 60, seconds: 50)
        defer { host.recordingTap.close() }
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try await engine.startRecording(to: url, from: 25.5)
        let writer = try writer(of: engine)
        LiveRecordingLookbackTapTests.waitForReplay(writer, seconds: 26)   // 24.0 ..< 50.0
        engine.publishRecordingProgress()
        guard case .recording(let progress) = engine.recordingState else {
            Issue.record("not recording: \(engine.recordingState)")
            return
        }
        #expect(progress.durationSeconds >= 26)
        await engine.stopRecording()
        #expect(try LiveRecordingReplayTests.videoDTS(in: url).count == 650)
    }

    @Test("a point the ring no longer holds throws with the earliest one it does")
    func fromBeforeRingThrowsWithEarliest() async throws {
        let (engine, host) = try makeEngine(lookback: 20, seconds: 50)
        defer { host.recordingTap.close() }
        host.recordingTap.lookbackRing?.waitPersisted()
        await #expect(throws: RecordingFailure.lookbackUnavailable(earliestSessionSeconds: 28)) {
            try await engine.startRecording(to: tempURL(), from: 10)
        }
        #expect(engine.recordingState == .idle)
    }

    @Test("without a lookback a point in the past throws with no earliest point")
    func lookbackOffThrowsNil() async throws {
        let (engine, _) = try makeEngine(lookback: nil, seconds: 10)
        await #expect(throws: RecordingFailure.lookbackUnavailable(earliestSessionSeconds: nil)) {
            try await engine.startRecording(to: tempURL(), from: 5)
        }
    }

    @Test("a point at the edge starts like a plain recording")
    func fromAtEdgeIsTodaysStart() async throws {
        let (engine, host) = try makeEngine(lookback: 60, seconds: 50)
        defer { host.recordingTap.close() }
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try await engine.startRecording(to: url, from: 49.96)
        #expect(try writer(of: engine).replayedMediaSeconds == 0)
        for n in 1250..<1300 { LiveRecordingLookbackTapTests.tap(frame: n, into: host.recordingTap) }
        await engine.stopRecording()
        #expect(try LiveRecordingReplayTests.videoDTS(in: url).count == 50)
    }

    @Test("the loopback mapping follows both shifts")
    func loopbackMappingFollowsShifts() throws {
        let engine = try AetherEngine()
        engine._testSetLiveRoute(isLive: true, route: .loopback)
        engine.playlistShiftSeconds = 100
        engine.liveDisplayShiftSeconds = 100
        #expect(engine.recordingSourceSeconds(forSession: 30) == 30)
        #expect(engine.recordingSessionSeconds(forSource: 30) == 30)
        engine.playlistShiftSeconds = 160
        #expect(engine.recordingSourceSeconds(forSession: 30) == 90)
        #expect(engine.recordingSessionSeconds(forSource: 90) == 30)
    }

    // Review finding 4: the ring holds the producer's newest axis, so the mapping must use the
    // producer's shift, not the one at the playhead, which lags behind a seam.
    @Test("the loopback mapping follows the producer's shift past a seam")
    func loopbackMappingUsesTheProducerShift() throws {
        let engine = try AetherEngine()
        engine._testSetLiveRoute(isLive: true, route: .loopback)
        engine.playlistShiftSeconds = 100
        engine.liveDisplayShiftSeconds = 100
        engine._testProducerShiftOverride = 160
        #expect(engine.recordingSourceSeconds(forSession: 30) == 90)
        #expect(engine.recordingSessionSeconds(forSource: 90) == 30)
    }

    @Test("the software mapping follows a short jump the lookback keeps")
    func softwareMappingFollowsAShortJump() throws {
        let engine = try AetherEngine()
        engine._testSetLiveRoute(isLive: true, route: .software)
        let host = SoftwarePlaybackHost()
        engine.softwareHost = host
        host.recordingFoldAxis.note(offset: 0, rawSeconds: 0)
        host.recordingFoldAxis.note(offset: 7, rawSeconds: 27)
        #expect(engine.recordingSourceSeconds(forSession: 10) == 10)
        #expect(engine.recordingSourceSeconds(forSession: 25) == 32)
    }
}
