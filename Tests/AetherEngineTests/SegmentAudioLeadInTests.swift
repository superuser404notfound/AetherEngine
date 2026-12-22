import Testing
import Foundation
import AetherLibavutil
@testable import AetherEngine

/// AE#1211: AVPlayer reports a segment as held from where BOTH tracks have samples.
///
/// A segment's first audio packet usually presents a little after its first video frame (up to one
/// audio packet), so a run that opens on it reads that much late in `loadedTimeRanges`
/// while the picture sits exactly on the seam. The #418 reading took that for a displacement.
/// Measured with `aetherctl play --picture-probe` on `tc-bframes.mkv` (44.1 kHz) resumed at 33 s, gate
/// at 30.500: FLAC in 4096-sample frames opens its audio at 30.557, AAC at 30.511, and the reading
/// published an axis of -0.057 / -0.011 that the picture did not have. A six-seek session composed it
/// up to 0.136 s behind the picture. With the lead-in taken off, every placement reads as confirmed.
///
/// Every stored segment has one, not only an epoch's first: audio is routed to a segment by its own
/// timestamp, so a run AVPlayer rebuilds at a segment cut inside an epoch (the #481 landing) opens
/// up to one audio packet past its boundary too.
@Suite("Segment audio lead-in: a run's late audio start is not an axis shift", .timeLimit(.minutes(3)))
struct SegmentAudioLeadInTests {

    @Test("AE#1211: the muxer measures each segment's lead-in from its first audio to its first frame")
    func leadInFromSegmentTimestamps() {
        let ms = AVRational(num: 1, den: 1000)
        #expect(abs(MP4SegmentMuxer.heldStartOffsetSeconds(
            videoStartPts: 30500, videoTimeBase: ms, audioStartPts: 30557, audioTimeBase: ms)
            - 0.057) < 1e-9)
        // Audio that starts before the picture leaves the held range on the picture: no lead-in.
        #expect(MP4SegmentMuxer.heldStartOffsetSeconds(
            videoStartPts: 30500, videoTimeBase: ms, audioStartPts: 30480, audioTimeBase: ms) == 0)
        // Each track in its own time base: 90 kHz video against 44.1 kHz audio.
        let leadIn = MP4SegmentMuxer.heldStartOffsetSeconds(
            videoStartPts: 30500 * 90, videoTimeBase: AVRational(num: 1, den: 90000),
            audioStartPts: 329 * 4096, audioTimeBase: AVRational(num: 1, den: 44100))
        #expect(abs(leadIn - (Double(329 * 4096) / 44100 - 30.5)) < 1e-9)
        // A segment without audio or without video has nothing to take off.
        #expect(MP4SegmentMuxer.heldStartOffsetSeconds(
            videoStartPts: 30500, videoTimeBase: ms, audioStartPts: Int64.min, audioTimeBase: ms) == 0)
        #expect(MP4SegmentMuxer.heldStartOffsetSeconds(
            videoStartPts: Int64.min, videoTimeBase: ms, audioStartPts: 30557, audioTimeBase: ms) == 0)
    }

    @Test("AE#1319: an open GOP's leading pictures are measured from the keyframe, not as its start")
    func leadingPicturesCountFromTheKeyframe() {
        let ms = AVRational(num: 1, den: 1000)
        func offset(audio: Int64) -> Double {
            MP4SegmentMuxer.heldStartOffsetSeconds(
                videoStartPts: 4000, openingSyncPts: 4167, videoTimeBase: ms,
                audioStartPts: audio, audioTimeBase: ms)
        }
        // Held from the first leading picture when the audio is there too, or when there is none.
        #expect(abs(offset(audio: 3990) + 0.167) < 1e-9)
        #expect(abs(offset(audio: .min) + 0.167) < 1e-9)
        // Audio that starts among the leading pictures, and after the keyframe.
        #expect(abs(offset(audio: 4100) + 0.067) < 1e-9)
        #expect(abs(offset(audio: 4200) - 0.033) < 1e-9)
    }

    @Test("AE#1319: a run held from its leading pictures reads as confirmed, in both readings")
    func leadingPicturesAreNotAShift() {
        // The case line: `AVPlayer holds it from item 4.000s` against an advertised 4.167.
        let placement = HLSVideoEngine.placementReading(
            advertisedStart: 4.167, worth: 0, assumedBase: 0, observedItemStart: 4.0,
            heldStartOffset: -0.167)
        #expect(abs(placement?.base ?? 1) < 1e-9)
        // The reporter's numbers: leading pictures from 140.140, audio from 140.392, keyframe 140.265.
        let ms = AVRational(num: 1, den: 1000)
        let offset = MP4SegmentMuxer.heldStartOffsetSeconds(
            videoStartPts: 140_140, openingSyncPts: 140_265, videoTimeBase: ms,
            audioStartPts: 140_392, audioTimeBase: ms)
        let reported = HLSVideoEngine.placementReading(
            advertisedStart: 140.265, worth: 0, assumedBase: 0, observedItemStart: 140.392,
            heldStartOffset: offset)
        #expect(abs(reported?.base ?? 1) < 1e-9)
        let landing = HLSVideoEngine.landingAxisReading(
            landingItemSeconds: 84.917, ranges: [(74.958, 119.958)], openingSegmentStart: 75.125,
            worth: 0, assumedBase: -9.0, standingAxis: -9.0, openingHeldStartOffset: -0.167)
        #expect(abs(landing?.axis ?? 1) < 1e-9)
    }

    @Test("AE#1211: a placement held from its audio start reads as confirmed, not as a shift")
    func placementReadingTakesTheLeadInOff() {
        // The case line: `seg7 placed on base -0.057s ... AVPlayer holds it from item 30.557s`.
        let before = HLSVideoEngine.placementReading(
            advertisedStart: 30.5, worth: 0, assumedBase: 0, observedItemStart: 30.557)
        #expect(abs((before?.base ?? 0) + 0.057) < 1e-9)
        let after = HLSVideoEngine.placementReading(
            advertisedStart: 30.5, worth: 0, assumedBase: 0, observedItemStart: 30.557,
            heldStartOffset: 0.057)
        #expect(abs(after?.base ?? 1) < 1e-9)
        #expect(abs(after?.residual ?? 1) < 1e-9)
        #expect(abs((after?.seam ?? 0) - 30.5) < 1e-9)
    }

    @Test("AE#1211: a real displacement survives the lead-in")
    func realDisplacementStillReads() {
        // AE#418's geometry: a gate 9 s below its boundary, held 9 s late, plus a FLAC lead-in.
        let reading = HLSVideoEngine.placementReading(
            advertisedStart: 52.0, worth: 0, assumedBase: 0, observedItemStart: 61.057,
            heldStartOffset: 0.057)
        #expect(abs((reading?.base ?? 0) + 9.0) < 1e-9)
    }

    @Test("AE#1211: a landing reading takes the opening segment's lead-in off the held start")
    func landingReadingTakesTheLeadInOff() {
        // A run rebuilt at seg13's own playlist position 75.125, held from 75.182 because its audio
        // starts 57 ms late. Without the lead-in the reading publishes -0.057 against a standing 0.
        let without = HLSVideoEngine.landingAxisReading(
            landingItemSeconds: 84.917, ranges: [(75.182, 119.958)], openingSegmentStart: 75.125,
            worth: 0, assumedBase: -9.0, standingAxis: -9.0)
        #expect(abs((without?.axis ?? 0) + 0.057) < 1e-9)
        let with = HLSVideoEngine.landingAxisReading(
            landingItemSeconds: 84.917, ranges: [(75.182, 119.958)], openingSegmentStart: 75.125,
            worth: 0, assumedBase: -9.0, standingAxis: -9.0, openingHeldStartOffset: 0.057)
        #expect(abs(with?.axis ?? 1) < 1e-9)
        #expect(abs((with?.runStart ?? 0) - 75.125) < 1e-9)
    }

    // MARK: - The cache keeps the lead-in with the bytes it describes

    private let axis = SegmentLineage.Axis(videoShiftPts: 0, audioShiftPts: 0, audioDelaySeconds: 0)

    private func scratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-lead-in-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func adopt(_ cache: SegmentCache, _ index: Int, in dir: URL,
                       lineage: SegmentLineage?) throws {
        let staging = dir.appendingPathComponent("staging-\(index)-\(UUID().uuidString)")
        try Data(repeating: UInt8(index & 0xff), count: 64).write(to: staging)
        #expect(cache.adopt(index: index, stagingPath: staging, byteCount: 64, lineage: lineage))
    }

    @Test("AE#1211: a stored segment answers its lead-in, a re-adoption replaces it")
    func cacheAnswersTheStoredBytes() throws {
        let base = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let cache = SegmentCache(retentionBudgetBytes: 1 << 30, baseDirectory: base)
        defer { cache.close() }
        cache.setInit(Data("init".utf8))
        #expect(cache.heldStartOffset(7) == nil)
        try adopt(cache, 7, in: base,
                  lineage: SegmentLineage(axis: axis, opensEpoch: true, heldStartOffsetSeconds: 0.057))
        #expect(cache.heldStartOffset(7) == 0.057)
        // Another producer's bytes at the same index carry their own value, or none at all.
        try adopt(cache, 7, in: base,
                  lineage: SegmentLineage(axis: axis, opensEpoch: false, heldStartOffsetSeconds: 0.011))
        #expect(cache.heldStartOffset(7) == 0.011)
        try adopt(cache, 7, in: base, lineage: nil)
        #expect(cache.heldStartOffset(7) == nil)
    }

    @Test("AE#1211: parked segments keep their lead-in across a stop, so a Resume reads it")
    func parkedSegmentsKeepTheirLeadIn() throws {
        let base = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let old = SegmentCache(retentionBudgetBytes: 1 << 30, baseDirectory: base)
        old.setInit(Data("init".utf8))
        try adopt(old, 10, in: base,
                  lineage: SegmentLineage(axis: axis, opensEpoch: true, heldStartOffsetSeconds: 0.078))
        for index in 11...20 {
            try adopt(old, index, in: base, lineage: SegmentLineage(
                axis: axis, opensEpoch: false, heldStartOffsetSeconds: Double(index) / 1000))
        }
        let parkedDir = base.appendingPathComponent("parked", isDirectory: true)
        try FileManager.default.createDirectory(at: parkedDir, withIntermediateDirectories: true)
        let parked = try #require(old.detachForParking(into: parkedDir))
        old.close()
        let new = SegmentCache(retentionBudgetBytes: 1 << 30, baseDirectory: base)
        defer { new.close() }
        new.adoptParked(parked, below: 21)
        #expect(new.heldStartOffset(10) == 0.078)
        #expect(new.heldStartOffset(15) == 0.015)
        // The lead-in is a fact about the bytes, not about the run: differing values stay one run.
        #expect(new.keepableResidentRun(from: 11, axis: axis) == .init(frontier: 20, breaker: nil))
    }
}
