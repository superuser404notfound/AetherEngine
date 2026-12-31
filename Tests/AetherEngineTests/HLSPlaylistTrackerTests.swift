import XCTest
@testable import AetherEngine

final class HLSPlaylistTrackerTests: XCTestCase {

    private func playlist(sequence: Int, uris: [String], duration: Double = 4) -> HLSMediaPlaylist {
        HLSMediaPlaylist(
            targetDuration: duration,
            mediaSequence: sequence,
            segments: uris.map { HLSMediaSegment(uri: $0, duration: duration, discontinuityBefore: false) },
            hasEndList: false,
            isEncrypted: false,
            hasUnsupportedEncryption: false,
            hasMap: false
        )
    }

    func testPrimesAtLiveEdgeWithCoverageTarget() {
        // 4s segments: the loopback cushion wants 3 x ceil(4 / 1.5) = 9s plus a 4s GOP margin, so
        // 13s; edgeOffset caps the join at three segments.
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        let new = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b", "c", "d", "e", "f"]))
        XCTAssertEqual(new.map(\.uri), ["d", "e", "f"])
        XCTAssertEqual(tracker.stallCount, 0)
    }

    func testPrimeRespectsSegmentCountCapWhenCoverageWantsMore() {
        // 1s segments: 8s coverage would want 8 segments, edgeOffset caps at 3.
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        let new = tracker.newSegments(in: playlist(sequence: 0, uris: ["a", "b", "c", "d", "e", "f"], duration: 1))
        XCTAssertEqual(new.map(\.uri), ["d", "e", "f"])
    }

    func testPrimeCoversUpstreamCadenceForLongSegments() {
        // 12s segments: 1.5 x 12 = 18s covers one upstream gap, but the loopback seals TD 8 and wants
        // 24s + 4s of margin, so the whole three-segment window.
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        let new = tracker.newSegments(in: playlist(sequence: 50, uris: ["a", "b", "c"], duration: 12))
        XCTAssertEqual(new.map(\.uri), ["a", "b", "c"])
    }

    func testPrimeCoversBurstyTenSecondUpstream() {
        // Device-repro shape: 10s segments. 1.5 x 10 = 15s took two segments / 20s, one short of the
        // 21s holdback TD 7 seals (AE#678); 21s + 4s of margin takes three.
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        let new = tracker.newSegments(in: playlist(sequence: 7, uris: ["a", "b", "c", "d"], duration: 10))
        XCTAssertEqual(new.map(\.uri), ["b", "c", "d"])
    }

    func testPrimesAtWindowStartWhenWindowIsShort() {
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        let new = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b"]))
        XCTAssertEqual(new.map(\.uri), ["a", "b"])
    }

    func testReturnsOnlyNewSegmentsOnRefresh() {
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        _ = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b", "c"]))
        let new = tracker.newSegments(in: playlist(sequence: 101, uris: ["b", "c", "d"]))
        XCTAssertEqual(new.map(\.uri), ["d"])
    }

    func testCountsStallsAndResets() {
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        _ = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b", "c"]))
        _ = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b", "c"]))
        XCTAssertEqual(tracker.stallCount, 1)
        _ = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b", "c"]))
        XCTAssertEqual(tracker.stallCount, 2)
        _ = tracker.newSegments(in: playlist(sequence: 101, uris: ["b", "c", "d"]))
        XCTAssertEqual(tracker.stallCount, 0)
    }

    func testWindowSlidePastCursorRejoinsAtEdgeWithDiscontinuity() {
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        _ = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b", "c"]))
        // Window slid past cursor: rejoin at edge with the same depth as a join (three 4s segments).
        let new = tracker.newSegments(in: playlist(sequence: 500, uris: ["x", "y", "z", "w", "v", "u"]))
        XCTAssertEqual(new.map(\.uri), ["w", "v", "u"])
        XCTAssertTrue(new[0].discontinuityBefore, "rejoin must be marked as a discontinuity")
        XCTAssertEqual(new.map(\.isRejoin), [true, false, false], "the seam is the tracker's own, not the playlist's")
    }

    func testADiscontinuityThePlaylistDeclaresIsNotARejoin() {
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        _ = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b", "c"]))
        var refreshed = playlist(sequence: 101, uris: ["b", "c"])
        refreshed = HLSMediaPlaylist(
            targetDuration: 4, mediaSequence: 101,
            segments: refreshed.segments + [HLSMediaSegment(uri: "d", duration: 4, discontinuityBefore: true)],
            hasEndList: false, isEncrypted: false, hasUnsupportedEncryption: false, hasMap: false)
        let new = tracker.newSegments(in: refreshed)
        XCTAssertEqual(new.map(\.uri), ["d"])
        XCTAssertTrue(new[0].discontinuityBefore)
        XCTAssertFalse(new[0].isRejoin)
    }

    // MARK: - #199: MEDIA-SEQUENCE regression (encoder restart / looped test pool)

    func testSequenceResetRejoinsAtEdgeWithDiscontinuityAfterThreshold() {
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        _ = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b", "c"])) // cursor -> 103
        // MSN regressed below the cursor: the old code starved here forever (empty batches
        // until the reader's stall counter went terminal with ingestStalled).
        XCTAssertTrue(tracker.newSegments(in: playlist(sequence: 0, uris: ["x", "y", "z"])).isEmpty)
        XCTAssertTrue(tracker.newSegments(in: playlist(sequence: 0, uris: ["x", "y", "z"])).isEmpty)
        let rejoined = tracker.newSegments(in: playlist(sequence: 0, uris: ["x", "y", "z"]))
        XCTAssertEqual(rejoined.map(\.uri), ["x", "y", "z"], "third consecutive regression rejoins at the new edge")
        XCTAssertTrue(rejoined[0].discontinuityBefore, "reset rejoin must be marked as a discontinuity")
        XCTAssertEqual(rejoined.map(\.isRejoin), [true, false, false])
        // Cursor continues normally on the new sequence axis.
        let next = tracker.newSegments(in: playlist(sequence: 1, uris: ["y", "z", "w"]))
        XCTAssertEqual(next.map(\.uri), ["w"])
    }

    func testSingleStaleRegressionDoesNotRejoin() {
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        _ = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b", "c"])) // cursor -> 103
        // One stale CDN edge serving an older window is not a reset.
        XCTAssertTrue(tracker.newSegments(in: playlist(sequence: 98, uris: ["p", "q", "r"])).isEmpty)
        // Fresh edge resumes: only the genuinely new segment comes back, no discontinuity.
        let new = tracker.newSegments(in: playlist(sequence: 101, uris: ["b", "c", "d"]))
        XCTAssertEqual(new.map(\.uri), ["d"])
        XCTAssertFalse(new[0].discontinuityBefore)
        // A later isolated regression starts counting from zero again.
        XCTAssertTrue(tracker.newSegments(in: playlist(sequence: 99, uris: ["p", "q", "r"])).isEmpty)
        let resumed = tracker.newSegments(in: playlist(sequence: 102, uris: ["c", "d", "e"]))
        XCTAssertEqual(resumed.map(\.uri), ["e"])
    }

    func testSequenceRegressionDoesNotInflateStallCount() {
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        _ = tracker.newSegments(in: playlist(sequence: 100, uris: ["a", "b", "c"]))
        _ = tracker.newSegments(in: playlist(sequence: 0, uris: ["x", "y", "z"]))
        _ = tracker.newSegments(in: playlist(sequence: 0, uris: ["x", "y", "z"]))
        // Regressions are reset evidence, not upstream silence; they must not push the
        // reader's stall counter toward its ingestStalled terminal trip.
        XCTAssertEqual(tracker.stallCount, 0)
    }

    // MARK: - Default join depth

    func testDefaultJoinReachesTheCoverageTargetOnShortSegments() {
        // The case the old count cap of 3 defeated: 1s segments want 8s of coverage, and the cap
        // handed over 3s. Three joined segments finalize only two downstream (the last is still
        // open), one short of the loopback startup cushion, so the join then waited a segment
        // duration in wall clock for content the origin already had.
        var tracker = HLSPlaylistTracker()
        let uris = (0..<12).map { "s\($0)" }
        let new = tracker.newSegments(in: playlist(sequence: 40, uris: uris, duration: 1))
        XCTAssertEqual(new.map(\.uri), ["s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11"])
    }

    func testDefaultJoinLeavesTheOldestSegmentOfADeepWindow() {
        // Eviction margin: the oldest listed segment is the one closest to being dropped, so the
        // burst stops one short of it rather than racing the origin for a 404.
        var tracker = HLSPlaylistTracker()
        let new = tracker.newSegments(
            in: playlist(sequence: 7, uris: ["a", "b", "c", "d", "e", "f", "g", "h"], duration: 1)
        )
        XCTAssertEqual(new.map(\.uri), ["b", "c", "d", "e", "f", "g", "h"])
    }

    func testDefaultJoinTakesAFloorDepthWindowWhole() {
        // Three segments is as shallow as a live window is expected to get, so there is nothing to
        // hold back and the margin does not apply. Byte-identical to the behaviour before the cap
        // was raised, which is what keeps the change invisible to a minimal origin.
        var tracker = HLSPlaylistTracker()
        let new = tracker.newSegments(in: playlist(sequence: 12, uris: ["a", "b", "c"], duration: 1))
        XCTAssertEqual(new.map(\.uri), ["a", "b", "c"])
    }

    func testDefaultJoinCoversTheLoopbackCushionForLongSegments() {
        // AE#678: a 6s provider seals TD 4 downstream, so the first serve wants 12s, and two joined
        // segments finalize only 12s minus the open GOP. The cushion term takes a third.
        var tracker = HLSPlaylistTracker()
        let new = tracker.newSegments(
            in: playlist(sequence: 3, uris: ["a", "b", "c", "d", "e", "f"], duration: 6)
        )
        XCTAssertEqual(new.map(\.uri), ["d", "e", "f"])
    }

    func testLoopbackCushionCoverageIsTheSealedHoldbackPlusAGOP() {
        func coverage(_ durations: [Double]) -> Double {
            HLSPlaylistTracker.loopbackCushionCoverageSeconds(segments: durations.enumerated().map {
                HLSMediaSegment(uri: "s\($0.offset)", duration: $0.element, discontinuityBefore: false)
            })
        }
        XCTAssertEqual(coverage([10, 10, 10]), 25)       // TD 7, 21s holdback, 4s margin
        XCTAssertEqual(coverage([12, 13.5, 12]), 31)     // TD 9 from the longest, 27s + 4s
        XCTAssertEqual(coverage([2, 2, 2]), 8)           // TD 2, 6s + a 2s GOP bounded by the segment
        XCTAssertEqual(coverage([1, 1, 1]), 4)           // below the 8s floor, which then decides
        XCTAssertEqual(coverage([]), 0)
    }

    // audit NET-3: a MEDIA-SEQUENCE the parser somehow let through near Int.max used to trap
    // `mediaSequence + segments.count` here. `&+`/`&-` compute mod 2^64, so relative distances
    // (and therefore which segments are new) come out the same as at a small sequence number.
    func testDoesNotTrapOnMediaSequenceNearIntMax() {
        var tracker = HLSPlaylistTracker(edgeOffset: 3, minJoinCoverageSeconds: 8)
        let new = tracker.newSegments(in: playlist(sequence: Int.max - 1, uris: ["a", "b", "c"]))
        XCTAssertEqual(new.map(\.uri), ["a", "b", "c"])
    }

    func testJoinSegmentLimitAppliesTheMarginOnlyBelowTheCap() {
        XCTAssertEqual(HLSPlaylistTracker.joinSegmentLimit(edgeOffset: 8, windowSegmentCount: 3), 8)
        XCTAssertEqual(HLSPlaylistTracker.joinSegmentLimit(edgeOffset: 8, windowSegmentCount: 4), 3)
        XCTAssertEqual(HLSPlaylistTracker.joinSegmentLimit(edgeOffset: 8, windowSegmentCount: 9), 8)
        XCTAssertEqual(HLSPlaylistTracker.joinSegmentLimit(edgeOffset: 8, windowSegmentCount: 20), 8)
    }

    /// Segments of 6.5 s and 1.6 s in turn: behind the short one the list is polled every second, and the
    /// long one takes more than seven polls to appear.
    func testAShortLastSegmentDoesNotSpendTheStallLimitWhileALongOneIsWritten() {
        let mixed = [6.5, 1.6, 6.5, 1.6]
        XCTAssertFalse(HLSPlaylistTracker.stallIsTerminal(
            stallCount: 7, limit: 6, refreshInterval: 1, segmentDurations: mixed, targetDuration: 7))
        XCTAssertFalse(HLSPlaylistTracker.stallIsTerminal(
            stallCount: 20, limit: 6, refreshInterval: 1, segmentDurations: mixed, targetDuration: 7))
        XCTAssertTrue(HLSPlaylistTracker.stallIsTerminal(
            stallCount: 21, limit: 6, refreshInterval: 1, segmentDurations: mixed, targetDuration: 7))
    }

    /// 2 s segments cut out of 6 s ones: three are listed together, then nothing for 6 s.
    func testAnUpstreamThatListsSeveralAtATimeIsWaitedForByTheBatch() {
        func ends(at count: Int, growth: Double) -> Bool {
            HLSPlaylistTracker.stallIsTerminal(
                stallCount: count, limit: 6, refreshInterval: 1, segmentDurations: [2, 2, 2], targetDuration: 2,
                growthSeconds: growth)
        }
        XCTAssertTrue(ends(at: 7, growth: 2))
        XCTAssertFalse(ends(at: 18, growth: 6))
        XCTAssertTrue(ends(at: 19, growth: 6))
    }

    func testTheRhythmIsAssumedUntilThreeGrowthsAreKnownThenLearnt() {
        var tracker = HLSPlaylistTracker(edgeOffset: 8, minJoinCoverageSeconds: 8)
        let uris = (0..<60).map { "s\($0)" }
        func read(_ listed: Int) -> Double {
            for _ in 0..<2 {
                _ = tracker.newSegments(in: playlist(sequence: 0, uris: Array(uris.prefix(listed)), duration: 2))
            }
            return tracker.listedAtATime
        }
        XCTAssertEqual(read(4), 6, "the depth of a join says nothing about the rhythm")
        XCTAssertEqual(read(5), 6, "one segment at the end of a batch does not either")
        XCTAssertEqual(read(9), 8)
        XCTAssertEqual(read(10), 8)
        XCTAssertEqual(read(11), 8)
        XCTAssertEqual(read(12), 2, "the batch of four is forgotten")
        XCTAssertEqual(read(42), 10, "a catch-up after an outage is no rhythm")
    }

    func testListedOneByOneTheRhythmIsTheSegmentAgain() {
        var tracker = HLSPlaylistTracker(edgeOffset: 8, minJoinCoverageSeconds: 8)
        let uris = (0..<12).map { "s\($0)" }
        for listed in [4, 4, 7, 7, 8, 8, 9, 9, 10] {
            _ = tracker.newSegments(in: playlist(sequence: 0, uris: Array(uris.prefix(listed)), duration: 2))
        }
        XCTAssertEqual(tracker.listedAtATime, 2)
        XCTAssertTrue(HLSPlaylistTracker.stallIsTerminal(
            stallCount: 7, limit: 6, refreshInterval: 1, segmentDurations: [2, 2], targetDuration: 2,
            growthSeconds: tracker.listedAtATime))
    }

    /// The reader refreshes at once after a batch, so it can see the three segments of one batch one by one.
    func testABatchListedPieceByPieceIsOneGrowth() {
        var tracker = HLSPlaylistTracker(edgeOffset: 8, minJoinCoverageSeconds: 8)
        let uris = (0..<16).map { "s\($0)" }
        for listed in [4, 4, 5, 6, 7, 7, 8, 9, 10, 10, 11, 12, 13, 13] {
            _ = tracker.newSegments(in: playlist(sequence: 0, uris: Array(uris.prefix(listed)), duration: 2))
        }
        XCTAssertEqual(tracker.listedAtATime, 6)
    }

    func testSegmentsOfOneLengthKeepThePlainStallCount() {
        for (interval, duration, target) in [(1.0, 1.0, 1.0), (1.0, 2.0, 7.0), (3.0, 6.0, 6.0), (6.0, 20.0, 20.0)] {
            let durations = [duration, duration, duration]
            XCTAssertFalse(HLSPlaylistTracker.stallIsTerminal(
                stallCount: 6, limit: 6, refreshInterval: interval, segmentDurations: durations, targetDuration: target))
            XCTAssertTrue(HLSPlaylistTracker.stallIsTerminal(
                stallCount: 7, limit: 6, refreshInterval: interval, segmentDurations: durations, targetDuration: target))
        }
    }
}
