// A hole in a file's audio is filled with silence rather than left to the fMP4 muxer, which takes a
// sample's duration from the next one's decode time and so wrote the last AAC frame before a 6.4 s hole
// as lasting 6.4 s. It still decoded to 21 ms, and the sound ran ahead of the picture from then on
// (Apple TV 4K, 2nd generation, Matroska file with zeroed clusters). These pin down what counts as a hole.
import Testing
import AetherLibavutil
@testable import AetherEngine

@Suite("Audio hole fill")
struct AudioHoleFillTests {
    private let tb48k = AVRational(num: 1, den: 48000)

    @Test("A hole is filled from the end of the written audio to the next packet")
    func holeSpan() {
        // The fixture's first damaged stretch: audio written to 98.560 s, next packet at 105.899 s.
        let span = HLSSegmentProducer.audioHoleSpan(writtenEnd: 4_730_880, nextDts: 5_083_152, timeBase: tb48k)
        #expect(span?.start == 4_730_880)
        #expect(span?.end == 5_083_152)
    }

    @Test("Millisecond timestamp jitter and a dropped frame are not holes")
    func jitterIsNoHole() {
        // Matroska stores AAC frames on a 1 ms grid: 1056 ticks where 1024 is right.
        #expect(HLSSegmentProducer.audioHoleSpan(writtenEnd: 48000, nextDts: 49056, timeBase: tb48k) == nil)
        // Two frames missing.
        #expect(HLSSegmentProducer.audioHoleSpan(writtenEnd: 48000, nextDts: 50048, timeBase: tb48k) == nil)
    }

    @Test("Overlaps, unknown time bases and impossible spans are left alone")
    func nonsenseIsNoHole() {
        #expect(HLSSegmentProducer.audioHoleSpan(writtenEnd: 96000, nextDts: 48000, timeBase: tb48k) == nil)
        #expect(HLSSegmentProducer.audioHoleSpan(writtenEnd: 0, nextDts: 48000, timeBase: AVRational(num: 1, den: 0)) == nil)
        // Past the tail fill's ten-minute cap: a corrupt timestamp, not a hole worth hours of silence.
        #expect(HLSSegmentProducer.audioHoleSpan(writtenEnd: 0, nextDts: 48000 * 601, timeBase: tb48k) == nil)
    }
}

// Only a stretch both tracks lost is damage. A gap in the audio alone is part of some files (Opus DTX,
// joined files), and skipping it would cut picture that is there.
@Suite("Audio hole verdict")
struct AudioHoleVerdictTests {

    @Test("A video gap over the same stretch makes it damage")
    func videoLostItToo() {
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 98.56, to: 105.9, videoGaps: [(98.6, 106.0)],
                                                    writtenVideoEnd: 106.1, settled: true) == .damage)
        // The gap covers only a sliver of the hole: not the same stretch.
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 98.56, to: 105.9, videoGaps: [(100.0, 100.5)],
                                                    writtenVideoEnd: 107.0, settled: true) == .intact)
    }

    @Test("Video written through the hole makes it an audio-only gap")
    func videoPlayedThrough() {
        // At the hole: the video already reaches into it.
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 10, to: 12, videoGaps: [],
                                                    writtenVideoEnd: 11.9, settled: false) == .intact)
        // Later: a second past the hole without a gap.
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 10, to: 12, videoGaps: [],
                                                    writtenVideoEnd: 13.1, settled: true) == .intact)
    }

    @Test("Video still behind the hole leaves it open")
    func videoLagging() {
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 10, to: 12, videoGaps: [],
                                                    writtenVideoEnd: 10.1, settled: false) == .undecided)
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 10, to: 12, videoGaps: [],
                                                    writtenVideoEnd: 12.5, settled: true) == .undecided)
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 10, to: 12, videoGaps: [],
                                                    writtenVideoEnd: nil, settled: true) == .undecided)
    }
}

// Played through, a filled hole still let the sound and subtitles drift slightly from the picture by
// the fifth damaged stretch of the field file on an Apple TV; a seek past each one, taken when the
// playhead arrives, is the fresh run that kept them together at the folded ones.
@Suite("Skipping a damaged stretch")
struct DamagedStretchSkipTests {

    @Test("Playback resumes at the first plan segment that starts after the hole")
    func resumesAtNextSegment() {
        let starts = stride(from: 1700.0, through: 1740, by: 4).map { $0 }
        // Field file, 28:35: hole 1714.517-1717.568 s, next segment at 1720 s.
        #expect(HLSVideoEngine.resumeSourceSeconds(after: 1717.568, segmentStarts: starts) == 1720)
        // A hole ending on a boundary resumes right there.
        #expect(HLSVideoEngine.resumeSourceSeconds(after: 1716, segmentStarts: starts) == 1716)
        #expect(HLSVideoEngine.resumeSourceSeconds(after: 1741, segmentStarts: starts) == nil)
    }

    @Test("The skip is taken a quarter second before the hole, and only until the resume point")
    func reachedWindow() {
        let stretch = AetherEngine.DamagedStretch(from: 1714.517, resume: 1720)
        #expect(!stretch.reached(atSourceSeconds: 1714.2))
        #expect(stretch.reached(atSourceSeconds: 1714.3))
        #expect(stretch.reached(atSourceSeconds: 1716))
        #expect(!stretch.reached(atSourceSeconds: 1720))
    }

    @Test("A stretch arms again only once the playhead is back before it")
    func rearm() {
        let stretch = AetherEngine.DamagedStretch(from: 1714.517, resume: 1720)
        // A seek that lands short of the resume point is still inside the window, so the skip must not
        // fire twice; a viewer who goes back to before the stretch gets it skipped again.
        #expect(stretch.armingSeconds < stretch.from - AetherEngine.DamagedStretch.leadSeconds)
        #expect(abs(stretch.armingSeconds - (1714.517 - 1.25)) < 1e-9)
    }

    @Test("A fold and an audio hole from one damage make one stretch")
    func overlappingReportsWiden() {
        var stretch = AetherEngine.DamagedStretch(from: 1714.517, resume: 1720)
        #expect(stretch.overlaps(from: 1716, resume: 1724))
        stretch.widen(from: 1716, resume: 1724)
        #expect(stretch.from == 1714.517)
        #expect(stretch.resume == 1724)
        #expect(!stretch.overlaps(from: 1730, resume: 1736))
    }
}
