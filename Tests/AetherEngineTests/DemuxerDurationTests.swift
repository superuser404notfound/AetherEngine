import XCTest
@testable import AetherEngine

// AE#105 follow-up: FFmpeg's mpegts duration estimate over concatenated multi-clip Blu-ray m2ts with
// discontinuous PTS is unreliable (a 42s title probed as 25.5h, a 35s title as 5s). The MPLS/IFO
// playlist duration is authoritative, so the demuxer prefers it when a disc title supplies one.
final class DemuxerDurationTests: XCTestCase {
    func test_prefersDiscTitleDurationOverInflatedContainerEstimate() {
        // Title probed as 25.5h; MPLS says 42s.
        XCTAssertEqual(Demuxer.effectiveDurationSeconds(discTitle: 42, container: 91_843.97), 42)
    }

    func test_prefersDiscTitleDurationOverTruncatedContainerEstimate() {
        // 8-clip title probed as 5s; MPLS says 35s. Disc duration wins even when it is the larger value.
        XCTAssertEqual(Demuxer.effectiveDurationSeconds(discTitle: 35, container: 5), 35)
    }

    func test_fallsBackToContainerWhenDiscTitleDurationUnknown() {
        // durationTicks 0 (unparsed IFO/MPLS) -> nil disc duration -> keep the container estimate.
        XCTAssertEqual(Demuxer.effectiveDurationSeconds(discTitle: nil, container: 7508.93), 7508.93)
        XCTAssertEqual(Demuxer.effectiveDurationSeconds(discTitle: 0, container: 7508.93), 7508.93)
    }

    func test_nonDiscSourceIsUnaffected() {
        // Plain file: no disc title, keep the container duration verbatim.
        XCTAssertEqual(Demuxer.effectiveDurationSeconds(discTitle: nil, container: 123.4), 123.4)
    }

    // AE#1236: ffmpeg writes a Matroska Duration as the end timestamp, mkvmerge as the span.
    func test_endTimestampDurationBecomesTheSpan() {
        // The reporter's shape: 15.77 s cut at 3904.544 s, Duration 3920.314 s, last Cue at 3919.559 s.
        let span = Demuxer.containerSpanSeconds(
            declared: 3920.314, start: 3904.544, firstIndexedKeyframe: 3904.544, lastIndexedKeyframe: 3919.559, largestIndexGap: 7.508)
        XCTAssertEqual(span, 15.77, accuracy: 0.001)
    }

    func test_spanDurationWithLargeStartIsKept() {
        // mkvmerge: start 600 s, span 20 s. The declared value is shorter than the start.
        XCTAssertEqual(Demuxer.containerSpanSeconds(
            declared: 20, start: 600, firstIndexedKeyframe: 600, lastIndexedKeyframe: 618, largestIndexGap: 2), 20)
        // Start 100 s, span 7200 s: the last keyframe lies past the declared value, so it is the span.
        XCTAssertEqual(Demuxer.containerSpanSeconds(
            declared: 7200, start: 100, firstIndexedKeyframe: 100, lastIndexedKeyframe: 7295, largestIndexGap: 5), 7200)
    }

    func test_smallStartIsTooCloseToTellAndKeepsTheDeclaredValue() {
        // Start 10 s, last keyframe 5 s before the declared value: either reading fits one GOP.
        XCTAssertEqual(Demuxer.containerSpanSeconds(
            declared: 7200, start: 10, firstIndexedKeyframe: 10, lastIndexedKeyframe: 7195, largestIndexGap: 5), 7200)
    }

    func test_partialIndexKeepsTheDeclaredValue() {
        // No Cues, only the keyframes the probe read: the index ends far before either reading's end.
        XCTAssertEqual(Demuxer.containerSpanSeconds(
            declared: 3920.314, start: 3904.544, firstIndexedKeyframe: 3904.544, lastIndexedKeyframe: 3904.544, largestIndexGap: 0), 3920.314)
        // Two probed keyframes 2 s apart at a 100 s start, span 20 s, declared 120 s by mkvmerge: kept.
        XCTAssertEqual(Demuxer.containerSpanSeconds(
            declared: 120, start: 100, firstIndexedKeyframe: 100, lastIndexedKeyframe: 102, largestIndexGap: 2), 120)
        XCTAssertEqual(Demuxer.containerSpanSeconds(
            declared: 3920.314, start: 3904.544, firstIndexedKeyframe: nil, lastIndexedKeyframe: nil, largestIndexGap: 0), 3920.314)
    }

    func test_zeroStartIsUnaffected() {
        XCTAssertEqual(Demuxer.containerSpanSeconds(
            declared: 120, start: 0, firstIndexedKeyframe: 0, lastIndexedKeyframe: 118, largestIndexGap: 2), 120)
    }

    func test_startInsideTheToleranceKeepsTheDeclaredValue() {
        // mkvmerge span file starting at 15 s whose Cues end 40 s early: the readings differ by only 15 s.
        XCTAssertEqual(Demuxer.containerSpanSeconds(
            declared: 7200, start: 15, firstIndexedKeyframe: 15, lastIndexedKeyframe: 7175, largestIndexGap: 2), 7200)
    }

    func test_lastChapterRunsToTheSettledDuration() {
        // A cut clip's last chapter with end == start falls back to the container duration. The probe's
        // snapshot holds the end timestamp; rebased on the settled span it ends at the clip's end.
        let snapshot = Demuxer.ContainerChapterSource(
            chapters: [.init(start: 3904.544, end: 3904.544, title: "Last")],
            containerDuration: 3920.314, formatStartSeconds: 3904.544, sourceStartOrigin: 3904.544)
        let chapters = Demuxer.chapterInfos(snapshot.withContainerDuration(15.77), origin: 3904.544)
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters[0].durationSeconds, 15.77, accuracy: 0.001)
    }
}
