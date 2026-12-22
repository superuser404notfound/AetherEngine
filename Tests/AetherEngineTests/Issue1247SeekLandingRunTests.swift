import Testing
import Foundation
@testable import AetherEngine

/// AE#1247: after an exact seek AVPlayer first reports a loaded range that opens at the seek target,
/// and only later fills it in down to the segment's start. Measured on `tc-bframes.mkv`, seg24 at
/// 99.500 with 21 ms of audio lead-in: a seek to 99.7 reads `holds it from item 99.700s` on the
/// first sample, a seek to 100.3 waits and reads 99.521. A run that opens at the seek target is the
/// request, not the placement.
@Suite("AE#1247: a run opened at the seek target is not a placement", .timeLimit(.minutes(3)))
struct Issue1247SeekLandingRunTests {

    @Test("a run that opens at the seek landing is not read as the placement")
    func runAtTheLandingIsSkipped() {
        #expect(HLSVideoEngine.placementRunStart(
            ranges: [(99.7, 107.6)], predictedSeam: 99.5, seekLanding: 99.7) == nil)
        #expect(HLSVideoEngine.placementRunStart(
            ranges: [(100.0, 107.6)], predictedSeam: 99.5, rawSeam: 99.5, seekLanding: 100.0) == nil)
    }

    @Test("the backfilled run is read once AVPlayer reaches below the landing")
    func backfilledRunIsRead() {
        let run = HLSVideoEngine.placementRunStart(
            ranges: [(99.521, 107.6)], predictedSeam: 99.5, seekLanding: 99.7)
        #expect(run?.start == 99.521)
        #expect(run?.source == .ownRun)
    }

    @Test("a landing on the seam itself still reads")
    func landingOnTheSeamReads() {
        let run = HLSVideoEngine.placementRunStart(
            ranges: [(99.5, 107.6)], predictedSeam: 99.5, seekLanding: 99.5)
        #expect(run?.start == 99.5)
    }

    @Test("without a seek landing nothing changes")
    func noLandingKeepsTheOldReading() {
        let run = HLSVideoEngine.placementRunStart(ranges: [(99.7, 107.6)], predictedSeam: 99.5)
        #expect(run?.start == 99.7)
    }

    @Test("the landing reading waits for the backfill too")
    func landingReadingSkipsTheRunAtTheLanding() {
        #expect(HLSVideoEngine.landingAxisReading(
            landingItemSeconds: 100.0,
            ranges: [(100.0, 107.6)],
            openingSegmentStart: 99.5,
            worth: 0,
            assumedBase: -9.0,
            standingAxis: -9.0) == nil)
        let backfilled = HLSVideoEngine.landingAxisReading(
            landingItemSeconds: 100.0,
            ranges: [(99.521, 107.6)],
            openingSegmentStart: 99.5,
            worth: 0,
            assumedBase: -9.0,
            standingAxis: -9.0,
            openingHeldStartOffset: 0.021)
        #expect(backfilled.map { abs($0.axis) < 0.000_001 } == true)
    }

    @Test("a run opened at the landing still counts as holding the segment")
    func runAtTheLandingHoldsTheSegment() {
        #expect(HLSVideoEngine.placementIsHeld(
            ranges: [(99.7, 107.6)], seam: 99.5, seekLanding: 99.7))
        #expect(!HLSVideoEngine.placementIsHeld(ranges: [(99.7, 107.6)], seam: 99.5))
        #expect(!HLSVideoEngine.placementIsHeld(
            ranges: [(99.7, 107.6)], seam: 99.5, seekLanding: 37.0))
    }

    @Test("on a timeline that carries an axis, a landing on the playlist position is not a rebuilt reading")
    func landingOnTheRawSeamIsSkipped() {
        // Axis -9: the segment's playlist position 99.5 is predicted at 108.5. A seek exactly to 99.5
        // opens a run there that only echoes the request.
        #expect(HLSVideoEngine.placementRunStart(
            ranges: [(99.5, 104.0)], predictedSeam: 108.5, rawSeam: 99.5, seekLanding: 99.5) == nil)
        let rebuilt = HLSVideoEngine.placementRunStart(
            ranges: [(99.5, 104.0)], predictedSeam: 108.5, rawSeam: 99.5, seekLanding: 101.0)
        #expect(rebuilt?.source == .rebuiltTimeline)
    }

    @Test("a run at a landing below the seam does not hold the segment")
    func landingBelowTheSeamIsNotHeld() {
        #expect(!HLSVideoEngine.placementIsHeld(
            ranges: [(99.2, 99.45)], seam: 99.5, seekLanding: 99.2))
    }
}
