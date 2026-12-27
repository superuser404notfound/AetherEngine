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
                                                    videoReached: 106.1, settled: true) == .damage)
        // The gap covers only a sliver of the hole: not the same stretch.
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 98.56, to: 105.9, videoGaps: [(100.0, 100.5)],
                                                    videoReached: 107.0, settled: true) == .intact)
    }

    @Test("Video written through the hole makes it an audio-only gap")
    func videoPlayedThrough() {
        // At the hole: the video already reaches into it.
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 10, to: 12, videoGaps: [],
                                                    videoReached: 11.9, settled: false) == .intact)
        // Later: a second past the hole without a gap.
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 10, to: 12, videoGaps: [],
                                                    videoReached: 13.1, settled: true) == .intact)
    }

    @Test("Video still behind the hole leaves it open")
    func videoLagging() {
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 10, to: 12, videoGaps: [],
                                                    videoReached: 10.1, settled: false) == .undecided)
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 10, to: 12, videoGaps: [],
                                                    videoReached: 12.5, settled: true) == .undecided)
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 10, to: 12, videoGaps: [],
                                                    videoReached: nil, settled: true) == .undecided)
    }
}

// The video's own gaps, measured on decode times. The frame before a gap is written as lasting the whole
// gap (a fragment cannot leave one), so the written end hid every gap below 10 s, and a stretch the video
// lost too read as one it played through: the audio hole went unfilled and no skip armed.
@Suite("Video gaps in the written video")
struct VideoGapTests {
    private let tb90k = AVRational(num: 1, den: 90000)

    @Test("A jump between two decode times is a gap, whatever duration the frame before it was given")
    func gapBetweenDecodeTimes() {
        // 24 fps, then the 6.0 s to 8.042 s stretch is missing.
        let gap = MP4SegmentMuxer.videoGap(previousDts: 538_500, dts: 723_780, timeBase: tb90k)
        #expect(gap?.start == 538_500)
        #expect(gap?.end == 723_780)
    }

    @Test("Consecutive frames, a slow frame rate and a missing first sample are no gap")
    func noGap() {
        #expect(MP4SegmentMuxer.videoGap(previousDts: 0, dts: 3750, timeBase: tb90k) == nil)
        // 5 fps: 0.2 s per frame.
        #expect(MP4SegmentMuxer.videoGap(previousDts: 0, dts: 18_000, timeBase: tb90k) == nil)
        #expect(MP4SegmentMuxer.videoGap(previousDts: Int64.min, dts: 723_780, timeBase: tb90k) == nil)
        #expect(MP4SegmentMuxer.videoGap(previousDts: 0, dts: Int64.min, timeBase: tb90k) == nil)
    }

    @Test("A frame whose container duration covers the step is held on purpose, not a gap")
    func declaredHold() {
        let tb = AVRational(num: 1, den: 1000)
        // A 3 s still in a variable frame rate file, duration stated (MP4, Matroska BlockDuration).
        #expect(HLSSegmentProducer.declaresHold(existingDuration: 3000, dts: 10_000, nextDts: 13_000, timeBase: tb))
        // Matroska DefaultDuration of one frame before a lost stretch.
        #expect(!HLSSegmentProducer.declaresHold(existingDuration: 42, dts: 5958, nextDts: 8042, timeBase: tb))
        // No stated duration: nothing to tell a still from a loss.
        #expect(!HLSSegmentProducer.declaresHold(existingDuration: 0, dts: 10_000, nextDts: 13_000, timeBase: tb))
        #expect(!HLSSegmentProducer.declaresHold(existingDuration: 3000, dts: 10_000, nextDts: nil, timeBase: tb))
    }

    @Test("At the hole, the frame held across it does not count as video inside it")
    func heldFrameIsNotPlayedThrough() {
        // The frame before the gap starts at 5.958 s; written as lasting to 8.042 s, it used to make
        // the hole read as played through.
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 6.0, to: 8.0, videoGaps: [],
                                                    videoReached: 5.958, settled: false) == .undecided)
        #expect(HLSSegmentProducer.audioHoleVerdict(from: 6.0, to: 8.0, videoGaps: [(5.958, 8.042)],
                                                    videoReached: 8.042, settled: true) == .damage)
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

    @Test("Playback resumes at the keyframe the picture comes back on, not a segment later")
    func resumesWhereThePictureIsBack() {
        func resume(_ back: Double, _ end: Double, _ keyframes: [Double], _ starts: [Double]) -> Double? {
            HLSVideoEngine.resumeSourceSeconds(pictureBack: back, holeEnd: end, keyframes: keyframes,
                                               segmentStarts: starts)
        }
        // The keyframe at 14.348 follows the one before it too closely to open a plan segment.
        #expect(resume(14.348, 14.390, [8.008, 12.012, 14.348, 18.352], [8.008, 12.012, 18.352]) == 14.348)
        // A plan start 42 ms before the sound is back.
        #expect(resume(28.696, 28.738, [26.360, 28.696, 32.700], [26.360, 28.696, 32.700]) == 28.696)
        // The damage took the keyframe: the next one, never one inside the hole.
        #expect(resume(1717.4, 1717.568, [1712, 1716, 1718, 1720], [1712, 1716, 1720]) == 1718)
        // No index, and an index that ends before the hole.
        #expect(resume(1717.4, 1717.568, [], [1716, 1720]) == 1720)
        #expect(resume(1717.4, 1717.568, [1712], [1716, 1720]) == 1720)
        #expect(resume(1741, 1741, [1712], [1716, 1720]) == nil)
    }

    @Test("Only a keyframe behind a gap counts, not one written just before it")
    func keyframeBehindGap() {
        let tb = AVRational(num: 1, den: 1000)
        // The last picture before the damage is a keyframe; the next one is lost with the damage.
        #expect(!MP4SegmentMuxer.startsBehindGap(pts: 13_430, latestStart: 13_388, timeBase: tb))
        #expect(MP4SegmentMuxer.startsBehindGap(pts: 14_348, latestStart: 13_347, timeBase: tb))
        #expect(!MP4SegmentMuxer.startsBehindGap(pts: 0, latestStart: Int64.min, timeBase: tb))
        #expect(HLSSegmentProducer.pictureBack(from: 13.109, to: 14.369, videoGaps: [(13.347, 14.514)],
                                               keyframes: []) == 14.514)
    }

    @Test("The picture is back on the keyframe written across the gap, else at the gap's end")
    func pictureBack() {
        func back(_ gaps: [(Double, Double)], _ keyframes: [Double]) -> Double {
            HLSSegmentProducer.pictureBack(from: 13.109, to: 14.369, videoGaps: gaps, keyframes: keyframes)
        }
        // Matroska: the keyframe at 14.348 carries a decode time from before the gap, so the gap is
        // measured to the frame after it.
        #expect(back([(6, 7), (13.4, 14.514)], [8.008, 12.012, 14.348]) == 14.348)
        #expect(back([(13.347, 14.348)], [12.012, 14.348]) == 14.348)
        // The damage took the keyframe.
        #expect(back([(13.4, 14.514)], [8.008, 12.012]) == 14.514)
        #expect(back([(6, 7)], [12.012]) == 14.369)
        // A few frames survived in the middle of the damage.
        #expect(back([(13.1, 13.8), (13.9, 14.3)], [13.8]) == 14.3)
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
