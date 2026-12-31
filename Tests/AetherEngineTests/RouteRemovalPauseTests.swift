import Foundation
import Testing
#if os(iOS) || os(tvOS)
import AVFoundation
#endif
@testable import AetherEngine

/// F3: a renderer path pauses when the route it was playing to is removed, as AVPlayer does. The
/// notification exists on iOS and tvOS only; the tests drive the decision and the reaction directly.
@Suite("F3: pause on audio route removal")
@MainActor
struct RouteRemovalPauseTests {

    private func engine(software: Bool = true, state: PlaybackState = .playing) throws -> AetherEngine {
        let engine = try AetherEngine()
        if software { engine.softwareHost = SoftwarePlaybackHost(videoGravity: .resizeAspect) }
        engine.state = state
        return engine
    }

    @Test("decision: only old-device-unavailable of a removable output pauses")
    func decision() {
        let removed = AetherEngine.routeChangeReasonOldDeviceUnavailableRaw
        for port in ["Headphones", "BluetoothA2DPOutput", "BluetoothLE", "BluetoothHFP", "AirPlay", "USBAudio"] {
            #expect(AetherEngine.routeRemovalShouldPause(reasonRaw: removed, previousOutputPortTypes: [port]), "\(port)")
        }
        #expect(!AetherEngine.routeRemovalShouldPause(reasonRaw: removed, previousOutputPortTypes: ["Speaker"]))
        #expect(!AetherEngine.routeRemovalShouldPause(reasonRaw: removed, previousOutputPortTypes: ["Receiver"]))
        #expect(!AetherEngine.routeRemovalShouldPause(reasonRaw: removed, previousOutputPortTypes: []))
        let headphones = ["Headphones"]
        #expect(!AetherEngine.routeRemovalShouldPause(reasonRaw: 1, previousOutputPortTypes: headphones))   // newDeviceAvailable
        #expect(!AetherEngine.routeRemovalShouldPause(reasonRaw: 3, previousOutputPortTypes: headphones))   // categoryChange
        #expect(!AetherEngine.routeRemovalShouldPause(reasonRaw: nil, previousOutputPortTypes: headphones))
    }

    @Test("an HDMI route going away does not pause: an ARC / eARC receiver toggling on an Apple TV is not a removal")
    func hdmiDoesNotPause() {
        let removed = AetherEngine.routeChangeReasonOldDeviceUnavailableRaw
        #expect(!AetherEngine.routeRemovalShouldPause(reasonRaw: removed, previousOutputPortTypes: ["HDMIOutput"]))
        #expect(!AetherEngine.routeRemovalShouldPause(reasonRaw: removed, previousOutputPortTypes: ["HDMIOutput", "LineOut"]))
    }

    #if os(iOS) || os(tvOS)
    @Test("the spelled-out port types are the session's own")
    func portTypesMatchTheSession() {
        let ports: [AVAudioSession.Port] = [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .airPlay, .usbAudio]
        #expect(Set(ports.map(\.rawValue)) == AetherEngine.routeRemovalPausingPortTypes)
        #expect(!AetherEngine.routeRemovalPausingPortTypes.contains(AVAudioSession.Port.HDMI.rawValue))
    }
    #endif

    @Test("a playing software session pauses")
    func pausesWhilePlaying() throws {
        let engine = try engine()
        defer { engine.stop() }
        engine.noteOutputRouteRemoved()
        #expect(engine.state == .paused)
    }

    @Test("a paused session stays paused and a loading one is left alone")
    func otherStatesUntouched() throws {
        for state in [PlaybackState.paused, .loading, .idle] {
            let engine = try engine(state: state)
            engine.isBuffering = true
            engine.noteOutputRouteRemoved()
            #expect(engine.isBuffering, "pause() must not have run")
            #expect(engine.state == state)
            engine.stop()
        }
    }

    @Test("the native path is left to AVPlayer")
    func nativeUntouched() throws {
        let engine = try engine(software: false)
        defer { engine.stop() }
        engine.noteOutputRouteRemoved()
        #expect(engine.state == .playing)
    }

    /// Review R-P5-2: AirPods taken out during a call left the interruption armed, so ENDED with
    /// `shouldResume` restarted the film on the phone speaker. AVPlayer's own pause on the removal does
    /// not reach `pause()`, so the native path disarmed nothing.
    @Test("a route removal disarms the interruption resume on every path and in every state (review R-P5-2)",
          arguments: [false, true], [PlaybackState.playing, .paused, .loading, .seeking, .idle])
    func removalDisarmsInterruptionResume(software: Bool, state: PlaybackState) throws {
        let engine = try engine(software: software, state: state)
        defer { engine.stop() }
        engine.resumeAfterInterruption = true
        engine.playDeferredByInterruption = true
        engine.noteOutputRouteRemoved()
        #expect(!engine.resumeAfterInterruption)
        #expect(!engine.playDeferredByInterruption)
    }

    @Test("a route removal during a seek still pauses")
    func pausesDuringSeek() throws {
        let engine = try engine(state: .seeking)
        defer { engine.stop() }
        engine.isBuffering = true
        engine.noteOutputRouteRemoved()
        #expect(!engine.isBuffering, "pause() ran: it clears the buffering flag")
    }

    // MARK: An Apple TV whose HDMI output drops for a moment

    /// Measured on an Apple TV 4K: the route went empty, BEGAN came 1 ms later, HDMI was back after
    /// 0.93 s, and no ENDED followed. The clock stood still until the host opened the channel again.
    private func afterHDMILoss(software: Bool = true, state: PlaybackState = .playing) async throws -> AetherEngine {
        let engine = try engine(software: software, state: state)
        await engine.noteHDMIOutput(.lost)
        engine.resumeAfterInterruption = state == .playing
        engine.noteAudioInterruptionBegan()
        return engine
    }

    private static let removed = AetherEngine.routeChangeReasonOldDeviceUnavailableRaw

    @Test("decision: HDMI is lost with the route it was in")
    func hdmiLossDecision() {
        #expect(AetherEngine.isHDMIOutputLoss(reasonRaw: Self.removed, previousOutputPortTypes: ["HDMIOutput"]))
        #expect(!AetherEngine.isHDMIOutputLoss(reasonRaw: Self.removed, previousOutputPortTypes: ["BluetoothA2DPOutput"]))
        #expect(!AetherEngine.isHDMIOutputLoss(reasonRaw: 1, previousOutputPortTypes: ["HDMIOutput"]))
    }

    @Test("the output is back when the route has it again, whatever the reason; headphones are not its return",
          arguments: [UInt(1), 3])
    func hdmiReturnIsReadFromTheRoute(reason: UInt) async throws {
        let engine = try await afterHDMILoss()
        defer { engine.stop() }
        await engine.noteRouteChangeForHDMI(reasonRaw: reason, previousOutputPortTypes: []) { ["BluetoothA2DPOutput"] }
        #expect(engine.hdmiOutputLost && engine.audioInterruptionActive)
        await engine.noteRouteChangeForHDMI(reasonRaw: reason, previousOutputPortTypes: []) { ["HDMIOutput"] }
        #expect(!engine.hdmiOutputLost && !engine.audioInterruptionActive)
        #expect(engine.state == .playing)
    }

    @Test("the route is read off the main thread, and only while the output is lost")
    func routeIsReadOffMain() async throws {
        let engine = try engine()
        defer { engine.stop() }
        let reads = Mutex<[Bool]>([])
        let read: @Sendable () -> [String] = {
            reads.withLock { $0.append(Thread.isMainThread) }
            return ["HDMIOutput"]
        }
        await engine.noteRouteChangeForHDMI(reasonRaw: 1, previousOutputPortTypes: [], readPorts: read)
        #expect(reads.withLock { $0 }.isEmpty)
        await engine.noteHDMIOutput(.lost)
        await engine.noteRouteChangeForHDMI(reasonRaw: 1, previousOutputPortTypes: [], readPorts: read)
        #expect(reads.withLock { $0 } == [false])
    }

    @Test("a second drop while the route is read keeps the output lost, and its own return resumes")
    func secondDropDuringTheRead() async throws {
        let engine = try await afterHDMILoss()
        defer { engine.stop() }
        let gate = DispatchSemaphore(value: 0)
        let answer = Task { @MainActor in
            await engine.noteRouteChangeForHDMI(reasonRaw: 1, previousOutputPortTypes: []) {
                gate.wait()
                return ["HDMIOutput"]
            }
        }
        await Task.yield()
        await engine.noteRouteChangeForHDMI(reasonRaw: Self.removed, previousOutputPortTypes: ["HDMIOutput"]) { [] }
        engine.noteAudioInterruptionBegan()
        gate.signal()
        await answer.value
        #expect(engine.hdmiOutputLost && engine.audioInterruptionActive, "the answer was about the first drop")
        await engine.noteHDMIOutput(.returned)
        #expect(!engine.audioInterruptionActive)
        #expect(engine.state == .playing)
    }

    #if os(iOS) || os(tvOS)
    @Test("the spelled-out HDMI port is the session's own")
    func hdmiNameMatchesTheSession() {
        #expect(AVAudioSession.Port.HDMI.rawValue == "HDMIOutput")
    }
    #endif

    @Test("the output's return ends the interruption its loss began: the session is reactivated and plays")
    func hdmiReturnResumes() async throws {
        let engine = try await afterHDMILoss()
        defer { engine.stop() }
        var activations = 0
        engine.rendererAudioActivationForTesting = { activations += 1 }
        await engine.noteHDMIOutput(.returned)
        #expect(!engine.audioInterruptionActive)
        #expect(!engine.resumeAfterInterruption)
        #expect(activations == 1)
        #expect(engine.state == .playing)
    }

    @Test("a session the viewer paused stays paused when the output returns")
    func hdmiReturnLeavesAPauseAlone() async throws {
        let paused = try await afterHDMILoss(state: .paused)
        var activations = 0
        paused.rendererAudioActivationForTesting = { activations += 1 }
        await paused.noteHDMIOutput(.returned)
        #expect(paused.state == .paused)
        #expect(activations == 1, "the next play() is not held and does not activate the session itself")
        #expect(!paused.audioInterruptionActive, "the interruption is over, so the next play() is not held")
        paused.stop()

        let pausedMeanwhile = try await afterHDMILoss()
        pausedMeanwhile.pause()
        await pausedMeanwhile.noteHDMIOutput(.returned)
        #expect(pausedMeanwhile.state == .paused)
        pausedMeanwhile.stop()
    }

    @Test("a play pressed while the output was away runs when it returns")
    func hdmiReturnRunsAHeldPlay() async throws {
        let engine = try await afterHDMILoss(state: .paused)
        defer { engine.stop() }
        engine.play()
        #expect(engine.state == .paused)
        await engine.noteHDMIOutput(.returned)
        #expect(engine.state == .playing)
    }

    @Test("a native play pressed while the output is away does not cost the resume", .timeLimit(.minutes(3)))
    func nativePlayWhileAwayKeepsTheResume() async throws {
        let engine = try await afterHDMILoss(software: false)
        defer { engine.stop() }
        engine.play()
        #expect(engine.audioInterruptionActive && engine.interruptionFromLostHDMI)
        await engine.noteHDMIOutput(.returned)
        #expect(!engine.audioInterruptionActive)
        #expect(engine.state == .playing)
    }

    @Test("an interruption that began for another reason is left to its own ENDED")
    func otherInterruptionsAreLeftAlone() async throws {
        let engine = try engine()
        defer { engine.stop() }
        engine.resumeAfterInterruption = true
        engine.noteAudioInterruptionBegan()
        await engine.noteHDMIOutput(.lost)
        await engine.noteHDMIOutput(.returned)
        #expect(engine.audioInterruptionActive)
        #expect(engine.resumeAfterInterruption)
    }

    @Test("a call that comes in while the output is away keeps the session silent until its own ENDED")
    func callWhileTheOutputIsAway() async throws {
        let engine = try await afterHDMILoss()
        defer { engine.stop() }
        engine.noteAudioInterruptionBegan()
        await engine.noteHDMIOutput(.returned)
        #expect(engine.audioInterruptionActive)
        #expect(engine.resumeAfterInterruption, "still owed to the ENDED of the call")
    }

    @Test("an output that returned before the interruption began owes nothing")
    func returnBeforeTheInterruption() async throws {
        let engine = try engine()
        defer { engine.stop() }
        await engine.noteHDMIOutput(.lost)
        await engine.noteHDMIOutput(.returned)
        engine.noteAudioInterruptionBegan()
        #expect(!engine.interruptionFromLostHDMI)
        await engine.noteHDMIOutput(.returned)
        #expect(engine.audioInterruptionActive)
    }

    @Test("the native path resumes through its own activation")
    func hdmiReturnResumesNative() async throws {
        let engine = try await afterHDMILoss(software: false)
        defer { engine.stop() }
        await engine.noteHDMIOutput(.returned)
        #expect(!engine.audioInterruptionActive)
        #expect(!engine.resumeAfterInterruption)
        #expect(engine.state == .playing)
    }
}
