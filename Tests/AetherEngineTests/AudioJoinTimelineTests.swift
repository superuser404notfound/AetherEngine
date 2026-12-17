import Testing
@testable import AetherEngine

@Suite("Audio join timeline (AE#1288)")
struct AudioJoinTimelineTests {

    @Test("the next item's first sample lands on the last enqueued end", .timeLimit(.minutes(3)))
    func boundaryAndOffset() {
        let timeline = AudioJoinTimeline.make(lastEnqueuedEnd: 180.0, nextFirstPTS: 0.0)
        #expect(timeline.boundarySeconds == 180.0)
        #expect(timeline.ptsOffsetSeconds == 180.0)
    }

    @Test("a negative first timestamp (pre-skip) widens the offset, not the boundary", .timeLimit(.minutes(3)))
    func preSkipOffset() {
        let timeline = AudioJoinTimeline.make(lastEnqueuedEnd: 180.0, nextFirstPTS: -0.023)
        #expect(timeline.boundarySeconds == 180.0)
        #expect(abs(timeline.ptsOffsetSeconds - 180.023) < 1e-9)
    }

    @Test("published time restarts at the boundary", .timeLimit(.minutes(3)))
    func itemTime() {
        let timeline = AudioJoinTimeline.make(lastEnqueuedEnd: 180.0, nextFirstPTS: 0.0)
        #expect(timeline.itemTime(timeline: 181.5) == 1.5)
        #expect(timeline.itemTime(timeline: 180.0) == 0)
    }

    @Test("the clock crosses at the boundary, not before", .timeLimit(.minutes(3)))
    func crossing() {
        let timeline = AudioJoinTimeline.make(lastEnqueuedEnd: 180.0, nextFirstPTS: 0.0)
        #expect(timeline.hasCrossed(timeline: 179.99) == false)
        #expect(timeline.hasCrossed(timeline: 180.0) == true)
    }

    @Test("a seek in the joined item maps item time back to its own timestamps", .timeLimit(.minutes(3)))
    func sourceSecondsForItemTime() {
        let timeline = AudioJoinTimeline.make(lastEnqueuedEnd: 180.0, nextFirstPTS: -0.023)
        #expect(abs(timeline.timelineSeconds(itemTime: 2.0) - 182.0) < 1e-9)
        #expect(abs(timeline.sourceSeconds(itemTime: 2.0) - 1.977) < 1e-9)
    }
}
