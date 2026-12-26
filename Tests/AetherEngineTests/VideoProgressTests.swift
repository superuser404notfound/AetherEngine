import Testing
@testable import AetherEngine

struct VideoProgressTests {
    @Test("audio progress with a missing video presentation repairs twice, without an endless reload loop")
    func presentationRecovery() {
        var monitor = VideoPresentationProgress()
        var actions: [VideoPresentationProgress.Action] = []
        for tick in 0..<200 {
            let t = Double(tick) / 10
            if let action = monitor.observe(clock: 400 + t, now: t, eligible: true,
                missingVideo: true, frameDuration: 0.04) { actions.append(action) }
        }
        #expect(actions == [.nudge, .reload])
        // Only a sustained healthy presentation rearms repairs; an item swap's short rise doesn't.
        for tick in 200..<260 {
            let t = Double(tick) / 10
            #expect(monitor.observe(clock: 400 + t, now: t, eligible: true,
                missingVideo: false, frameDuration: 0.04) == nil)
        }
        #expect(monitor.attempts == 0)
    }

    @Test("short video glitches, a stopped clock and ineligible presentation do not seek")
    func presentationExclusions() {
        for mode in 0..<3 {
            var monitor = VideoPresentationProgress()
            for tick in 0..<100 {
                let t = Double(tick) / 10
                #expect(monitor.observe(clock: mode == 0 ? 100 : 100 + t, now: t,
                    eligible: mode != 1, missingVideo: mode != 2 || tick.isMultiple(of: 10),
                    frameDuration: 0.04) == nil)
            }
        }
    }

    @Test("seeks, delayed observations and low frame rates restart the video repair grace")
    func presentationDiscontinuities() {
        var monitor = VideoPresentationProgress()
        for tick in 0..<20 {
            let t = Double(tick) / 10
            #expect(monitor.observe(clock: t, now: t, eligible: true,
                missingVideo: true, frameDuration: 0.04) == nil)
        }
        #expect(monitor.observe(clock: 100, now: 5, eligible: true,
            missingVideo: true, frameDuration: 0.04) == nil)
        #expect(monitor.observe(clock: 100.1, now: 5.1, eligible: true,
            missingVideo: true, frameDuration: 0.04) == nil)
        monitor = VideoPresentationProgress()
        for tick in 0..<50 {
            let t = Double(tick) / 10
            #expect(monitor.observe(clock: t, now: t, eligible: true,
                missingVideo: true, frameDuration: 1) == nil)
        }
    }

    @Test("ready layers with sustained decoded-output stalls repair; short device gaps do not")
    func readyButStalled() {
        // Durations observed on the four-device run: only sustained gaps warrant disruption.
        for gap in [0.53, 0.69, 1.0, 1.18, 4.28, 5.17, 9.55] {
            var frames = warmed()
            var presentation = VideoPresentationProgress()
            var actions: [VideoPresentationProgress.Action] = []
            for tick in 5...Int((gap + 0.2) * 20) {
                let t = Double(tick) / 20
                _ = frames.observe(frame: nil, clock: t, now: t, eligible: true, frameDuration: 0.04)
                let stalled = frames.isStalled(at: t, lastSampleAt: t, frameDuration: 0.04)
                if let action = presentation.observe(clock: t, now: t, eligible: true,
                    missingVideo: stalled, frameDuration: 0.04, hasHealthyVideo: !stalled) {
                    actions.append(action)
                }
            }
            #expect(actions == (gap < 3 ? [] : gap < 7 ? [.nudge] : [.nudge, .reload]))
        }
    }

    @Test("unavailable or delayed video output cannot trigger repair or rearm spent attempts")
    func staleOutputAndUnknownHealth() {
        var frames = warmed()
        _ = frames.observe(frame: nil, clock: 0.8, now: 0.8, eligible: true, frameDuration: 0.04)
        #expect(frames.isStalled(at: 0.8, lastSampleAt: 0.8, frameDuration: 0.04))
        #expect(!frames.isStalled(at: 1.2, lastSampleAt: 0.8, frameDuration: 0.04))
        #expect(!frames.isStalled(at: 0.8, lastSampleAt: nil, frameDuration: 0.04))
        frames.reset()
        #expect(!frames.isStalled(at: 20, lastSampleAt: 20, frameDuration: 0.04))
        var monitor = VideoPresentationProgress()
        for tick in 0..<200 {
            let t = Double(tick) / 10
            _ = monitor.observe(clock: t, now: t, eligible: true,
                missingVideo: tick < 80, frameDuration: 0.04, hasHealthyVideo: false)
        }
        #expect(monitor.attempts == 2, "a ready flag or detached output alone never rearms repairs")
    }

    @Test("an unsuccessful internal repair keeps evidence through its temporary transport wait")
    func pendingRepairSurvivesWaitingButNotUserTransitions() {
        var frames = warmed()
        frames.beginRecovery()
        frames.reset(preservingRecovery: true)
        #expect(frames.recoveryPending)
        #expect(!frames.isStalled(at: 10, lastSampleAt: nil, frameDuration: 0.04))
        _ = frames.observe(frame: nil, clock: 1, now: 10, eligible: true, frameDuration: 0.04)
        #expect(!frames.isStalled(at: 10, lastSampleAt: 10, frameDuration: 0.04))
        _ = frames.observe(frame: nil, clock: 1.5, now: 10.5, eligible: true, frameDuration: 0.04)
        #expect(frames.isStalled(at: 10.5, lastSampleAt: 10.5, frameDuration: 0.04))
        _ = frames.observe(frame: 1.6, clock: 1.6, now: 10.6, eligible: true, frameDuration: 0.04)
        #expect(!frames.recoveryPending)
        frames = warmed(); frames.beginRecovery(); frames.reset()
        #expect(!frames.recoveryPending, "PiP, pause, seek and a new session discard stale repair evidence")
    }

    /// Drives sampler and policy the way the host does: a sample every 50 ms, the policy every 100 ms.
    private struct CadenceRun {
        var frames = VideoFrameProgress()
        var cadence = VideoCadenceProgress()
        var presentation = VideoPresentationProgress()
        var actions: [VideoPresentationProgress.Action] = []
        var tick = 0

        mutating func play(seconds: Double, interval: Double, duration: Double?) {
            for _ in 0..<Int((seconds * 20).rounded()) {
                tick += 1
                let t = Double(tick) / 20
                let picture = (t / interval + 0.000001).rounded(.down) * interval
                let fresh = picture == frames.frameTime ? nil : picture
                _ = frames.observe(frame: fresh, clock: t, now: t, eligible: true, frameDuration: duration)
                if let fresh { cadence.observe(frame: fresh, now: t, previousSampleAt: t - 0.05, frameDuration: duration) }
                guard tick.isMultiple(of: 2) else { continue }
                let stalled = frames.isStalled(at: t, lastSampleAt: t, frameDuration: duration)
                if let action = presentation.observe(clock: t, now: t, eligible: true,
                    missingVideo: stalled || cadence.isSparse, frameDuration: duration,
                    hasHealthyVideo: !stalled && !cadence.isSparse) { actions.append(action) }
            }
        }

        mutating func seek() { frames.reset(); cadence.interrupt() }
    }

    @Test("output that keeps only the keyframes after a seek is repaired (AE#1346)",
          arguments: [0.4, 0.5, 1.0, 2.0])
    func keyframeOnlyOutput(gop: Double) {
        var run = CadenceRun()
        run.play(seconds: 10, interval: 1 / 29.97, duration: 1 / 29.97)
        #expect(run.actions.isEmpty)
        run.seek()
        run.play(seconds: 3 * gop + 3.5, interval: gop, duration: 1 / 29.97)
        #expect(run.actions == [.nudge])
        run.play(seconds: 20, interval: gop, duration: 1 / 29.97)
        #expect(run.actions == [.nudge, .reload], "repairs stay bounded while nothing helps")
        run.play(seconds: 6, interval: 1 / 29.97, duration: 1 / 29.97)
        #expect(!run.cadence.isSparse && run.presentation.attempts == 0)
    }

    @Test("sparse pictures are no defect without a normal cadence first, or at a low or unknown rate (AE#1346)")
    func sparseSourceIsLeftAlone() {
        var slides = CadenceRun()
        slides.play(seconds: 30, interval: 0.4, duration: 1 / 29.97)
        #expect(slides.actions.isEmpty)
        for duration in [0.2, nil] as [Double?] {
            var run = CadenceRun()
            run.play(seconds: 10, interval: 0.05, duration: 1 / 29.97)
            run.seek()
            run.play(seconds: 20, interval: 0.2, duration: duration)
            #expect(run.actions.isEmpty)
        }
        // A screen recording that goes from motion to slides, with no seek in between.
        var recording = CadenceRun()
        recording.play(seconds: 10, interval: 1 / 29.97, duration: 1 / 29.97)
        recording.seek()
        recording.play(seconds: 5, interval: 1 / 29.97, duration: 1 / 29.97)
        recording.play(seconds: 20, interval: 0.5, duration: 1 / 29.97)
        #expect(recording.actions.isEmpty)
        for fps in [23.976, 25, 29.97, 59.94] {
            var run = CadenceRun()
            run.play(seconds: 30, interval: 1 / fps, duration: 1 / fps)
            #expect(run.actions.isEmpty)
        }
    }

    @Test("without a rate from AVPlayer the probe's rate is used (AE#1346)")
    func probedRateFillsIn() {
        func duration(_ detected: Double?, _ probed: Double?) -> Double? {
            NativeAVPlayerHost.videoFrameDuration(detected: detected, probed: probed)
        }
        #expect(duration(25, 50) == 1.0 / 25)
        for missing in [nil, 0, .nan] as [Double?] { #expect(duration(missing, 25) == 1.0 / 25) }
        #expect(duration(nil, nil) == nil && duration(0, 0) == nil)
        var run = CadenceRun()
        run.play(seconds: 10, interval: 1 / 29.97, duration: duration(nil, 29.97))
        run.seek()
        run.play(seconds: 6, interval: 0.4, duration: duration(nil, 29.97))
        #expect(run.actions == [.nudge])
    }

    @Test("a seek half a second after the first picture is already judged (AE#1346)")
    func seekRightAfterTheStart() {
        for (seconds, judged) in [(0.3, false), (0.6, true)] {
            var run = CadenceRun()
            run.play(seconds: seconds, interval: 1 / 29.97, duration: 1 / 29.97)
            run.seek()
            run.play(seconds: 6, interval: 0.4, duration: 1 / 29.97)
            #expect(run.actions == (judged ? [.nudge] : []))
        }
    }

    @Test("a short animation between slides does not count as a normal cadence (AE#1346)")
    func animationBetweenSlides() {
        var run = CadenceRun()
        run.play(seconds: 5, interval: 0.5, duration: 1 / 29.97)
        run.play(seconds: 0.6, interval: 1 / 29.97, duration: 1 / 29.97)
        run.seek()
        run.play(seconds: 20, interval: 0.5, duration: 1 / 29.97)
        #expect(run.actions.isEmpty)
    }

    @Test("a hitch or two in normal output is not a keyframe cadence (AE#1346)")
    func isolatedHitches() {
        var cadence = steadyCadence()
        var t = 100.0
        for step in 0..<400 {
            t += step % 20 < 2 ? 0.4 : 0.05
            cadence.observe(frame: t, now: t, previousSampleAt: t - 0.05, frameDuration: 0.04)
            #expect(!cadence.isSparse)
        }
    }

    @Test("a sampler held up by a busy main thread does not make healthy output look sparse (AE#1346)")
    func lateSampler() {
        for (previous, sparse) in [(0.22, false), (0.05, true)] {
            var cadence = steadyCadence()
            for step in 0..<40 {
                let t = 100 + Double(step) * 0.22
                cadence.observe(frame: t, now: t, previousSampleAt: t - previous, frameDuration: 0.04)
            }
            #expect(cadence.isSparse == sparse)
        }
    }

    @Test("a new seek gives the repair its attempts back (AE#1346)")
    func seekRearmsRepair() {
        var run = CadenceRun()
        run.play(seconds: 10, interval: 1 / 29.97, duration: 1 / 29.97)
        run.seek()
        run.play(seconds: 20, interval: 0.4, duration: 1 / 29.97)
        #expect(run.actions == [.nudge, .reload])
        run.seek(); run.presentation.rearm()
        run.play(seconds: 5, interval: 0.4, duration: 1 / 29.97)
        #expect(run.actions == [.nudge, .reload, .nudge])
    }

    private func steadyCadence() -> VideoCadenceProgress {
        var cadence = VideoCadenceProgress()
        for step in 0..<40 {
            let t = Double(step) * 0.05
            cadence.observe(frame: t, now: t, previousSampleAt: t - 0.05, frameDuration: 0.04)
        }
        cadence.interrupt()
        return cadence
    }

    private func warmed() -> VideoFrameProgress {
        var monitor = VideoFrameProgress()
        for time in [0.0, 0.1, 0.2] {
            _ = monitor.observe(frame: time, clock: time, now: time, eligible: true, frameDuration: 0.04)
        }
        return monitor
    }

    @Test("video output stops while the item clock advances, then resumes once")
    func shortVideoOnlyGap() {
        var monitor = warmed()
        let began = monitor.observe(frame: nil, clock: 0.6, now: 0.6, eligible: true, frameDuration: 0.04)
        guard case .began(let age, let advance) = began else { Issue.record("missing output gap"); return }
        #expect(abs(age - 0.4) < 0.000001 && abs(advance - 0.4) < 0.000001)
        #expect(monitor.observe(frame: nil, clock: 0.7, now: 0.7, eligible: true, frameDuration: 0.04) == nil)
        let ended = monitor.observe(frame: 0.8, clock: 0.8, now: 0.8, eligible: true, frameDuration: 0.04)
        guard case .ended(let age) = ended else { Issue.record("missing output recovery"); return }
        #expect(abs(age - 0.6) < 0.000001)
    }

    @Test("a paused clock, unavailable output, seek or inactive rendering cannot report a freeze")
    func exclusions() {
        var monitor = warmed()
        #expect(monitor.observe(frame: nil, clock: 0.2, now: 0.7, eligible: true, frameDuration: 0.04) == nil)
        _ = monitor.observe(frame: nil, clock: 0.2, now: 0.8, eligible: false, frameDuration: 0.04)
        #expect(monitor.samples == 0)
        #expect(monitor.observe(frame: nil, clock: 20, now: 1, eligible: true, frameDuration: 0.04) == nil)
        monitor = warmed()
        #expect(monitor.observe(frame: nil, clock: 10, now: 0.7, eligible: true, frameDuration: 0.04) == nil)
        #expect(monitor.samples == 0)
    }

    @Test("low-frame-rate content gets its own observation allowance")
    func lowFrameRate() {
        var monitor = warmed()
        #expect(monitor.observe(frame: nil, clock: 0.8, now: 0.8, eligible: true, frameDuration: 0.5) == nil)
    }

    @Test("compressed timestamp gaps and source clock resets are separate")
    func packetGaps() {
        var monitor = VideoPacketProgress()
        for index in 0..<8 { #expect(monitor.observe(Double(index) * 0.04) == nil) }
        let gap = monitor.observe(0.8)
        #expect(gap != nil)
        #expect(abs((gap?.seconds ?? 0) - 0.52) < 0.000001)
        #expect(monitor.observe(0) == nil)
        #expect(monitor.observe(0.04) == nil)
        #expect(monitor.observe(.nan) == nil)
    }
}
