import Testing
@testable import AetherEngine

/// AE#1168: a host drawing a rebuffer bar needs the threshold the engine resumes at, and a bar that
/// fills only when that threshold is met.
@Suite("Rebuffer progress (AE#1168)", .timeLimit(.minutes(3)))
struct RebufferProgressTests {

    @Test("the fraction is buffered over target, capped at 1")
    func fraction() {
        #expect(RebufferProgress(bufferedSeconds: 1, targetSeconds: 4).fraction == 0.25)
        #expect(RebufferProgress(bufferedSeconds: 6, targetSeconds: 4).fraction == 1)
        #expect(RebufferProgress(bufferedSeconds: -2, targetSeconds: 4).fraction == 0)
        #expect(RebufferProgress(bufferedSeconds: 1, targetSeconds: nil).fraction == nil)
        #expect(RebufferProgress(bufferedSeconds: nil, targetSeconds: 4).fraction == nil)
    }

    @Test("a target that is not a positive finite number reads as none")
    func invalidTarget() {
        #expect(RebufferProgress(bufferedSeconds: 1, targetSeconds: 0).targetSeconds == nil)
        #expect(RebufferProgress(bufferedSeconds: 1, targetSeconds: -1).targetSeconds == nil)
        #expect(RebufferProgress(bufferedSeconds: 1, targetSeconds: .nan).targetSeconds == nil)
        #expect(RebufferProgress(bufferedSeconds: 1, targetSeconds: .infinity).targetSeconds == nil)
    }

    @Test("the software reading is full exactly when the clock rule resumes")
    func softwareFullMatchesResume() {
        let clock = 100.0
        for cushion in [nil, 1.0, 3.0, 6.0] as [Double?] {
            for lead in stride(from: -1.0, through: 5.0, by: 0.25) {
                for ahead in stride(from: 0.0, through: 8.0, by: 0.5) {
                    let resumes = AudioLookaheadPolicy.clockAction(
                        rebuffering: true, lastFedAudioPTS: clock + lead, clockSeconds: clock,
                        atRingEnd: true, sourceEnded: false,
                        bufferedAheadSeconds: ahead, resumeCushionSeconds: cushion) == .resume
                    let reading = AudioLookaheadPolicy.rebufferProgress(
                        lastFedAudioPTS: clock + lead, clockSeconds: clock,
                        bufferedAheadSeconds: ahead, resumeCushionSeconds: cushion)
                    #expect((reading.fraction == 1) == resumes,
                            "lead \(lead) ahead \(ahead) cushion \(String(describing: cushion))")
                }
            }
        }
    }

    @Test("the software reading names the condition further from its threshold")
    func softwareBindingCondition() {
        // Lead 1.5 of 2 (75 %), cushion 1 of 4 (25 %): the cushion binds.
        let cushionBinds = AudioLookaheadPolicy.rebufferProgress(
            lastFedAudioPTS: 11.5, clockSeconds: 10, bufferedAheadSeconds: 1, resumeCushionSeconds: 4)
        #expect(cushionBinds == RebufferProgress(bufferedSeconds: 1, targetSeconds: 4))
        // Lead 0.5 of 2 (25 %), cushion 3 of 4 (75 %): the lead binds.
        let leadBinds = AudioLookaheadPolicy.rebufferProgress(
            lastFedAudioPTS: 10.5, clockSeconds: 10, bufferedAheadSeconds: 3, resumeCushionSeconds: 4)
        #expect(leadBinds == RebufferProgress(
            bufferedSeconds: 0.5, targetSeconds: AudioLookaheadPolicy.rebufferResumeLeadSeconds))
        // No cushion, or an unmeasured buffer, waits on the lead alone, as the clock rule does.
        #expect(AudioLookaheadPolicy.rebufferProgress(lastFedAudioPTS: 11, clockSeconds: 10).targetSeconds
                == AudioLookaheadPolicy.rebufferResumeLeadSeconds)
        // No audio fed yet is lead 0.
        #expect(AudioLookaheadPolicy.rebufferProgress(lastFedAudioPTS: .nan, clockSeconds: 10).fraction == 0)
    }

    @Test("the native lever is armed only for a live load with a usable target")
    func nativeTarget() {
        #expect(NativeAVPlayerHost.liveRebufferResumeTarget(isLive: true, requested: 3) == 3)
        #expect(NativeAVPlayerHost.liveRebufferResumeTarget(isLive: false, requested: 3) == nil)
        #expect(NativeAVPlayerHost.liveRebufferResumeTarget(isLive: true, requested: nil) == nil)
        #expect(NativeAVPlayerHost.liveRebufferResumeTarget(isLive: true, requested: 0) == nil)
        #expect(NativeAVPlayerHost.liveRebufferResumeTarget(isLive: true, requested: .infinity) == nil)
    }

    @Test("a target the forward buffer cannot hold is lowered to 1 s under it (AE#1168)")
    func nativeTargetFitsForwardBuffer() {
        #expect(NativeAVPlayerHost.liveRebufferResumeTarget(isLive: true, requested: 2, forwardBufferDuration: 4) == 2)
        #expect(NativeAVPlayerHost.liveRebufferResumeTarget(isLive: true, requested: 4, forwardBufferDuration: 4) == 3)
        #expect(NativeAVPlayerHost.liveRebufferResumeTarget(isLive: true, requested: 8, forwardBufferDuration: 0) == 8,
                "0 is AVPlayer's own choice and sets no bound")
        #expect(NativeAVPlayerHost.liveRebufferResumeTarget(isLive: true, requested: 4, forwardBufferDuration: 2) == 1.5,
                "never under the join's own floor")
    }

    @Test("the native target is shown only for a hold the lever would end (AE#1168)")
    func nativeTargetOnlyWhenLeverApplies() {
        func target(played: Bool = true, wants: Bool = true, stalls: Bool = true, hold: Bool = false) -> Double? {
            NativeAVPlayerHost.liveRebufferLeverTarget(
                target: 2, hasEverPlayed: played, hostWantsToPlay: wants,
                isWaitingToMinimizeStalls: stalls, engineHoldInFlight: hold)
        }
        #expect(target() == 2)
        #expect(target(played: false) == nil)
        #expect(target(wants: false) == nil)
        #expect(target(stalls: false) == nil)
        #expect(target(hold: true) == nil)
    }

    @Test("the native lever resumes a mid-stream stall once the buffer holds the target")
    func nativeLever() {
        func decide(target: Double? = 3, played: Bool = true, wants: Bool = true,
                    stalls: Bool = true, engineHold: Bool = false, ahead: Double) -> Bool {
            NativeAVPlayerHost.shouldResumeLiveRebuffer(
                target: target, hasEverPlayed: played, hostWantsToPlay: wants,
                isWaitingToMinimizeStalls: stalls, engineHoldInFlight: engineHold,
                bufferedAheadSeconds: ahead)
        }
        #expect(decide(ahead: 3))
        #expect(decide(ahead: 5))
        #expect(!decide(ahead: 2.9))
        #expect(!decide(ahead: .nan))
        #expect(!decide(target: nil, ahead: 10), "not armed: AVPlayer's own policy")
        #expect(!decide(played: false, ahead: 10), "the join belongs to AE#440")
        #expect(!decide(wants: false, ahead: 10), "a pause is not a stall")
        #expect(!decide(stalls: false, ahead: 10), "a rate evaluation is not a stall")
        #expect(!decide(engineHold: true, ahead: 10), "a seek's hold ends on its own terms")
    }

    @Test("the engine publishes a reading only while buffering, with a target only where it owns the resume")
    func engineFold() {
        let sw = RebufferProgress(bufferedSeconds: 1, targetSeconds: 2)
        #expect(AetherEngine.rebufferProgress(isRebuffering: false, backend: .software, software: sw,
                                              nativeBufferedAhead: nil, nativeTarget: nil) == nil)
        #expect(AetherEngine.rebufferProgress(isRebuffering: true, backend: .software, software: sw,
                                              nativeBufferedAhead: nil, nativeTarget: nil) == sw)
        let unarmed = AetherEngine.rebufferProgress(isRebuffering: true, backend: .native, software: nil,
                                                    nativeBufferedAhead: 1.5, nativeTarget: nil)
        #expect(unarmed?.bufferedSeconds == 1.5)
        #expect(unarmed?.fraction == nil)
        let armed = AetherEngine.rebufferProgress(isRebuffering: true, backend: .native, software: nil,
                                                  nativeBufferedAhead: 1.5, nativeTarget: 3)
        #expect(armed?.fraction == 0.5)
        let audio = AetherEngine.rebufferProgress(isRebuffering: true, backend: .audio, software: nil,
                                                  nativeBufferedAhead: nil, nativeTarget: nil)
        #expect(audio == RebufferProgress(bufferedSeconds: nil, targetSeconds: nil))
    }

    @Test("a reading is republished only when it moved")
    func throttle() {
        let base = RebufferProgress(bufferedSeconds: 1, targetSeconds: 2)
        #expect(!base.differsNoticeably(from: RebufferProgress(bufferedSeconds: 1.05, targetSeconds: 2)))
        #expect(base.differsNoticeably(from: RebufferProgress(bufferedSeconds: 1.1, targetSeconds: 2)))
        #expect(base.differsNoticeably(from: RebufferProgress(bufferedSeconds: 1, targetSeconds: nil)))
        #expect(base.differsNoticeably(from: RebufferProgress(bufferedSeconds: nil, targetSeconds: 2)))
        // Crossing into full is always published, however small the step, so a bar reaches its end.
        let nearFull = RebufferProgress(bufferedSeconds: 1.98, targetSeconds: 2)
        #expect(nearFull.differsNoticeably(from: RebufferProgress(bufferedSeconds: 2, targetSeconds: 2)))
    }

    @Test("the option is a known, correctable LoadOptions field")
    func knownField() {
        #expect(SessionOptionCorrection.knownFields.contains("liveRebufferResumeSeconds"))
        #expect(LoadOptions().liveRebufferResumeSeconds == nil)
        #expect(LoadOptions(liveRebufferResumeSeconds: 3).liveRebufferResumeSeconds == 3)
    }
}
