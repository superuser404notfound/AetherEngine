import AVFoundation
import Foundation
import Testing
@testable import AetherEngine

/// `LoadOptions.vodStartsPromptly`: when the engine may end AVPlayer's wait after a start or a seek. The
/// refusals are the point: a paused session, a seek still landing, a link that only keeps pace and a
/// rebuffer later on all belong to someone else.
@Suite("VOD prompt start", .serialized, .timeLimit(.minutes(3)))
struct VODPromptStartTests {

    /// A landing at `landing` whose buffer grew from +0.5 s to `depth` at `rate` times the clock.
    private func filled(landing: Double = 0, depth: Double, rate: Double) -> VODPromptStart {
        var start = VODPromptStart(isEnabled: true)
        start.beganLanding(at: landing)
        start.bufferReached(landing + 0.5, now: 100)
        start.bufferReached(landing + depth, now: 100 + (depth - 0.5) / rate)
        return start
    }

    private func starts(_ start: VODPromptStart, hostWantsToPlay: Bool = true, playbackRate: Double = 1,
                        isHolding: Bool = true, engineHoldInFlight: Bool = false,
                        playhead: Double = 0, bufferedEnd: Double = 2) -> Bool {
        start.shouldStart(hostWantsToPlay: hostWantsToPlay, playbackRate: playbackRate, isHolding: isHolding,
                          engineHoldInFlight: engineHoldInFlight,
                          playhead: playhead, bufferedEnd: bufferedEnd)
    }

    // MARK: - The decision

    @Test("a deep, fast landing starts")
    func starts() {
        #expect(starts(filled(depth: 2, rate: 3)))
    }

    @Test("each guard refuses on its own")
    func guards() {
        let ready = filled(depth: 2, rate: 3)
        #expect(!starts(ready, hostWantsToPlay: false), "a paused session stays paused")
        #expect(!starts(ready, isHolding: false), "only the stall-avoidance hold is ours to end")
        #expect(!starts(ready, engineHoldInFlight: true), "a seek or a recovery owns the transport")
        #expect(!starts(ready, bufferedEnd: .nan))
        #expect(!starts(ready, playhead: .nan))
        #expect(!starts(VODPromptStart(isEnabled: true)), "no landing, no start")
    }

    @Test("the buffer has to reach the depth AVPlayer takes a start at")
    func depth() {
        let floor = NativeAVPlayerHost.minimumLiveJoinBufferAhead
        let start = filled(depth: 3, rate: 3)
        #expect(!starts(start, bufferedEnd: floor - 0.01))
        #expect(starts(start, bufferedEnd: floor))
    }

    @Test("a link that does not outrun playback is left to AVPlayer")
    func fillRate() {
        #expect(!starts(filled(depth: 2, rate: 1)))
        #expect(!starts(filled(depth: 2, rate: 1.4)))
        #expect(starts(filled(depth: 2, rate: 1.6)))
    }

    /// Review of PR #1271: at 2x a fill of 1.6 media seconds per second drains, it does not build.
    @Test("the fill and the depth are measured against the playing rate")
    func playbackRateScales() {
        let floor = NativeAVPlayerHost.minimumLiveJoinBufferAhead
        #expect(!starts(filled(depth: 4, rate: 1.6), playbackRate: 2, bufferedEnd: 4))
        #expect(starts(filled(depth: 4, rate: 3.2), playbackRate: 2, bufferedEnd: 4))
        #expect(!starts(filled(depth: 4, rate: 3.2), playbackRate: 2, bufferedEnd: floor * 2 - 0.01))
        // Slower than 1x lowers the fill it needs, never the depth.
        #expect(starts(filled(depth: 4, rate: 1), playbackRate: 0.5, bufferedEnd: floor))
        #expect(!starts(filled(depth: 4, rate: 1), playbackRate: 0.5, bufferedEnd: floor - 0.01))
        #expect(!starts(filled(depth: 4, rate: 3), playbackRate: 0))
        #expect(!starts(filled(depth: 4, rate: 3), playbackRate: .nan))
    }

    @Test("off by default, and then no landing is even opened")
    func offByDefault() {
        #expect(!LoadOptions().vodStartsPromptly)
        #expect(!NativeAVPlayerHost.SessionLoadContract().vodStartsPromptly)
        var start = VODPromptStart()
        start.beganLanding(at: 0)
        #expect(start.landing == nil)
    }

    // MARK: - What a landing is

    @Test("a rebuffer after the roll is not a landing")
    func rollEndsTheLanding() {
        var start = filled(depth: 3, rate: 3)
        start.endedLanding()
        #expect(!starts(start))
        // More media does not open it again. Only a mount or a seek does.
        start.bufferReached(5, now: 200)
        start.bufferReached(9, now: 201)
        #expect(!starts(start, bufferedEnd: 9))
        start.beganLanding(at: 60)
        #expect(start.landing == 60)
        #expect(start.fillRate == nil, "the old landing's rate says nothing about the new one")
    }

    /// A seek inside the buffer can land without the status ever leaving `playing`, so no roll is seen.
    @Test("a clock that moved on from the landing is past it")
    func playheadLeftTheLanding() {
        let start = filled(landing: 60, depth: 4, rate: 3)
        #expect(starts(start, playhead: 60.1, bufferedEnd: 64))
        #expect(!starts(start, playhead: 61, bufferedEnd: 64))
        #expect(!starts(start, playhead: 12, bufferedEnd: 64), "nor is the frozen frame a seek left behind")
    }

    @Test("a target that is not a number opens nothing")
    func landingWithoutATarget() {
        for target in [nil, .nan, .infinity] as [Double?] {
            var start = VODPromptStart(isEnabled: true)
            start.beganLanding(at: target)
            #expect(start.landing == nil)
        }
    }

    // MARK: - The rate

    @Test("the rate is read over the whole landing, not its last two fragments")
    func rateSpansTheLanding() {
        var start = VODPromptStart(isEnabled: true)
        start.beganLanding(at: 0)
        start.bufferReached(0.5, now: 10)
        #expect(start.fillRate == nil)
        // Two fragments flushed together: half a second of media in a millisecond.
        start.bufferReached(1.0, now: 10.5)
        start.bufferReached(1.25, now: 10.501)
        #expect(start.fillRate == nil, "less than a second of growth is no measurement")
        start.bufferReached(1.5, now: 11)
        #expect(start.fillRate == 1)
        #expect(!starts(start, bufferedEnd: 1.5))
    }

    @Test("growth that arrives at once reads as fast, not as an error")
    func instantGrowth() {
        var start = VODPromptStart(isEnabled: true)
        start.beganLanding(at: 0)
        start.bufferReached(1, now: 10)
        start.bufferReached(4, now: 10)
        #expect(start.fillRate == .infinity)
        #expect(starts(start, bufferedEnd: 4))
    }

    /// AE#1312: AVPlayer asks for the second segment only once it rolls, so a hold over a first segment
    /// that arrived whole never saw growth after it, and the start waited out AVPlayer's estimate.
    @Test("a first segment that arrives whole is read from the landing")
    func wholeFirstSegment() {
        var start = VODPromptStart(isEnabled: true)
        start.beganLanding(at: 0, now: 10)
        start.bufferReached(4, now: 10.3)
        #expect(abs((start.fillRate ?? 0) - 4 / 0.3) < 1e-6)
        #expect(starts(start, bufferedEnd: 4))

        // The same segment after three seconds is a link at 1.3x, which the hold is right about.
        start.beganLanding(at: 0, now: 10)
        start.bufferReached(4, now: 13)
        #expect(!starts(start, bufferedEnd: 4))
    }

    @Test("the reading from the landing needs a second past it and a clock to read it on")
    func landingReadingGuards() {
        var start = VODPromptStart(isEnabled: true)
        start.beganLanding(at: 0, now: 10)
        start.bufferReached(0.8, now: 10.1)
        #expect(start.fillRate == nil, "less than a second past the landing is no measurement")

        start.beganLanding(at: 0)
        start.bufferReached(4, now: 10.3)
        #expect(start.fillRate == nil, "a landing opened without a time has nothing to count from")

        start.beganLanding(at: 0, now: 10)
        start.bufferReached(4, now: 9)
        #expect(start.fillRate == nil, "a reading from before the landing opened is dropped")

        start.beganLanding(at: 0, now: 10)
        start.bufferReached(4, now: 10)
        #expect(start.fillRate == .infinity)

        start.endedLanding()
        start.beganLanding(at: 0)
        start.bufferReached(4, now: 10.3)
        #expect(start.fillRate == nil, "an ended landing's time does not carry into the next one")
    }

    /// Review of the AE#1312 fix: a seek into media already buffered shows nothing about the link.
    @Test("media buffered before the landing is not counted as fill")
    func bufferedBeforeTheLanding() {
        var start = VODPromptStart(isEnabled: true)
        start.beganLanding(at: 60, now: 10, bufferedEnd: 62)
        start.bufferReached(62.1, now: 10.05)
        #expect(start.fillRate == nil, "0.1 s of new media, not 2.1 s")
        start.bufferReached(63.05, now: 10.5)
        #expect(abs((start.fillRate ?? 0) - 1.05 / 0.5) < 1e-6, "only the 1.05 s past what was there count")

        // A flush throws the old buffer away, so all that follows is new.
        start.beganLanding(at: 60, now: 10, bufferedEnd: 62)
        start.bufferReached(60, now: 10.1)
        start.bufferReached(64, now: 10.4)
        #expect(abs((start.fillRate ?? 0) - 4 / 0.4) < 1e-6)
    }

    /// Review of the AE#1312 fix: a reading taken before the seek but delivered after it used to sit in
    /// `latest`, and the fresh reading of the same end never replaced it.
    @Test("a reading from before the landing does not block the one after it")
    func staleReadingDropped() {
        var start = VODPromptStart(isEnabled: true)
        start.beganLanding(at: 60, now: 10)
        // The buffer of the place the seek left, which does not reach the landing.
        start.bufferReached(60, now: 9.999)
        #expect(start.fillRate == nil)
        start.bufferReached(64, now: 10.3)
        #expect(abs((start.fillRate ?? 0) - 4 / 0.3) < 1e-6)
    }

    /// Review of 35d49f8f0: a reading taken just before the seek, still in its hop to the main actor,
    /// can show more buffer than the host held when it opened the landing.
    @Test("a reading from before the landing raises what was already there")
    func staleReadingRaisesTheBase() {
        var start = VODPromptStart(isEnabled: true)
        start.beganLanding(at: 60, now: 10, bufferedEnd: 61)
        start.bufferReached(62.5, now: 9.99)
        start.bufferReached(62.6, now: 10.3)
        #expect(start.fillRate == nil, "0.1 s arrived after the landing, not 1.6 s")
        start.bufferReached(63.55, now: 10.8)
        #expect(abs((start.fillRate ?? 0) - 1.05 / 0.8) < 1e-6, "1.05 s past the raised base")
    }

    @Test("growth after the first media wins over the reading from the landing")
    func firstMediaReadingWins() {
        var start = VODPromptStart(isEnabled: true)
        start.beganLanding(at: 0, now: 0)
        start.bufferReached(2, now: 0.1)
        start.bufferReached(3, now: 1.1)
        #expect(start.fillRate == 1, "1 s of growth in 1 s, not 3 s of media in 1.1 s")
    }

    @Test("a flush starts the measurement again, a trim behind the playhead does not")
    func flushRestartsTheMeasurement() {
        var start = filled(depth: 3, rate: 3)
        let before = start.fillRate
        start.bufferReached(2.5, now: 102)
        #expect(start.fillRate == before)
        start.bufferReached(0, now: 103)
        #expect(start.fillRate == nil)
        start.bufferReached(.nan, now: 104)
        #expect(start.fillRate == nil)
    }

    // MARK: - The wiring

    private static func step(_ n: Int) { print("[VODPromptStartTests] hostOpensAndEndsLandings step \(n)") }

    /// Mounted and never read: the cases that use it end in the turn they began in.
    private static let unreadFile = URL(fileURLWithPath: "/nonexistent/clip.mp4")

    @Test("the mount and each seek open a landing, rolling ends it")
    @MainActor
    func hostOpensAndEndsLandings() async throws {
        // Hit its 3 min limit once on CI (ebb77cd45) with nothing in the log to say where. Every wait
        // here has no bound of its own, so the last step printed names the one that hung.
        let file = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: file) }
        let host = NativeAVPlayerHost()
        defer { host.tearDown() }

        host.load(url: file, startPosition: 1, contract: .init(vodStartsPromptly: true))
        #expect(host.vodPromptStart.landing == 1)
        host.play()
        Self.step(1)
        try await waitFor { host.avPlayer.timeControlStatus == .playing && host.vodPromptStart.landing == nil }

        host.pause()
        Self.step(2)
        try await waitFor { host.avPlayer.timeControlStatus == .paused }
        Self.step(3)
        #expect(await host.seek(to: 2, deadlineSeconds: nil))
        #expect(host.vodPromptStart.landing == 2)
        // Paused: whatever the buffer holds, nothing starts it.
        #expect(host.avPlayer.timeControlStatus == .paused)
        host.play()
        Self.step(4)
        try await waitFor { host.vodPromptStart.landing == nil }

        // Review of PR #1271: an in-place swap is the engine's recovery after a stall, and the AE#287
        // re-seek is too. AVPlayer answers both.
        host.swapItem(url: file, startPosition: 1)
        #expect(host.vodPromptStart.isEnabled, "an in-place swap keeps the session's contract")
        #expect(host.vodPromptStart.landing == nil)
        // Paused, so no roll ends the next landing before it is read.
        host.pause()
        Self.step(5)
        try await waitFor { host.avPlayer.timeControlStatus == .paused }
        Self.step(6)
        _ = await host.seek(to: 2, deadlineSeconds: nil)
        #expect(host.vodPromptStart.landing == 2)
        Self.step(7)
        _ = await host.seek(to: 1, deadlineSeconds: nil, opensLanding: false)
        #expect(host.vodPromptStart.landing == nil, "a recovery seek also ends the landing before it")
    }

    /// What the host does with the decision, on a player that holds for as long as it is told to. Each
    /// case stays in one main-actor turn, so the item's own loading cannot get in between.
    @Test("the host ends the hold once, at the session's speed, and only a hold it may end", arguments: HoldCase.allCases)
    @MainActor
    func hostEndsTheHold(_ holdCase: HoldCase) {
        let player = HoldingPlayer()
        let host = NativeAVPlayerHost(player: player)
        defer { host.tearDown() }
        host.load(url: Self.unreadFile, startPosition: 1,
                  contract: .init(vodStartsPromptly: holdCase != .notAskedFor))
        // The landing's own clock: ranges read before it opened are dropped.
        let opened = NativeAVPlayerHost.uptimeSeconds
        player.defaultRate = 1.25
        host.play()
        if holdCase == .paused { host.pause() }
        if holdCase == .anotherReason { player.reason = .evaluatingBufferingRate }

        host.noteLoadedRanges([(0, 1.5)], arrivedAt: opened + 0.1)
        #expect(player.immediateStarts.isEmpty, "half a second is no depth and no rate")
        host.noteLoadedRanges([(0, 4)], arrivedAt: opened + 1.1)
        #expect(player.immediateStarts == (holdCase == .holding ? [1.25] : []))
        // AVPlayer may decline and go on holding. Asking again on every edge would be asking in a loop.
        host.noteLoadedRanges([(0, 8)], arrivedAt: opened + 2.1)
        #expect(player.immediateStarts == (holdCase == .holding ? [1.25] : []))
    }

    enum HoldCase: CaseIterable { case holding, paused, anotherReason, notAskedFor }

    /// AE#1312, on the host: the mount opens the landing on the clock the loaded ranges arrive on.
    @Test("the host starts a mount whose first segment arrived whole, and only a fast one")
    @MainActor
    func hostStartsAWholeFirstSegment() {
        for (delay, startsNow) in [(0.3, true), (4.0, false)] {
            let player = HoldingPlayer()
            let host = NativeAVPlayerHost(player: player)
            defer { host.tearDown() }
            let opened = NativeAVPlayerHost.uptimeSeconds
            host.load(url: Self.unreadFile, startPosition: 1, contract: .init(vodStartsPromptly: true))
            host.play()
            host.noteLoadedRanges([(1, 5)], arrivedAt: opened + delay)
            #expect(player.immediateStarts == (startsNow ? [1] : []), "first segment after \(delay) s")
        }
    }

    @Test("live and a load that did not ask have no landing")
    @MainActor
    func hostLeavesOtherLoadsAlone() {
        let host = NativeAVPlayerHost()
        defer { host.tearDown() }
        host.load(url: Self.unreadFile, startPosition: nil, contract: .init(vodStartsPromptly: true))
        #expect(host.vodPromptStart.landing == 0)
        // The host is reused across loads, so the lever must not carry over.
        host.load(url: Self.unreadFile, startPosition: nil, contract: .init())
        #expect(host.vodPromptStart.landing == nil)
        host.load(url: Self.unreadFile, startPosition: nil, contract: .init(isLive: true, vodStartsPromptly: true))
        #expect(host.vodPromptStart.landing == nil)
    }
}

/// A player that waits to minimise stalls until told otherwise, and notes who ended the wait.
/// AVPlayer's overrides are nonisolated, so the two fields are too. Every test touches them on the main actor.
private final class HoldingPlayer: AVPlayer {
    nonisolated(unsafe) var reason: AVPlayer.WaitingReason? = .toMinimizeStalls
    nonisolated(unsafe) private(set) var immediateStarts: [Float] = []

    override var timeControlStatus: AVPlayer.TimeControlStatus { .waitingToPlayAtSpecifiedRate }
    override var reasonForWaitingToPlay: AVPlayer.WaitingReason? { reason }
    override func playImmediately(atRate rate: Float) { immediateStarts.append(rate) }
}
