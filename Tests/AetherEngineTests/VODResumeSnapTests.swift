import AetherLibavutil
import CoreMedia
import Foundation
import Testing
@testable import AetherEngine

/// `LoadOptions.resumeSnapBackSeconds`: a resume may start at the keyframe that opens its segment, so
/// AVPlayer shows that keyframe instead of decoding up to the exact second first.
@Suite("VOD resume snap", .serialized, .timeLimit(.minutes(3)))
struct VODResumeSnapTests {

    private static let milliseconds = AVRational(num: 1, den: 1000)

    @Test("off by default, and a value that is no number is off")
    func defaults() {
        #expect(LoadOptions().resumeSnapBackSeconds == nil)
        var options = LoadOptions(resumeSnapBackSeconds: 15)
        options.resumeSnapBackSeconds = .nan
        #expect(options == LoadOptions())
        #expect(LoadOptions(resumeSnapBackSeconds: .infinity) == LoadOptions())
        #expect(LoadOptions(resumeSnapBackSeconds: 8).resumeSnapBackSeconds == 8)
    }

    @Test("a resume starts at its segment's keyframe only within the limit", arguments: [
        (133.0, 120.245, 15.0, 120.245),
        (133.0, 120.245, 10.0, 133.0),
        (133.0, 133.0, 15.0, 133.0),
        (0.0, 0.0, 15.0, 0.0),
        (133.0, 120.245, -3.0, 133.0),
    ] as [(Double, Double, Double, Double)])
    func snap(start: Double, segmentStart: Double, limit: Double, expected: Double) {
        let resolved = HLSVideoEngine.resumeSnapStart(
            start, segmentStart: segmentStart, maxBackSeconds: limit, boundariesAreKeyframes: true)
        #expect(resolved >= expected && resolved < expected + 0.002)
    }

    @Test("the seek AVPlayer gets, cut to 1/600 s, never falls into the segment before")
    func snapSurvivesTheSeekTimescale() {
        for millisecond in stride(from: 120_000, through: 121_000, by: 1) {
            let keyframe = Double(millisecond) / 1000
            let snapped = HLSVideoEngine.resumeSnapStart(
                133, segmentStart: keyframe, maxBackSeconds: 15, boundariesAreKeyframes: true)
            let mounted = CMTime(seconds: snapped, preferredTimescale: 600).seconds
            #expect(mounted >= keyframe - 1e-9 && mounted < keyframe + 0.002, "\(keyframe) -> \(mounted)")
        }
    }

    @Test("no limit, or a plan not cut on keyframes, keeps the exact start")
    func exactWhenNotAsked() {
        #expect(HLSVideoEngine.resumeSnapStart(
            133, segmentStart: 120.245, maxBackSeconds: nil, boundariesAreKeyframes: true) == 133)
        #expect(HLSVideoEngine.resumeSnapStart(
            133, segmentStart: 132, maxBackSeconds: 15, boundariesAreKeyframes: false) == 133)
    }

    @Test("the plan names the keyframe a resume lands behind", arguments: [
        (2.0, 133.0, 132.0),
        (15.0, 133.0, 120.0),
        (4.0, 1800.5, 1800.0),
    ] as [(Double, Double, Double)])
    func planKeyframe(gop: Double, start: Double, keyframe: Double) {
        let keyframes = stride(from: 0.0, to: 3600, by: gop).map { Int64(($0 * 1000).rounded()) }
        let cut = VODSegmentCut(requestedSeconds: nil)
        let plan = HLSVideoEngine.finalizedPlan(
            HLSVideoEngine.buildKeyframeSegmentPlan(
                keyframes: keyframes, videoTimeBase: Self.milliseconds, sourceDurationSeconds: 3600,
                targetSeconds: cut.targetSeconds),
            minDurationSeconds: cut.shortSegmentFloorSeconds, keyframeAdvance: 0, keyframes: keyframes).plan
        let index = HLSVideoEngine.segmentIndex(in: plan, forPlaylistTime: start)
        #expect(abs(plan[index].startSeconds - keyframe) < 0.001)
        #expect(abs(HLSVideoEngine.resumeSnapStart(
            start, segmentStart: plan[index].startSeconds, maxBackSeconds: 15,
            boundariesAreKeyframes: true) - plan[index].startSeconds) < 0.002)
    }

    @Test("the option does not split parked sessions")
    func parking() {
        #expect(LoadOptions(resumeSnapBackSeconds: 15).normalizedForSessionParking
            == LoadOptions().normalizedForSessionParking)
    }

    @Test("exact boundary snaps; one millisecond past keeps the exact start")
    func exactBoundary() {
        let snapped = HLSVideoEngine.resumeSnapStart(
            128.0, segmentStart: 120.0, maxBackSeconds: 8.0, boundariesAreKeyframes: true)
        #expect(snapped >= 120.0 && snapped < 120.0 + 0.002)
        let exact = HLSVideoEngine.resumeSnapStart(
            128.001, segmentStart: 120.0, maxBackSeconds: 8.0, boundariesAreKeyframes: true)
        #expect(exact == 128.001)
    }

    @Test("zero, negative limits, and a segment starting past the target keep the exact start", arguments: [
        (133.0, 120.0, 0.0),
        (133.0, 120.0, -5.0),
        (133.0, 135.0, 15.0),
        (133.0, 133.0, 15.0),
    ] as [(Double, Double, Double)])
    func nonSnappingBoundsKeepExactStart(start: Double, segmentStart: Double, limit: Double) {
        #expect(HLSVideoEngine.resumeSnapStart(
            start, segmentStart: segmentStart, maxBackSeconds: limit, boundariesAreKeyframes: true) == start)
    }

    @Test("non-finite segment start or target keeps the start safely")
    func nonFiniteInputs() {
        for bad in [Double.nan, .infinity, -.infinity] {
            #expect(HLSVideoEngine.resumeSnapStart(
                133.0, segmentStart: bad, maxBackSeconds: 15.0, boundariesAreKeyframes: true) == 133.0)
        }
        #expect(HLSVideoEngine.resumeSnapStart(
            .nan, segmentStart: 120.0, maxBackSeconds: 15.0, boundariesAreKeyframes: true).isNaN)
        #expect(HLSVideoEngine.resumeSnapStart(
            .infinity, segmentStart: 120.0, maxBackSeconds: 15.0, boundariesAreKeyframes: true) == .infinity)
        #expect(HLSVideoEngine.resumeSnapStart(
            -.infinity, segmentStart: 120.0, maxBackSeconds: 15.0, boundariesAreKeyframes: true) == -.infinity)
        #expect(HLSVideoEngine.resumeSnapStart(
            133.0, segmentStart: 120.0, maxBackSeconds: .nan, boundariesAreKeyframes: true) == 133.0)
        #expect(HLSVideoEngine.resumeSnapStart(
            133.0, segmentStart: 120.0, maxBackSeconds: .infinity, boundariesAreKeyframes: true) == 133.0)
        #expect(HLSVideoEngine.resumeSnapStart(
            133.0, segmentStart: 120.0, maxBackSeconds: -.infinity, boundariesAreKeyframes: true) == 133.0)
    }

    @Test("snapping to segment 0 returns exact 0.0 instead of 1e-6")
    func snapToSegZeroReturnsExactZero() {
        let snapped = HLSVideoEngine.resumeSnapStart(
            2.0, segmentStart: 0.0, maxBackSeconds: 5.0, boundariesAreKeyframes: true)
        #expect(snapped == 0.0)
    }

    @Test("23.976 fps served #EXTINF cumulative start keeps 1/600 s mount seek in segment", arguments: [
        2,
        900,
    ])
    func servedPlaylistSegmentDrift23976(targetIndex: Int) {
        let frameTicks: Int64 = 1_001
        let gopTicks: Int64 = 100 * frameTicks // 100 frames at 24000/1001 fps (~4.170833 s)
        let segmentCount = targetIndex + 5
        let timeBase = AVRational(num: 1, den: 24_000)
        let plan = (0..<segmentCount).map { i -> HLSVideoEngine.Segment in
            let startPts = Int64(i) * gopTicks
            let endPts = startPts + gopTicks
            let startSeconds = Double(startPts) * Double(timeBase.num) / Double(timeBase.den)
            let durationSeconds = Double(gopTicks) * Double(timeBase.num) / Double(timeBase.den)
            return HLSVideoEngine.Segment(
                startPts: startPts, endPts: endPts,
                startSeconds: startSeconds, durationSeconds: durationSeconds)
        }
        let servedStart = (0..<targetIndex).reduce(0.0) { acc, i in
            acc + LiveEdgePolicy.servedSeconds(plan[i].durationSeconds)
        }
        let resumeAt = servedStart + 2.0
        let served = HLSVideoEngine.servedPlaylistSegment(in: plan, forPlaylistTime: resumeAt)
        #expect(served.index == targetIndex)
        #expect(abs(served.startSeconds - servedStart) < 1e-6)

        let snapped = HLSVideoEngine.resumeSnapStart(
            resumeAt, segmentStart: served.startSeconds, maxBackSeconds: 5.0, boundariesAreKeyframes: true)
        let mounted = CMTime(seconds: snapped, preferredTimescale: 600).seconds
        #expect(mounted >= servedStart - 1e-9, "seg\(targetIndex): mounted \(mounted) < servedStart \(servedStart)")
        #expect(mounted < servedStart + 0.002)
    }

    @Test("honouredStartSeconds reports the snapped start, or nil when snapped to 0", .offCooperativePool)
    func honouredStartSecondsReportsSnappedStart() throws {
        let url = try fixture(ScrubLadderFixture.data)
        defer { try? FileManager.default.removeItem(at: url) }

        let exact = HLSVideoEngine(url: url, dvModeAvailable: false)
        exact.initialStartSeconds = 6.0
        _ = try exact.start()
        defer { exact.stop() }
        #expect(exact.honouredStartSeconds == 6.0)

        let snapped = HLSVideoEngine(url: url, dvModeAvailable: false)
        snapped.initialStartSeconds = 6.0
        snapped.resumeSnapBackSeconds = 5.0
        _ = try snapped.start()
        defer { snapped.stop() }
        let honoured = try #require(snapped.honouredStartSeconds)
        #expect(honoured >= 4.0 && honoured < 4.002)

        let toZero = HLSVideoEngine(url: url, dvModeAvailable: false)
        toZero.initialStartSeconds = 2.0
        toZero.resumeSnapBackSeconds = 5.0
        _ = try toZero.start()
        defer { toZero.stop() }
        #expect(toZero.honouredStartSeconds == nil)
    }

    @Test("pre-first-frame recovery keeps the snapped segment index on a 23.976 fps 250-frame GOP", arguments: [
        30,
        100,
    ])
    func consumerRecoveryTargetKeepsSnappedSegmentUnderServedDrift(targetIndex: Int) {
        let frameTicks: Int64 = 1_001
        let gopTicks: Int64 = 250 * frameTicks // 250_250 / 24_000 = 10.4270833... s raw, 10.427 s served
        let segmentCount = targetIndex + 5
        let timeBase = AVRational(num: 1, den: 24_000)
        let plan = (0..<segmentCount).map { i -> HLSVideoEngine.Segment in
            let startPts = Int64(i) * gopTicks
            let endPts = startPts + gopTicks
            let startSeconds = Double(startPts) * Double(timeBase.num) / Double(timeBase.den)
            let durationSeconds = Double(gopTicks) * Double(timeBase.num) / Double(timeBase.den)
            return HLSVideoEngine.Segment(
                startPts: startPts, endPts: endPts,
                startSeconds: startSeconds, durationSeconds: durationSeconds)
        }
        let servedStart = (0..<targetIndex).reduce(0.0) { acc, i in
            acc + LiveEdgePolicy.servedSeconds(plan[i].durationSeconds)
        }
        let resumeAt = servedStart + 4.0
        let served = HLSVideoEngine.servedPlaylistSegment(in: plan, forPlaylistTime: resumeAt)
        #expect(served.index == targetIndex)

        let snapped = HLSVideoEngine.resumeSnapStart(
            resumeAt, segmentStart: served.startSeconds, maxBackSeconds: 15.0, boundariesAreKeyframes: true)
        #expect(snapped < plan[targetIndex].startSeconds)

        let engine = HLSVideoEngine(
            url: URL(fileURLWithPath: "/nonexistent/film.mp4"),
            dvModeAvailable: false)
        engine.segmentPlan = plan
        engine.initialStartSeconds = snapped
        engine.hasStartedRenderingProvider = { false }
        engine.currentPlaybackPositionProvider = { 0 }
        engine.recoverySeekTargetProvider = { nil }

        let target = engine.consumerRecoveryTarget()
        #expect(target.anchor == snapped)
        #expect(target.index == targetIndex)
    }

    @Test("init and setter preserve finite values and turn non-finite values off")
    func optionInitAndSetter() {
        #expect(LoadOptions(resumeSnapBackSeconds: 0).resumeSnapBackSeconds == 0)
        #expect(LoadOptions(resumeSnapBackSeconds: -5).resumeSnapBackSeconds == -5)
        #expect(LoadOptions(resumeSnapBackSeconds: .nan).resumeSnapBackSeconds == nil)
        #expect(LoadOptions(resumeSnapBackSeconds: .infinity).resumeSnapBackSeconds == nil)
        #expect(LoadOptions(resumeSnapBackSeconds: -.infinity).resumeSnapBackSeconds == nil)
        #expect(LoadOptions(resumeSnapBackSeconds: 12.5).resumeSnapBackSeconds == 12.5)

        var options = LoadOptions(resumeSnapBackSeconds: 10)
        options.resumeSnapBackSeconds = 0
        #expect(options.resumeSnapBackSeconds == 0)
        options.resumeSnapBackSeconds = -2
        #expect(options.resumeSnapBackSeconds == -2)
        options.resumeSnapBackSeconds = .infinity
        #expect(options.resumeSnapBackSeconds == nil)
        options.resumeSnapBackSeconds = 6
        options.resumeSnapBackSeconds = -.infinity
        #expect(options.resumeSnapBackSeconds == nil)
        options.resumeSnapBackSeconds = 6
        options.resumeSnapBackSeconds = .nan
        #expect(options.resumeSnapBackSeconds == nil)
    }

    @Test("segmentIndex clamps empty plans, pre-start times, exact boundaries, and past-end times")
    func segmentIndexEdges() {
        #expect(HLSVideoEngine.segmentIndex(in: [], forPlaylistTime: 0) == 0)
        #expect(HLSVideoEngine.segmentIndex(in: [], forPlaylistTime: 42) == 0)
        let plan = [
            HLSVideoEngine.Segment(startPts: 0, endPts: 4_000, startSeconds: 0.0, durationSeconds: 4.0),
            HLSVideoEngine.Segment(startPts: 4_000, endPts: 10_000, startSeconds: 4.0, durationSeconds: 6.0),
            HLSVideoEngine.Segment(startPts: 10_000, endPts: 15_000, startSeconds: 10.0, durationSeconds: 5.0),
        ]
        #expect(HLSVideoEngine.segmentIndex(in: plan, forPlaylistTime: -3.0) == 0)
        #expect(HLSVideoEngine.segmentIndex(in: plan, forPlaylistTime: 0.0) == 0)
        #expect(HLSVideoEngine.segmentIndex(in: plan, forPlaylistTime: 3.999) == 0)
        #expect(HLSVideoEngine.segmentIndex(in: plan, forPlaylistTime: 4.0) == 1)
        #expect(HLSVideoEngine.segmentIndex(in: plan, forPlaylistTime: 10.0) == 2)
        #expect(HLSVideoEngine.segmentIndex(in: plan, forPlaylistTime: 999.0) == 2)
    }

    // MARK: - Integration through AetherEngine

    private func fixture(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vod-resume-snap-\(UUID()).mp4")
        try data.write(to: url)
        return url
    }

    private func engineSource(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AetherEngine/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Extract a call starting at `marker` through its matching closing `)`, with whitespace collapsed.
    private func normalizedCall(in text: String, startingAt marker: String) throws -> String {
        let start = try #require(text.range(of: marker))
        var depth = 0
        var end = start.lowerBound
        var idx = text.index(before: start.upperBound)
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "(" { depth += 1 }
            else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    end = text.index(after: idx)
                    break
                }
            }
            idx = text.index(after: idx)
        }
        #expect(depth == 0, "unbalanced parens for \(marker)")
        return text[start.lowerBound..<end]
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    @MainActor
    @Test("a load within the limit snaps the session and the mount to the segment keyframe")
    func loadWithinLimitSnaps() async throws {
        let url = try fixture(ScrubLadderFixture.data)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }

        try await engine.load(
            url: url,
            startPosition: 6,
            options: LoadOptions(resumeSnapBackSeconds: 5, autoplay: false))

        let session = try #require(engine.nativeVideoSession)
        #expect(session.segmentPlan.map(\.startSeconds) == [0, 4, 8])
        #expect(session.resumeSnapBackSeconds == 5)
        let resolved = try #require(session.resolvedInitialStartSeconds)
        #expect(resolved >= 4.0 && resolved < 4.002)
        let mounted = try #require(engine.nativeHost?.mountedStartPosition)
        #expect(mounted >= 4.0 && mounted < 4.002)
    }

    @MainActor
    @Test("a load outside the limit keeps the exact start position")
    func loadOutsideLimitStaysExact() async throws {
        let url = try fixture(ScrubLadderFixture.data)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }

        try await engine.load(
            url: url,
            startPosition: 6,
            options: LoadOptions(resumeSnapBackSeconds: 1, autoplay: false))

        let session = try #require(engine.nativeVideoSession)
        #expect(session.segmentPlan.map(\.startSeconds) == [0, 4, 8])
        #expect(session.resolvedInitialStartSeconds == nil)
        let mounted = try #require(engine.nativeHost?.mountedStartPosition)
        #expect(abs(mounted - 6.0) < 0.002)
    }

    @MainActor
    @Test("reloadAtCurrentPosition(applying:) reports resumeSnapBackSeconds as load-decided without rebuilding")
    func reloadApplyingResumeSnapBackIsLoadDecided() async throws {
        let url = try fixture(ScrubLadderFixture.data)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }

        try await engine.load(
            url: url,
            startPosition: 6,
            options: LoadOptions(resumeSnapBackSeconds: 1, autoplay: false))

        let first = try #require(engine.nativeVideoSession)
        let outcome = try await engine.reloadAtCurrentPosition {
            $0.resumeSnapBackSeconds = 5
        }
        #expect(outcome.applied == [])
        #expect(outcome.sessionOwned == ["resumeSnapBackSeconds"])
        #expect(outcome.rebuilt == false)
        #expect(engine.nativeVideoSession === first)
        #expect(engine.loadedOptions.resumeSnapBackSeconds == 5)
    }

    @MainActor
    @Test("a rebuild keeps the exact position and never snaps even when the option allows it")
    func rebuildNeverSnaps() async throws {
        let url = try fixture(ScrubLadderFixture.data)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }

        try await engine.load(
            url: url,
            startPosition: 6,
            options: LoadOptions(resumeSnapBackSeconds: 5, autoplay: false))

        let first = try #require(engine.nativeVideoSession)
        let firstResolved = try #require(first.resolvedInitialStartSeconds)
        #expect(firstResolved >= 4.0 && firstResolved < 4.002)
        try await waitFor { engine.state == .paused }
        await engine.seek(to: 6)
        try await engine.reloadAtCurrentPosition()

        let second = try #require(engine.nativeVideoSession)
        #expect(second !== first)
        #expect(second.resumeSnapBackSeconds == nil)
        #expect(second.resolvedInitialStartSeconds == nil)
        let secondMounted = try #require(engine.nativeHost?.mountedStartPosition)
        #expect(abs(secondMounted - 6.0) < 0.002)
    }

    @MainActor
    @Test("a rebuild after snapping to segment 0 stays at 0 instead of jumping to raw startPosition")
    func rebuildAfterSnapToSegZeroStaysAtZero() async throws {
        let url = try fixture(ScrubLadderFixture.data)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }

        try await engine.load(
            url: url,
            startPosition: 2,
            options: LoadOptions(resumeSnapBackSeconds: 5, autoplay: false))

        let first = try #require(engine.nativeVideoSession)
        #expect(first.resolvedInitialStartSeconds == 0.0)
        #expect(engine.nativeHost?.mountedStartPosition == 0.0)
        try await waitFor { engine.state == .paused }
        try await engine.reloadAtCurrentPosition()

        let second = try #require(engine.nativeVideoSession)
        #expect(second !== first)
        #expect(second.resumeSnapBackSeconds == nil)
        #expect(second.resolvedInitialStartSeconds == nil)
        #expect(engine.nativeHost?.mountedStartPosition == 0.0)
    }

    @Test("readiness gate, AirPlay watchdog, and subtitle anchors share the snapped mounted start")
    func loadPostMountAnchorsUseMountedStart() throws {
        let text = try engineSource("AetherEngine.swift")
        let loadNativeCall = try #require(text.range(of: "try await loadNative("))
        let tailStart = loadNativeCall.upperBound
        let endMarker = try #require(text.range(of: "return sourceProbe", range: tailStart..<text.endIndex))
        let postLoad = String(text[tailStart..<endMarker.upperBound])

        #expect(postLoad.contains("mountedStart = nativeVideoSession?.resolvedInitialStartSeconds ?? startPosition"))
        let gateCall = try normalizedCall(in: postLoad, startingAt: "runStartupReadinessGate(")
        #expect(gateCall.contains("position: mountedStart ?? 0"))
        #expect(!gateCall.contains("startPosition"))

        let watchdogCall = try normalizedCall(in: postLoad, startingAt: "armAirPlayProgressWatchdog(")
        #expect(watchdogCall.contains("position: mountedStart ?? 0"))
        #expect(!watchdogCall.contains("startPosition"))

        let subtitleCall = try normalizedCall(in: postLoad, startingAt: "applyPreferredSubtitleSelection(")
        #expect(subtitleCall.contains("startAnchor: mountedStart"))
        #expect(!subtitleCall.contains("startPosition"))

        let loadingText = try engineSource("AetherEngine+Loading.swift")
        let eagerReadersCall = try normalizedCall(in: loadingText, startingAt: "startNativeSubtitleReaders(")
        #expect(eagerReadersCall.contains("startAtSeconds: mountStartPosition ?? 0"))
        #expect(!eagerReadersCall.contains("startPosition"))
    }
}
