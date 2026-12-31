import CoreMedia
import Testing
@testable import AetherEngine

@Suite("RendererClockResume (AE#549: play() can start a clock the host did not stop)")
struct Issue549RendererClockResumeTests {

    @Test("the reporter's session: armed, running at rate 0, nobody here paused it, so it restarts")
    func restartsTheStalledClock() {
        #expect(RendererClockResume.onPlay(
            hostPaused: false, clockArmed: true, synchronizerRate: 0,
            rebuffering: false, parkedAtEndOfMedia: false) == .restartStalledClock)
    }

    @Test("a host pause keeps its own resume, whatever else is true")
    func hostPauseWins() {
        #expect(RendererClockResume.onPlay(
            hostPaused: true, clockArmed: true, synchronizerRate: 0,
            rebuffering: false, parkedAtEndOfMedia: false) == .resumeHostPause)
        #expect(RendererClockResume.onPlay(
            hostPaused: true, clockArmed: false, synchronizerRate: 0,
            rebuffering: true, parkedAtEndOfMedia: true) == .resumeHostPause)
    }

    @Test("a running clock is left alone")
    func runningClockIsLeftAlone() {
        #expect(RendererClockResume.onPlay(
            hostPaused: false, clockArmed: true, synchronizerRate: 1,
            rebuffering: false, parkedAtEndOfMedia: false) == .none)
        #expect(RendererClockResume.onPlay(
            hostPaused: false, clockArmed: true, synchronizerRate: 1.5,
            rebuffering: false, parkedAtEndOfMedia: false) == .none)
    }

    @Test("an un-anchored clock is left to its arming sample (#107), never rate-changed")
    func unarmedClockIsLeftAlone() {
        #expect(RendererClockResume.onPlay(
            hostPaused: false, clockArmed: false, synchronizerRate: 0,
            rebuffering: false, parkedAtEndOfMedia: false) == .none)
    }

    @Test("a rebuffer owns its resume: play() during one does not outrun the lead it is waiting for")
    func rebufferKeepsItsClock() {
        #expect(RendererClockResume.onPlay(
            hostPaused: false, clockArmed: true, synchronizerRate: 0,
            rebuffering: true, parkedAtEndOfMedia: false) == .none)
    }

    @Test("an end-of-media park (AE#374) is the source running out, and play() answers that with a rewind")
    func endOfMediaParkIsNotAStall() {
        #expect(RendererClockResume.onPlay(
            hostPaused: false, clockArmed: true, synchronizerRate: 0,
            rebuffering: false, parkedAtEndOfMedia: true) == .none)
    }

    // MARK: - The position a pause or a play continues from

    private static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 90000) }

    @Test("a stopped clock stands where the seek put it, whatever the synchronizer still reads")
    func stoppedClockStandsOnItsAnchor() {
        #expect(AudioOutput.clockTime(read: Self.time(11.07), anchor: Self.time(0), rate: 0, elapsed: 0.001) == Self.time(0))
        #expect(AudioOutput.clockTime(read: Self.time(2), anchor: Self.time(9), rate: 0, elapsed: 600) == Self.time(9))
    }

    @Test("a clock that was just started is not taken at a place it cannot have reached")
    func startedClockIsBetweenItsAnchorAndItsRate() {
        func from(_ read: Double, rate: Float = 1, elapsed: Double) -> Double {
            AudioOutput.clockTime(read: Self.time(read), anchor: Self.time(10), rate: rate, elapsed: elapsed).seconds
        }
        #expect(from(3.3, elapsed: 0.01) == 10)
        #expect(from(14, elapsed: 0.01) == 10)
        #expect(from(10.4, elapsed: 0.5) == 10.4)
        #expect(from(10.9, rate: 2, elapsed: 0.5) == 10.9)
        // A clock that waits for its start, or stalled, still stands on the anchor.
        #expect(from(10, elapsed: 0.5) == 10)
        // Later a read ahead of the anchor counts. One behind it is still the time before the start.
        #expect(from(14, elapsed: AudioOutput.anchorSettles) == 14)
        #expect(from(3.3, elapsed: 60) == 10)
    }

    @Test("a pause or a play right after a paused seek keeps the seek's position")
    func commandsRightAfterASeek() {
        let output = AudioOutput()
        defer { output.stop() }
        // What an iPhone SE answered a millisecond after the seek.
        output.clockReadForTesting = { Self.time(11.069) }
        for command in [{ output.setPlaybackEnabled(false) }, { output.pause() }, { output.setRate(0) }] {
            output.setPlaybackEnabled(false)
            output.seekClock(to: Self.time(3), rate: 0)
            command()
            #expect(output.clockAnchorSecondsForTesting == 3)
        }
        output.setPlaybackEnabled(true)
        output.setRate(1)
        #expect(output.clockAnchorSecondsForTesting == 3)
    }

    @Test("restarting a clock that still reads stopped keeps the seek's position")
    @MainActor
    func stalledRestartRightAfterASeek() {
        let output = AudioOutput()
        defer { output.stop() }
        output.clockReadForTesting = { Self.time(11.069) }
        output.setPlaybackEnabled(true)
        output.seekClock(to: Self.time(3), rate: 0)
        RendererClockResume.restartStalledClock(audioOutput: output, rate: 1, logPrefix: "[test]")
        #expect(output.clockAnchorSecondsForTesting == 3)
    }

    @Test("a bitstream pause that joins one under way drops the anchor of the play in between")
    func joiningBitstreamPauseDropsTheAnchor() {
        let output = AudioOutput()
        defer { output.stop() }
        output.keepsBurstsAcrossPause = true
        // The first pause stays under way for the whole test.
        output.burstPauseWaitForTesting = 3600
        output.seekClock(to: Self.time(3), rate: 1)
        output.setPlaybackEnabled(false)
        #expect(output.clockAnchorSecondsForTesting == nil)
        output.setPlaybackEnabled(true)
        output.seekClock(to: Self.time(4), rate: 1)
        #expect(output.clockAnchorSecondsForTesting == 4)
        output.setPlaybackEnabled(false)
        #expect(output.clockAnchorSecondsForTesting == nil)
    }
}
