import Testing
import AetherLibavutil
@testable import AetherEngine

@Suite("AE#550 (the cue prewarm may not run where a seek is a linear read)")
struct Issue550CuePrewarmPolicyTests {

    @Test("an ordinary seekable source prewarms, which is what loads the index")
    func seekableSourcePrewarms() {
        #expect(HLSVideoEngine.cuePrewarmMayRun(hasSegmentedReader: false, isSourceSeekable: true))
    }

    @Test("a forward-only source does not: the prefix the seek would read is the producer's only pass")
    func forwardOnlySourceDoesNotPrewarm() {
        #expect(!HLSVideoEngine.cuePrewarmMayRun(hasSegmentedReader: false, isSourceSeekable: false))
    }

    @Test("a DASH source does not (AE#1075): its virtual MP4 is fragmented, so there is no stss to load")
    func dashSourceDoesNotPrewarm() {
        #expect(!HLSVideoEngine.cuePrewarmMayRun(hasSegmentedReader: false, isSourceSeekable: true, isDASHSource: true))
        #expect(HLSVideoEngine.cuePrewarmMayRun(hasSegmentedReader: false, isSourceSeekable: true, isDASHSource: false))
    }

    @Test("a segmented reader keeps its own AE#268 exemption, seekable or not")
    func segmentedReaderNeverPrewarms() {
        #expect(!HLSVideoEngine.cuePrewarmMayRun(hasSegmentedReader: true, isSourceSeekable: true))
        #expect(!HLSVideoEngine.cuePrewarmMayRun(hasSegmentedReader: true, isSourceSeekable: false))
    }

    @Test("only a container that reads its index on the first seek is prewarmed")
    func prewarmOnlyWhereASeekLoadsTheIndex() {
        #expect(HLSVideoEngine.cuePrewarmCanLoadIndex(containerFormatName: "matroska,webm", isDiscSource: false))
        #expect(HLSVideoEngine.cuePrewarmCanLoadIndex(containerFormatName: "asf", isDiscSource: false))
        // The stss is read at open; MPEG-TS has no index a seek could load.
        #expect(!HLSVideoEngine.cuePrewarmCanLoadIndex(containerFormatName: "mov,mp4,m4a,3gp,3g2,mj2",
                                                       isDiscSource: false))
        #expect(!HLSVideoEngine.cuePrewarmCanLoadIndex(containerFormatName: "mpegts", isDiscSource: false))
        #expect(!HLSVideoEngine.cuePrewarmCanLoadIndex(containerFormatName: nil, isDiscSource: false))
        #expect(!HLSVideoEngine.cuePrewarmCanLoadIndex(containerFormatName: "matroska,webm", isDiscSource: true))
    }

    @Test("an index the open already read to the end skips the prewarm; one that stops short does not")
    func prewarmSkippedOnlyForAnIndexCompleteAtOpen() {
        let tb = AVRational(num: 1, den: 1000)
        // Cues before the clusters: a keyframe every 2 s to the end of a 120 s title.
        let full = stride(from: Int64(0), through: 118_000, by: 2000).map { $0 }
        #expect(HLSVideoEngine.keyframeIndexIsCompleteAtOpen(
            keyframes: full, videoTimeBase: tb, sourceDurationSeconds: 120))
        // A 50 s title whose stream-info scan read the first 12 s. The plan's own check takes it
        // (38 s short is inside its 60 s tail rule), so only the stricter rule keeps the prewarm.
        let head = stride(from: Int64(0), through: 12_000, by: 2000).map { $0 }
        #expect(HLSVideoEngine.keyframeIndexIsTrustworthy(
            keyframes: head, videoTimeBase: tb, sourceDurationSeconds: 50))
        #expect(!HLSVideoEngine.keyframeIndexIsCompleteAtOpen(
            keyframes: head, videoTimeBase: tb, sourceDurationSeconds: 50))
    }

    @Test("cue prewarm aims just past the first indexed keyframe, or 1 ms when none is indexed")
    func prewarmTargetAccountsForDelayedStart() {
        let tb = AVRational(num: 1, den: 1000)
        #expect(HLSVideoEngine.cuePrewarmTarget(openKeyframes: [], videoTimeBase: tb) == 0.001)
        #expect(HLSVideoEngine.cuePrewarmTarget(openKeyframes: [0, 2000], videoTimeBase: tb) == 0.001)
        #expect(HLSVideoEngine.cuePrewarmTarget(openKeyframes: [80, 2080], videoTimeBase: tb) == 0.081)
        #expect(HLSVideoEngine.cuePrewarmTarget(openKeyframes: [10_000, 12_000], videoTimeBase: tb) == 10.001)
    }

    @Test("DASH random-access points thin to the minimum length, never off a declared SAP (AE#1075)")
    func dashCoalescing() {
        // The irregular-GOP fixture's first SAPs: the absolute hls rule kept 49.75 -> 52.0 (2.25 s),
        // whose keyframe the audio lead pushed into the next segment.
        let saps = [0, 5.25, 10.75, 19.75, 21.25, 29.75, 34.25, 41.25, 49.75, 52.0, 60.5]
        let kept = HLSVideoEngine.coalescedRandomAccessStarts(saps, minimumSeconds: 4.51)
        #expect(kept == [0, 5.25, 10.75, 19.75, 29.75, 41.25, 49.75, 60.5])
        #expect(Set(kept).isSubset(of: Set(saps)))
        #expect(zip(kept, kept.dropFirst()).allSatisfy { $1 - $0 >= 4.51 })
        #expect(HLSVideoEngine.coalescedRandomAccessStarts([1, 2], minimumSeconds: 4).isEmpty)
    }

    @Test("the DASH minimum is the target length, or the audio lead plus the boundary backoff when longer")
    func dashMinimumSegment() {
        #expect(HLSVideoEngine.dashMinimumSegmentSeconds(interleaveLeadSeconds: 2) == HLSVideoEngine.targetSegmentDuration)
        #expect(HLSVideoEngine.dashMinimumSegmentSeconds(interleaveLeadSeconds: 10) == 10.5)
    }
}
