import AetherLibavutil
import Foundation
import Testing
@testable import AetherEngine

/// `LoadOptions.vodSegmentDuration`: the cut of a keyframe-indexed VOD plan, per load. What it must not
/// do is as much of the contract as what it does: live, the uniform grid and a load that asks for nothing
/// keep the 4 s cut, and no window may shrink in seconds because its segments did.
@Suite("VOD segment duration", .serialized, .timeLimit(.minutes(3)))
struct VODSegmentDurationTests {

    private static let milliseconds = AVRational(num: 1, den: 1000)

    private func keyframes(every gop: Double, for seconds: Double) -> [Int64] {
        stride(from: 0.0, to: seconds, by: gop).map { Int64(($0 * 1000).rounded()) }
    }

    /// The plan as `start()` finishes it: cut, then folded with the cut's own floor.
    private func plan(gop: Double, seconds: Double, cut: VODSegmentCut) -> [HLSVideoEngine.Segment] {
        let keyframes = keyframes(every: gop, for: seconds)
        let planned = HLSVideoEngine.buildKeyframeSegmentPlan(
            keyframes: keyframes, videoTimeBase: Self.milliseconds, sourceDurationSeconds: seconds,
            targetSeconds: cut.targetSeconds)
        return HLSVideoEngine.finalizedPlan(
            planned, minDurationSeconds: cut.shortSegmentFloorSeconds, keyframeAdvance: 0,
            keyframes: keyframes).plan
    }

    // MARK: - The value

    @Test("nil and a value that is no number keep the engine's cut, others are clamped to 1...4", arguments: [
        (nil, 4.0), (.nan, 4.0), (.infinity, 4.0), (-1, 1.0), (0, 1.0), (0.5, 1.0),
        (1, 1.0), (1.5, 1.5), (2, 2.0), (4, 4.0), (6, 4.0),
    ] as [(Double?, Double)])
    func clamp(requested: Double?, expected: Double) {
        #expect(VODSegmentCut(requestedSeconds: requested).targetSeconds == expected)
    }

    @Test("a non-finite option is stored as nil, so equal option sets stay equal")
    func nonFiniteIsStoredAsNil() {
        #expect(LoadOptions(vodSegmentDuration: .nan) == LoadOptions())
        var options = LoadOptions()
        #expect(options.vodSegmentDuration == nil)
        options.vodSegmentDuration = .infinity
        #expect(options == LoadOptions())
    }

    @Test("the fold floor is the engine's own down to a 2 s cut and half the cut below it")
    func foldFloorFollowsTheCut() {
        #expect(VODSegmentCut.standard.shortSegmentFloorSeconds == HLSVideoEngine.minSegmentDurationSeconds)
        #expect(VODSegmentCut(requestedSeconds: 2).shortSegmentFloorSeconds == 1.0)
        #expect(VODSegmentCut(requestedSeconds: 1).shortSegmentFloorSeconds == 0.5)
    }

    // MARK: - The plan

    @Test("a load that asks for nothing plans exactly what it planned before")
    func standardCutIsUnchanged() {
        for gop in [0.875, 1.0, 2.0, 5.0] {
            let keyframes = keyframes(every: gop, for: 120)
            let before = HLSVideoEngine.finalizedPlan(
                HLSVideoEngine.buildKeyframeSegmentPlan(
                    keyframes: keyframes, videoTimeBase: Self.milliseconds, sourceDurationSeconds: 120),
                minDurationSeconds: HLSVideoEngine.minSegmentDurationSeconds, keyframeAdvance: 0,
                keyframes: keyframes).plan
            let now = plan(gop: gop, seconds: 120, cut: .standard)
            #expect(now.map(\.startPts) == before.map(\.startPts), "gop \(gop)")
            #expect(now.map(\.endPts) == before.map(\.endPts), "gop \(gop)")
        }
    }

    @Test("a shorter cut follows the keyframes", arguments: [(1.0, 1.0), (2.0, 2.0)])
    func shorterCut(cut: Double, expected: Double) {
        let plan = plan(gop: 1, seconds: 120, cut: VODSegmentCut(requestedSeconds: cut))
        // The last slot still folds under the engine's own 4 s (AE#169), so it is the one that differs.
        #expect(plan.dropLast().allSatisfy { abs($0.durationSeconds - expected) < 0.001 })
        #expect(abs(plan.reduce(0) { $0 + $1.durationSeconds } - 120) < 0.001)
    }

    @Test("a source with longer GOPs keeps its own spacing")
    func longGOPIsNotSplit() {
        let plan = plan(gop: 5, seconds: 120, cut: VODSegmentCut(requestedSeconds: 1))
        #expect(plan.count == 24)
        #expect(plan.allSatisfy { abs($0.durationSeconds - 5) < 0.001 })
    }

    /// With the engine's 1 s floor, every one-GOP segment of a 0.875 s source is "short" and folds into
    /// the one before it, so a 1 s cut came out longer than the 4 s one.
    @Test("a GOP just under the cut is not folded into long segments", arguments: [0.875, 0.96])
    func gopJustUnderTheCut(gop: Double) {
        let cut = VODSegmentCut(requestedSeconds: 1)
        let longest = plan(gop: gop, seconds: 600, cut: cut).dropLast().map(\.durationSeconds).max() ?? 0
        #expect(longest <= 2 * gop + 0.001, "\(longest)")

        let keyframes = keyframes(every: gop, for: 600)
        let withEngineFloor = HLSVideoEngine.finalizedPlan(
            HLSVideoEngine.buildKeyframeSegmentPlan(
                keyframes: keyframes, videoTimeBase: Self.milliseconds, sourceDurationSeconds: 600,
                targetSeconds: 1),
            minDurationSeconds: HLSVideoEngine.minSegmentDurationSeconds, keyframeAdvance: 0,
            keyframes: keyframes).plan
        #expect((withEngineFloor.map(\.durationSeconds).max() ?? 0) > 4, "the floor is what this pins")
    }

    @Test("a keyframe cluster still folds at a 1 s cut")
    func clusterStillFolds() {
        var keyframes = keyframes(every: 1, for: 20)
        keyframes += [10_040, 10_080, 10_120]
        keyframes.sort()
        let cut = VODSegmentCut(requestedSeconds: 1)
        let plan = HLSVideoEngine.finalizedPlan(
            HLSVideoEngine.buildKeyframeSegmentPlan(
                keyframes: keyframes, videoTimeBase: Self.milliseconds, sourceDurationSeconds: 20,
                targetSeconds: cut.targetSeconds),
            minDurationSeconds: cut.shortSegmentFloorSeconds, keyframeAdvance: 0, keyframes: keyframes).plan
        #expect(plan.allSatisfy { $0.durationSeconds >= cut.shortSegmentFloorSeconds })
        #expect(plan.allSatisfy { keyframes.contains($0.startPts) })
    }

    // MARK: - The windows

    @Test("the default window and its ceiling keep their seconds, a host's count stays a count")
    func windowScales() {
        let cut = VODSegmentCut(requestedSeconds: 1)
        let scale = cut.windowScale(plan: plan(gop: 1, seconds: 4000, cut: cut))
        #expect(scale > 3.98 && scale <= 4)
        #expect(HLSVideoEngine.clampedForwardWindow(nil, scale: 4) == 40)
        #expect(HLSVideoEngine.clampedForwardWindow(Int.max, scale: 4) == 10_800)
        #expect(HLSVideoEngine.clampedForwardWindow(12, scale: 4) == 12)
        #expect(HLSVideoEngine.clampedForwardWindow(1, scale: 4) == 4)
        #expect(HLSVideoEngine.scaledSegments(SegmentCache.defaultBackwardWindow, by: 4) == 80)
    }

    @Test("the window only grows with a plan that really is finer")
    func windowFollowsThePlan() {
        let cut = VODSegmentCut(requestedSeconds: 1)
        #expect(cut.windowScale(plan: plan(gop: 5, seconds: 600, cut: cut)) == 1)
        #expect(cut.windowScale(plan: []) == 1)
        for gop in [0.5, 1, 3.9, 5] {
            #expect(VODSegmentCut.standard.windowScale(plan: plan(gop: gop, seconds: 600, cut: .standard)) == 1)
        }
        #expect(HLSVideoEngine.scaledSegments(10, by: .nan) == 10)
        #expect(HLSVideoEngine.scaledSegments(10, by: 0.5) == 10)
    }

    // MARK: - What does not follow it

    @Test("live keeps its cut, whatever the option says")
    func liveIgnoresIt() {
        let url = URL(string: "http://127.0.0.1:9/live.ts")!
        for profile in [LiveJoinProfile.standard, .fastZap] {
            let plain = HLSVideoEngine(url: url, dvModeAvailable: false, isLiveSession: true, liveJoinProfile: profile)
            let asked = HLSVideoEngine(url: url, dvModeAvailable: false, isLiveSession: true, liveJoinProfile: profile,
                                       vodSegmentDuration: 1)
            #expect(asked.requestedVODCut == .standard)
            #expect(asked.liveCutTargetSeconds == plain.liveCutTargetSeconds)
            #expect(asked.forwardWindowSegments == plain.forwardWindowSegments)
        }
        #expect(HLSVideoEngine.liveCutTargetSeconds(for: .standard) == 4)
    }

    @Test("two sessions of one process keep their own cut")
    func notProcessWide() {
        let url = URL(string: "http://127.0.0.1:9/movie.mkv")!
        let short = HLSVideoEngine(url: url, dvModeAvailable: false, vodSegmentDuration: 1)
        let plain = HLSVideoEngine(url: url, dvModeAvailable: false)
        #expect(short.requestedVODCut.targetSeconds == 1)
        #expect(plain.requestedVODCut == .standard)
        #expect(HLSVideoEngine.targetSegmentDuration == 4)
    }

    // MARK: - A real session

    private func fixture(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vod-cut-\(UUID()).mp4")
        try data.write(to: url)
        return url
    }

    @Test("a session cuts, serves and sizes its cache by the option", .offCooperativePool)
    func sessionFollowsTheOption() throws {
        let url = try fixture(OneSecondGOPFixture.data)
        defer { try? FileManager.default.removeItem(at: url) }

        let plain = HLSVideoEngine(url: url, dvModeAvailable: false)
        _ = try plain.start()
        #expect(plain.segmentPlan.map(\.startSeconds) == [0, 4, 8])
        #expect(plain.sessionCacheStatus().forwardWindowSegments == 10)
        #expect(plain.sessionCacheStatus().backwardWindowSegments == 20)
        plain.stop()

        let short = HLSVideoEngine(url: url, dvModeAvailable: false, vodSegmentDuration: 1)
        defer { short.stop() }
        _ = try short.start()
        // 12 one-second slots, the last folded into the one before (AE#169).
        #expect(short.segmentPlan.map(\.startSeconds) == (0..<11).map(Double.init))
        #expect(short.plannedVODCut.targetSeconds == 1)
        #expect(short.sessionCacheStatus().forwardWindowSegments == 40)
        #expect(short.sessionCacheStatus().backwardWindowSegments == 80)
        // Every advertised segment is one the producer really cuts, the folded tail included.
        let provider = try #require(short.provider)
        for index in 0..<11 {
            #expect(provider.mediaSegment(at: index)?.isEmpty == false, "segment \(index)")
        }
    }

    @Test("a host's window count is kept, and a longer GOP keeps the default one", .offCooperativePool)
    func sessionWindowExceptions() throws {
        let shortGOP = try fixture(OneSecondGOPFixture.data)
        let longGOP = try fixture(ScrubLadderFixture.data)
        defer { for url in [shortGOP, longGOP] { try? FileManager.default.removeItem(at: url) } }

        let explicit = HLSVideoEngine(url: shortGOP, dvModeAvailable: false, forwardBufferSegments: 12,
                                      vodSegmentDuration: 1)
        _ = try explicit.start()
        #expect(explicit.sessionCacheStatus().forwardWindowSegments == 12)
        explicit.stop()

        // A keyframe every 4 s: nothing to cut finer, so nothing to scale.
        let long = HLSVideoEngine(url: longGOP, dvModeAvailable: false, vodSegmentDuration: 1)
        _ = try long.start()
        #expect(long.segmentPlan.map(\.startSeconds) == [0, 4, 8])
        #expect(long.sessionCacheStatus().forwardWindowSegments == 10)
        long.stop()
    }

    @MainActor
    @Test("the option reaches the load and the session a correction rebuilds")
    func optionReachesTheSession() async throws {
        let url = try fixture(OneSecondGOPFixture.data)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        try await engine.load(url: url, options: LoadOptions(
            sourceTailPrefetchBytes: 512 * 1024, vodSegmentDuration: 1, vodStartsPromptly: true, autoplay: false))
        let first = try #require(engine.nativeVideoSession)
        #expect(first.requestedVODCut.targetSeconds == 1)
        #expect(first.openProfile.avioTailPrefetchBytes == 512 * 1024)
        #expect(first.restartReopenProfile.avioTailPrefetchBytes == 512 * 1024)
        #expect(engine.nativeHost?.sessionContract.vodStartsPromptly == true)

        try await engine.reloadAtCurrentPosition {
            $0.vodSegmentDuration = nil
            $0.vodStartsPromptly = false
        }
        let second = try #require(engine.nativeVideoSession)
        #expect(second !== first)
        #expect(second.requestedVODCut == .standard)
        #expect(engine.nativeHost?.sessionContract.vodStartsPromptly == false)
    }

    @Test("the cut is part of what a parked session is matched on, the start and fetch levers are not")
    func parkingKey() {
        let plain = LoadOptions().normalizedForSessionParking
        #expect(LoadOptions(vodSegmentDuration: 1).normalizedForSessionParking != plain)
        #expect(LoadOptions(sourceTailPrefetchBytes: 1 << 20, boundsResumedHeadFetch: true, vodStartsPromptly: true)
            .normalizedForSessionParking == plain)
        #expect(LoadOptions(embeddedClosedCaptionPreference: .both).normalizedForSessionParking != plain)
    }
}
