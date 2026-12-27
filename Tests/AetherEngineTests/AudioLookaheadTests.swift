import Testing
@testable import AetherEngine

@Suite("AudioLookaheadPolicy (#107 audio chopping: SW live feeder audio decoupled from video pace)")
struct AudioLookaheadPolicyTests {

    @Test("pre-arm feeds within the packet budget so the first buffers can arm the clock")
    func preArmFeedsWithinBudget() {
        let v = AudioLookaheadPolicy.decide(
            clockArmed: false, preArmPacketsFed: 0,
            lastFedAudioPTS: .nan, clockSeconds: 0)
        #expect(v == .feed)
    }

    @Test("pre-arm stops at the packet budget (broken track never races through the ring)")
    func preArmStopsAtBudget() {
        let v = AudioLookaheadPolicy.decide(
            clockArmed: false, preArmPacketsFed: AudioLookaheadPolicy.preArmPacketBudget,
            lastFedAudioPTS: .nan, clockSeconds: 0)
        #expect(v == .stop)
    }

    @Test("armed with no fed PTS yet treats lead as zero and feeds")
    func armedNaNLeadFeeds() {
        let v = AudioLookaheadPolicy.decide(
            clockArmed: true, preArmPacketsFed: 0,
            lastFedAudioPTS: .nan, clockSeconds: 12000)
        #expect(v == .feed)
    }

    @Test("armed below target lead feeds")
    func belowTargetFeeds() {
        let v = AudioLookaheadPolicy.decide(
            clockArmed: true, preArmPacketsFed: 0,
            lastFedAudioPTS: 12001.0, clockSeconds: 12000)
        #expect(v == .feed)
    }

    @Test("armed at or above target lead stops")
    func atTargetStops() {
        let v = AudioLookaheadPolicy.decide(
            clockArmed: true, preArmPacketsFed: 0,
            lastFedAudioPTS: 12000 + AudioLookaheadPolicy.targetLeadSeconds, clockSeconds: 12000)
        #expect(v == .stop)
    }

    @Test("dry ring at the edge with collapsed lead pauses the clock to rebuffer")
    func underrunPausesClock() {
        let a = AudioLookaheadPolicy.clockAction(
            rebuffering: false, lastFedAudioPTS: 12000.1, clockSeconds: 12000,
            atRingEnd: true, sourceEnded: false)
        #expect(a == .pauseForRebuffer)
    }

    @Test("low lead with packets still in the ring is decode lag, not an underrun")
    func lowLeadNotAtEndDoesNothing() {
        let a = AudioLookaheadPolicy.clockAction(
            rebuffering: false, lastFedAudioPTS: 12000.1, clockSeconds: 12000,
            atRingEnd: false, sourceEnded: false)
        #expect(a == .none)
    }

    @Test("healthy lead at the edge does not touch the clock")
    func healthyLeadDoesNothing() {
        let a = AudioLookaheadPolicy.clockAction(
            rebuffering: false, lastFedAudioPTS: 12003.0, clockSeconds: 12000,
            atRingEnd: true, sourceEnded: false)
        #expect(a == .none)
    }

    @Test("rebuffering resumes once the lead recovers past the resume threshold")
    func rebufferResumesOnRecoveredLead() {
        let a = AudioLookaheadPolicy.clockAction(
            rebuffering: true,
            lastFedAudioPTS: 12000 + AudioLookaheadPolicy.rebufferResumeLeadSeconds, clockSeconds: 12000,
            atRingEnd: false, sourceEnded: false)
        #expect(a == .resume)
    }

    @Test("rebuffering holds while the lead is still below the resume threshold")
    func rebufferHoldsBelowThreshold() {
        let a = AudioLookaheadPolicy.clockAction(
            rebuffering: true, lastFedAudioPTS: 12001.0, clockSeconds: 12000,
            atRingEnd: true, sourceEnded: false)
        #expect(a == .none)
    }

    @Test("rebuffering resumes at source end so the queued tail drains")
    func rebufferResumesAtSourceEnd() {
        let a = AudioLookaheadPolicy.clockAction(
            rebuffering: true, lastFedAudioPTS: 12000.5, clockSeconds: 12000,
            atRingEnd: true, sourceEnded: true)
        #expect(a == .resume)
    }

    @Test("a dry edge at source end is EOF, not an underrun")
    func sourceEndNoPause() {
        let a = AudioLookaheadPolicy.clockAction(
            rebuffering: false, lastFedAudioPTS: 12000.05, clockSeconds: 12000,
            atRingEnd: true, sourceEnded: true)
        #expect(a == .none)
    }
}

@Suite("AudioLookaheadState (cursor + fed-PTS discipline shared with seek resets)")
struct AudioLookaheadStateTests {

    @Test("align raises the cursor to the combined cursor and clears the stale fed PTS")
    func alignRaisesAndClears() {
        let s = AudioLookaheadState()
        #expect(s.advance(from: 0, fedPTS: 100.0))
        #expect(s.align(to: 5) == 5)
        #expect(s.lastFedAudioPTS.isNaN)
    }

    @Test("align never lowers the cursor and keeps the fed PTS")
    func alignNeverLowers() {
        let s = AudioLookaheadState()
        _ = s.align(to: 5)
        #expect(s.advance(from: 5, fedPTS: 100.0))
        #expect(s.align(to: 2) == 6)
        #expect(s.lastFedAudioPTS == 100.0)
    }

    @Test("AE#1025: the pause arm stays shut at a realtime origin's start offset")
    func pauseArmShutAtStartOffset() {
        #expect(!AudioLookaheadPolicy.pauseArmOpens(wasOpen: false, lead: 0.1))
        #expect(!AudioLookaheadPolicy.pauseArmOpens(wasOpen: false, lead: -0.4))
    }

    @Test("AE#1025: a source that once built the resume lead opens the pause arm")
    func pauseArmOpensOnRealLead() {
        #expect(AudioLookaheadPolicy.pauseArmOpens(
            wasOpen: false, lead: AudioLookaheadPolicy.rebufferResumeLeadSeconds))
    }

    @Test("AE#1025: a source slower than real time from the first byte opens the pause arm")
    func pauseArmOpensOnStarvedLead() {
        // Measured: a 70 % origin peaked at 0.83 s of lead and then fell through -1 s at clk 5.7.
        #expect(AudioLookaheadPolicy.pauseArmOpens(
            wasOpen: false, lead: AudioLookaheadPolicy.starvedLeadSeconds))
        #expect(AudioLookaheadPolicy.pauseArmOpens(wasOpen: true, lead: 0.1))
    }

    private func directLive(rebuffering: Bool = false, running: Bool = true, fed: Double,
                            clock: Double = 15.9, dry: Bool) -> AudioLookaheadPolicy.ClockAction {
        AudioLookaheadPolicy.directLiveClockAction(
            rebuffering: rebuffering, clockRunning: running, lastFedAudioPTS: fed,
            clockSeconds: clock, sourceDry: { dry })
    }

    @Test("AE#1121: ringless Live pauses on a dry source without the VOD pause arm")
    func directLivePausesOnDrySource() {
        // Measured before the fix: a 6 s stall left aLead at -3.5 s with rebuf=n for the rest of the run.
        #expect(directLive(fed: 16.0, dry: true) == .pauseForRebuffer)
        #expect(directLive(fed: 15.4, dry: true) == .pauseForRebuffer)
    }

    @Test("AE#1121: ringless Live leaves the clock alone while packets are still queued")
    func directLiveLowLeadWithQueuedPacketsIsDecodeLag() {
        #expect(directLive(fed: 16.0, dry: false) == .none)
        #expect(directLive(fed: 18.0, dry: true) == .none)
    }

    @Test("AE#1121: the dryness check only runs once the lead is under the underrun point")
    func directLiveReadsDrynessOnlyWhenNeeded() {
        var asked = 0
        _ = AudioLookaheadPolicy.directLiveClockAction(
            rebuffering: false, clockRunning: true, lastFedAudioPTS: 18.0, clockSeconds: 15.9,
            sourceDry: { asked += 1; return true })
        #expect(asked == 0)
    }

    @Test("AE#1121: ringless Live resumes at the rebuffer lead")
    func directLiveResumesAtRebufferLead() {
        #expect(directLive(rebuffering: true, running: false, fed: 17.0, clock: 16.0, dry: false) == .none)
        #expect(directLive(rebuffering: true, running: false, fed: 18.0, clock: 16.0, dry: true) == .resume)
    }

    @Test("AE#1121: a clock restarted during the hold is judged by the underrun rule again")
    func directLiveRestartedClockDuringHoldPausesAgain() {
        // A host play() or setRate during the hold starts the synchronizer while the flag is still set.
        #expect(directLive(rebuffering: true, running: true, fed: 16.0, dry: true) == .pauseForRebuffer)
        #expect(directLive(rebuffering: true, running: false, fed: 16.0, dry: true) == .none)
        #expect(directLive(rebuffering: true, running: true, fed: 16.0, dry: false) == .none)
    }

    @Test("AE#1121: a clock restarted during the hold ends the hold once it is over the underrun point")
    func directLiveRestartedClockOverTheUnderrunPointEndsTheHold() {
        // A real-time source never reaches the 2 s a standing clock waits for, so the session would report
        // a rebuffer for as long as it plays.
        #expect(directLive(rebuffering: true, running: true, fed: 16.6, dry: true) == .resume)
        #expect(directLive(rebuffering: true, running: false, fed: 16.6, dry: true) == .none)
        #expect(directLive(rebuffering: true, running: true, fed: 15.9 + AudioLookaheadPolicy.underrunPauseLeadSeconds + 0.001, dry: true) == .resume)
    }

    @Test("one long step of the video is not video read without audio")
    func aStillPictureDoesNotLookLikeAnAudioHole() {
        #expect(AudioLookaheadPolicy.audioMark(.nan, videoSteppedFrom: .nan, to: 10) == 10)
        #expect(AudioLookaheadPolicy.audioMark(10, videoSteppedFrom: 10, to: 15) == 15)
        var mark = 10.0
        for i in 0..<50 {
            mark = AudioLookaheadPolicy.audioMark(
                mark, videoSteppedFrom: 10 + Double(i) * 0.04, to: 10 + Double(i + 1) * 0.04)
        }
        #expect(mark == 10)
    }

    private func hole(
        rebuffering: Bool, running: Bool, audio: Double, video: Double, withoutAudio: Double? = nil
    ) -> AudioLookaheadPolicy.ClockAction {
        AudioLookaheadPolicy.directLiveClockAction(
            rebuffering: rebuffering, clockRunning: running, lastFedAudioPTS: audio,
            newestVideoPTS: video, videoReadSinceAudioSeconds: withoutAudio ?? (video - audio),
            clockSeconds: 10, sourceDry: { true })
    }

    @Test("a source that keeps sending video through an audio hole is not held")
    func directLivePlaysOnThroughAnAudioHole() {
        #expect(hole(rebuffering: false, running: true, audio: 10.1, video: 11.8) == .none)
        #expect(hole(rebuffering: false, running: true, audio: 7.0, video: 10.2) == .none)
        #expect(hole(rebuffering: true, running: false, audio: 10.14, video: 11.14) == .resume)
        #expect(hole(rebuffering: true, running: false, audio: 10.14, video: 10.9) == .none)
    }

    @Test("a source that always sends its audio behind its video waits for the audio after a stall")
    func directLiveWaitsForAudioThatIsOnlyLate() {
        #expect(hole(rebuffering: true, running: false, audio: 9.8, video: 11.0, withoutAudio: 0.04) == .none)
        #expect(hole(rebuffering: true, running: false, audio: 11.9, video: 13.1, withoutAudio: 0.04) == .none)
        #expect(hole(rebuffering: true, running: false, audio: 12.0, video: 13.2, withoutAudio: 0.04) == .resume)
        #expect(hole(rebuffering: false, running: true, audio: 10.1, video: 11.3, withoutAudio: 0.04) == .pauseForRebuffer)
    }

    @Test("a source that stops both tracks is held, inside an audio hole too")
    func directLiveHoldsWhenVideoStopsToo() {
        #expect(hole(rebuffering: false, running: true, audio: 10.1, video: 10.3) == .pauseForRebuffer)
        #expect(hole(rebuffering: false, running: true, audio: 7.0, video: 10.1) == .pauseForRebuffer)
        #expect(hole(rebuffering: true, running: false, audio: 7.0, video: 10.1) == .none)
    }

    @Test("a live start is held once its first picture is due, and resumes at the lead asked for")
    func liveStartHold() {
        func start(lead: Double, first: Double, clock: Double) -> AudioLookaheadPolicy.LiveStartHold {
            AudioLookaheadPolicy.liveStartHold(
                startLeadSeconds: 0.8, lead: lead, firstPicturePTS: first, clockSeconds: clock)
        }
        #expect(start(lead: 0.4, first: .nan, clock: 11) == .wait)
        #expect(start(lead: 0.4, first: 10, clock: 10.01) == .wait)
        #expect(start(lead: 0.4, first: 10, clock: 10.05) == .hold)
        #expect(start(lead: 0.9, first: 10, clock: 10.05) == .over)
        #expect(start(lead: 0.4, first: 10, clock: 11.1) == .over)
        func action(_ rebuffering: Bool, lead: Double) -> AudioLookaheadPolicy.ClockAction {
            AudioLookaheadPolicy.directLiveClockAction(
                rebuffering: rebuffering, clockRunning: !rebuffering, lastFedAudioPTS: 10 + lead, clockSeconds: 10,
                pauseLeadSeconds: 0.8, resumeLeadSeconds: 0.8, sourceDry: { true })
        }
        #expect(action(false, lead: 0.4) == .pauseForRebuffer)
        #expect(action(false, lead: 0.9) == .none)
        #expect(action(true, lead: 0.7) == .none)
        #expect(action(true, lead: 0.85) == .resume)
    }

    @Test("a join between two keyframes is held on the keyframe's picture, not on the video in front of it")
    func firstPictureIsTheKeyframe() {
        var mark = Double.nan
        for pts in [10.0, 10.04, 12.4] {
            mark = AudioLookaheadPolicy.firstPicture(mark, videoRead: pts, awaitsKeyframe: true)
        }
        #expect(mark.isNaN)
        mark = AudioLookaheadPolicy.firstPicture(mark, videoRead: 12.5, awaitsKeyframe: false)
        mark = AudioLookaheadPolicy.firstPicture(mark, videoRead: 12.42, awaitsKeyframe: false)
        #expect(mark == 12.5)
        func start(clock: Double) -> AudioLookaheadPolicy.LiveStartHold {
            AudioLookaheadPolicy.liveStartHold(
                startLeadSeconds: 0.8, lead: 0.3, firstPicturePTS: mark, clockSeconds: clock)
        }
        #expect(start(clock: 12.48) == .wait)
        #expect(start(clock: 12.55) == .hold)
    }

    @Test("a host play during the start hold does not cut it short of the lead asked for")
    func hostPlayKeepsTheStartHold() {
        func played(lead: Double, dry: Bool) -> AudioLookaheadPolicy.ClockAction {
            AudioLookaheadPolicy.directLiveClockAction(
                rebuffering: true, clockRunning: true, lastFedAudioPTS: 10 + lead, clockSeconds: 10,
                pauseLeadSeconds: 0.8, resumeLeadSeconds: 0.8, sourceDry: { dry })
        }
        #expect(played(lead: 0.3, dry: true) == .pauseForRebuffer)
        #expect(played(lead: 0.3, dry: false) == .none)
        #expect(played(lead: 0.8, dry: true) == .resume)
    }

    @Test("one late delivery waits for the start lead, a second one soon after for the full lead")
    func underrunResumeLead() {
        let full = AudioLookaheadPolicy.rebufferResumeLeadSeconds
        #expect(AudioLookaheadPolicy.underrunResumeLead(startLeadSeconds: 0.8, secondsSinceHold: .nan) == 0.8)
        #expect(AudioLookaheadPolicy.underrunResumeLead(startLeadSeconds: 0.8, secondsSinceHold: 31) == 0.8)
        #expect(AudioLookaheadPolicy.underrunResumeLead(startLeadSeconds: 0.8, secondsSinceHold: 10) == full)
        #expect(AudioLookaheadPolicy.underrunResumeLead(startLeadSeconds: nil, secondsSinceHold: .nan) == full)
    }

    @Test("the start lead asked for is validated", arguments: [
        (nil, nil), (.nan, nil), (0, nil), (0.15, nil), (0.8, 0.8), (9, 2)
    ] as [(Double?, Double?)])
    func liveStartLead(asked: Double?, held: Double?) {
        #expect(AudioLookaheadPolicy.liveStartLead(asked) == held)
    }

    @Test("AE#1121: a clock armed off video (no audio buffer yet) never pauses for audio")
    func directLiveWithoutFedAudioNeverPauses() {
        #expect(directLive(fed: .nan, clock: 3.0, dry: true) == .none)
    }

    @Test("AE#1121: the source wait ends where the running clock would reach the underrun lead")
    func directLiveWaitEndsAtUnderrun() throws {
        let wait = try #require(AudioLookaheadPolicy.sourceWaitSeconds(
            clockArmed: true, clockRunning: true, lastFedAudioPTS: 12.0, clockSeconds: 10.0, rate: 1))
        #expect(abs(wait - (2.0 - AudioLookaheadPolicy.underrunPauseLeadSeconds)) < 1e-9)
        let fast = try #require(AudioLookaheadPolicy.sourceWaitSeconds(
            clockArmed: true, clockRunning: true, lastFedAudioPTS: 12.0, clockSeconds: 10.0, rate: 2))
        #expect(abs(fast - wait / 2) < 1e-9)
        #expect(AudioLookaheadPolicy.sourceWaitSeconds(
            clockArmed: true, clockRunning: true, lastFedAudioPTS: 9.0, clockSeconds: 10.0, rate: 1)
            == AudioLookaheadPolicy.minimumSourceWaitSeconds)
    }

    @Test("AE#1401: with the pause arm shut the on-demand wait ends where the clock opens it")
    func onDemandWaitEndsWhereTheArmOpens() throws {
        let wait = try #require(AudioLookaheadPolicy.sourceWaitSeconds(
            clockArmed: true, clockRunning: true, lastFedAudioPTS: 10.5, clockSeconds: 10.0, rate: 1,
            pauseLeadSeconds: AudioLookaheadPolicy.starvedLeadSeconds))
        #expect(abs(wait - 1.5) < 1e-9)
        #expect(AudioLookaheadPolicy.pauseArmOpens(wasOpen: false, lead: 0.5 - wait))
    }

    @Test("AE#1401: a loop in a rebuffer hold looks up often enough to stop a clock the host started")
    func heldLoopWakes() {
        let held = AudioLookaheadPolicy.heldSourceWaitSeconds
        #expect(AudioLookaheadPolicy.onDemandWait(nil, inRebufferHold: true) == held)
        #expect(AudioLookaheadPolicy.onDemandWait(5, inRebufferHold: true) == held)
        #expect(AudioLookaheadPolicy.onDemandWait(0.05, inRebufferHold: true) == 0.05)
        #expect(AudioLookaheadPolicy.onDemandWait(nil, inRebufferHold: false) == nil)
    }

    @Test("AE#1121: nothing can underrun while the clock stands, so the source wait has no limit")
    func directLiveWaitUnboundedWhileClockStands() {
        func wait(armed: Bool = true, running: Bool = true, fed: Double = 12, rate: Float = 1) -> Double? {
            AudioLookaheadPolicy.sourceWaitSeconds(
                clockArmed: armed, clockRunning: running, lastFedAudioPTS: fed, clockSeconds: 10, rate: rate)
        }
        #expect(wait(armed: false) == nil)
        #expect(wait(running: false) == nil)
        #expect(wait(fed: .nan) == nil)
        #expect(wait(rate: 0) == nil)
    }

    @Test("advance is compare-and-set: a concurrent reset wins and the fed PTS is not committed")
    func advanceCASLosesToReset() {
        let s = AudioLookaheadState()
        _ = s.align(to: 3)
        s.reset(to: 10)  // concurrent DVR seek repositioned the cursors
        #expect(!s.advance(from: 3, fedPTS: 100.0))
        #expect(s.current == 10)
        #expect(s.lastFedAudioPTS.isNaN)
    }

    @Test("reset repositions the cursor and clears the fed PTS")
    func resetClears() {
        let s = AudioLookaheadState()
        #expect(s.advance(from: 0, fedPTS: 55.5))
        s.reset(to: 42)
        #expect(s.current == 42)
        #expect(s.lastFedAudioPTS.isNaN)
    }
}

@Suite("A live hold is judged on the rate the engine last commanded (AE#1121)")
struct DirectLiveHoldClockTests {

    @MainActor
    private func held() -> (host: SoftwarePlaybackHost, output: AudioOutput) {
        let host = SoftwarePlaybackHost()
        let output = AudioOutput()
        host.installClockOutputForTesting(output, armed: true)
        host.isPlaying = true
        output.seekClock(to: .zero, rate: 1)
        // The loop's own rebuffer pause: the host still reports playing.
        output.pause()
        return (host, output)
    }

    private func action(_ output: AudioOutput, lead: Double, dry: Bool = false) -> AudioLookaheadPolicy.ClockAction {
        AudioLookaheadPolicy.directLiveClockAction(
            rebuffering: true, clockRunning: output.isCommandedToRun, lastFedAudioPTS: 10 + lead,
            clockSeconds: 10, sourceDry: { dry })
    }

    @MainActor
    @Test("right after the engine's own pause the hold waits for the full rebuffer lead")
    func ownPauseWaitsForTheRebufferLead() {
        // The synchronizer can still read 1 here, which ended the hold at 0.15 s with no host call.
        let (_, output) = held()
        defer { output.stop() }
        #expect(!output.isCommandedToRun)
        #expect(action(output, lead: 0.2) == .none)
        #expect(action(output, lead: 1.9) == .none)
        #expect(action(output, lead: AudioLookaheadPolicy.rebufferResumeLeadSeconds) == .resume)
    }

    @MainActor
    @Test("a host setRate during the hold starts the clock, and the hold ends over the underrun point")
    func hostSetRateEndsTheHold() {
        let (host, output) = held()
        defer { output.stop() }
        host.setRate(1.25)
        #expect(output.isCommandedToRun)
        #expect(action(output, lead: 0.2) == .resume)
        #expect(action(output, lead: 0.1, dry: true) == .pauseForRebuffer)
    }

    @MainActor
    @Test("a host pause keeps the hold, and the play after it ends the hold over the underrun point")
    func hostPlayAfterPauseEndsTheHold() {
        let (host, output) = held()
        defer { host.stop() }
        host.pause()
        #expect(action(output, lead: 0.2) == .none)
        host.play()
        #expect(output.isCommandedToRun)
        #expect(action(output, lead: 0.2) == .resume)
    }
}
