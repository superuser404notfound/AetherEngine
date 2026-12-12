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

    // AE#1236 round 2: one keyframe, or no Cues at all. The last cluster settles it.
    func test_tailClusterNearTheDeclaredValueIsTheEndTimestamp() {
        // meguoe's no-Cues file: start 3904.544 s, declared 3914.565 s, last cluster block at 3914.549 s.
        XCTAssertEqual(try XCTUnwrap(Demuxer.tailSpanSeconds(
            declared: 3914.565, start: 3904.544, lastTimestamp: 3914.549)), 10.021, accuracy: 0.001)
    }

    func test_tailClusterPastTheDeclaredValueIsTheSpan() {
        // mkvmerge-style: start 100 s, span 7200 s, last cluster near 7300 s.
        XCTAssertEqual(Demuxer.tailSpanSeconds(declared: 7200, start: 100, lastTimestamp: 7298), 7200)
    }

    func test_tailThatProvesNothingIsUndecided() {
        // Far short of both ends (a truncated file), before the start, or a start inside the tolerance.
        XCTAssertNil(Demuxer.tailSpanSeconds(declared: 7200, start: 100, lastTimestamp: 3000))
        XCTAssertNil(Demuxer.tailSpanSeconds(declared: 7200, start: 100, lastTimestamp: 50))
        XCTAssertNil(Demuxer.tailSpanSeconds(declared: 7200, start: 20, lastTimestamp: 7199))
        // A span-writer file cut 20 s before its declared value is not read as the end timestamp.
        XCTAssertNil(Demuxer.tailSpanSeconds(declared: 7200, start: 40, lastTimestamp: 7180))
    }

    func test_tailScanFindsAClusterAcrossChunkSeams() {
        // A 3 MiB file whose only Cluster header straddles the seam between the second and third chunk.
        let size = 3 << 20
        var file = [UInt8](repeating: 0x55, count: size)
        let seam = size - (64 << 10) - (1 << 20)
        let header: [UInt8] = [0x1F, 0x43, 0xB6, 0x75, 0x84, 0xE7, 0x82, 0x01, 0x02]
        file.replaceSubrange((seam - 2)..<(seam - 2 + header.count), with: header)
        var reads: [(Int64, Int)] = []
        let found = Demuxer.scanTailForLastCluster(size: Int64(size)) { offset, count in
            reads.append((offset, count))
            return Array(file[Int(offset)..<(Int(offset) + count)])
        }
        XCTAssertEqual(found.ticks, 0x0102)
        XCTAssertEqual(reads.map(\.0), [Int64(size - (64 << 10)), Int64(seam), Int64(seam - (1 << 20))])
        // Nothing found: stops at the limit, and a refused read stops at once.
        let none = Demuxer.scanTailForLastCluster(size: 64 << 20) { _, count in [UInt8](repeating: 0, count: count) }
        XCTAssertNil(none.ticks)
        XCTAssertEqual(none.bytesRead, Int(Demuxer.tailScanLimit))
        XCTAssertEqual(Demuxer.scanTailForLastCluster(size: 64 << 20) { _, _ in nil }.bytesRead, 0)
    }

    func test_garbageClusterTimestampIsSkipped() {
        // An 8-byte "timestamp" near Int64.max is block payload that looked like a Cluster.
        let bytes: [UInt8] = [0x1F, 0x43, 0xB6, 0x75, 0x8A, 0xE7, 0x88, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        XCTAssertNil(Demuxer.lastMatroskaClusterTicks(in: bytes))
    }

    func test_lastClusterTicksReadsTimestampAndBlocks() {
        // Two clusters; the last carries ffmpeg's CRC-32 first, then Timestamp 3913744, then two
        // SimpleBlocks at +12 and +549 ticks (track 1, 1 ms ticks).
        func cluster(_ ts: [UInt8], crc: Bool, blocks: [Int16]) -> [UInt8] {
            var body: [UInt8] = crc ? [0xBF, 0x84, 1, 2, 3, 4] : []
            body += [0xE7, 0x80 | UInt8(ts.count)] + ts
            for rel in blocks {
                let r = UInt16(bitPattern: rel)
                let payload: [UInt8] = [0x81, UInt8(r >> 8), UInt8(r & 0xFF), 0x80, 0xAA, 0xBB]
                body += [0xA3, 0x80 | UInt8(payload.count)] + payload
            }
            return [0x1F, 0x43, 0xB6, 0x75, 0x40 | UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body
        }
        let bytes = [UInt8](repeating: 0x55, count: 40)
            + cluster([0x3B, 0xBA, 0x00], crc: false, blocks: [0])
            + cluster([0x3B, 0xB8, 0x10], crc: true, blocks: [12, 549])
        XCTAssertEqual(Demuxer.lastMatroskaClusterTicks(in: bytes), 3913744 + 549)
        XCTAssertNil(Demuxer.lastMatroskaClusterTicks(in: [UInt8](repeating: 0x55, count: 64)))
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
