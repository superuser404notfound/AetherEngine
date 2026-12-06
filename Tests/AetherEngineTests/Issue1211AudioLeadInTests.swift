import Testing
import Foundation
import AetherLibavutil
@testable import AetherEngine

/// AE#1211: AVPlayer reports a segment as held from where BOTH tracks have samples.
///
/// An epoch's first audio packet usually presents a little after its first video frame (up to one
/// audio packet), so the run its opening segment starts reads that much late in `loadedTimeRanges`
/// while the picture sits exactly on the seam. The #418 reading took that for a displacement.
/// Measured with `aetherctl play --picture-probe` on `tc-bframes.mkv` (44.1 kHz) resumed at 33 s, gate
/// at 30.500: FLAC in 4096-sample frames opens its audio at 30.557, AAC at 30.511, and the reading
/// published an axis of -0.057 / -0.011 that the picture did not have. A six-seek session composed it
/// up to 0.136 s behind the picture. With the lead-in taken off, every placement reads as confirmed.
@Suite("AE#1211: an epoch's late audio start is not an axis shift", .timeLimit(.minutes(3)))
struct Issue1211AudioLeadInTests {

    @Test("the producer measures the lead-in from the first audio packet to the first frame")
    func leadInFromSourceTimestamps() {
        let ms = AVRational(num: 1, den: 1000)
        #expect(HLSSegmentProducer.audioLeadInSeconds(
            firstAudioPts: 30557, audioTimeBase: ms, firstVideoPts: 30500, videoTimeBase: ms)
            == 30.557 - 30.5)
        // Audio that starts before the picture leaves the held range on the picture: no lead-in.
        #expect(HLSSegmentProducer.audioLeadInSeconds(
            firstAudioPts: 30480, audioTimeBase: ms, firstVideoPts: 30500, videoTimeBase: ms) == 0)
        // Different time bases: 90 kHz video against 44.1 kHz audio.
        let leadIn = HLSSegmentProducer.audioLeadInSeconds(
            firstAudioPts: 329 * 4096, audioTimeBase: AVRational(num: 1, den: 44100),
            firstVideoPts: 30500 * 90, videoTimeBase: AVRational(num: 1, den: 90000))
        #expect(abs(leadIn - (Double(329 * 4096) / 44100 - 30.5)) < 1e-9)
        #expect(HLSSegmentProducer.audioLeadInSeconds(
            firstAudioPts: Int64.min, audioTimeBase: ms, firstVideoPts: 30500, videoTimeBase: ms) == 0)
    }

    @Test("a placement held from its audio start reads as confirmed, not as a shift")
    func placementReadingTakesTheLeadInOff() {
        // The case line: `seg7 placed on base -0.057s ... AVPlayer holds it from item 30.557s`.
        let before = HLSVideoEngine.placementReading(
            advertisedStart: 30.5, worth: 0, assumedBase: 0, observedItemStart: 30.557)
        #expect(abs((before?.base ?? 0) + 0.057) < 1e-9)
        let after = HLSVideoEngine.placementReading(
            advertisedStart: 30.5, worth: 0, assumedBase: 0, observedItemStart: 30.557,
            audioLeadIn: 0.057)
        #expect(abs(after?.base ?? 1) < 1e-9)
        #expect(abs(after?.residual ?? 1) < 1e-9)
        #expect(abs((after?.seam ?? 0) - 30.5) < 1e-9)
    }

    @Test("a real displacement survives the lead-in")
    func realDisplacementStillReads() {
        // AE#418's geometry: a gate 9 s below its boundary, held 9 s late, plus a FLAC lead-in.
        let reading = HLSVideoEngine.placementReading(
            advertisedStart: 52.0, worth: 0, assumedBase: 0, observedItemStart: 61.057,
            audioLeadIn: 0.057)
        #expect(abs((reading?.base ?? 0) + 9.0) < 1e-9)
    }

    @Test("a landing reading takes the opening segment's lead-in off the held start")
    func landingReadingTakesTheLeadInOff() {
        // A run rebuilt at seg13's own playlist position 75.125, held from 75.182 because its audio
        // starts 57 ms late. Without the lead-in the reading publishes -0.057 against a standing 0.
        let without = HLSVideoEngine.landingAxisReading(
            landingItemSeconds: 84.917, ranges: [(75.182, 119.958)], openingSegmentStart: 75.125,
            worth: 0, assumedBase: -9.0, standingAxis: -9.0)
        #expect(abs((without?.axis ?? 0) + 0.057) < 1e-9)
        let with = HLSVideoEngine.landingAxisReading(
            landingItemSeconds: 84.917, ranges: [(75.182, 119.958)], openingSegmentStart: 75.125,
            worth: 0, assumedBase: -9.0, standingAxis: -9.0, openingAudioLeadIn: 0.057)
        #expect(abs(with?.axis ?? 1) < 1e-9)
        #expect(abs((with?.runStart ?? 0) - 75.125) < 1e-9)
    }

    @Test("the table keeps the lead-in with the epoch that wrote the bytes")
    func tableKeepsTheLeadInWithItsEpoch() {
        var table = EpochAxisTable()
        let placed = EpochAxis(presented: 0, carried: 0, isRecut: false)
        table.record(placed, at: 7)
        // The placement captured its epoch before the audio gate opened.
        #expect(table.openingAudioLeadIn(at: 7, for: placed) == 0)
        table.noteOpeningAudioLeadIn(0.057, at: 7)
        #expect(table.openingAudioLeadIn(at: 7, for: placed) == 0.057)
        // A later epoch at the same index with other bytes does not lend its lead-in.
        let later = EpochAxis(presented: -2.0, carried: 0, isRecut: false)
        table.record(later, at: 7)
        table.noteOpeningAudioLeadIn(0.011, at: 7)
        #expect(table.openingAudioLeadIn(at: 7, for: placed) == 0)
        #expect(table.openingAudioLeadIn(at: 7, for: later) == 0.011)
        // No epoch recorded there: nothing to note.
        table.noteOpeningAudioLeadIn(0.03, at: 3)
        #expect(table.opening(at: 3) == nil)
    }
}
