import XCTest
import AVFAudio
@testable import AetherEngine

final class AudioTapHLSReaderTests: XCTestCase {
    /// Reference box so the `@Sendable` dep closures can mutate test-captured state.
    final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

    // A mono 48k WAV per segment so decodeSegment yields real chunks.
    private func wav(seconds: Double) -> Data {
        let sr = 48_000, frames = Int(Double(sr) * seconds)
        var pcm = Data(capacity: frames * 2)
        for n in 0..<frames {
            let v = Int16(9000 * sin(2 * .pi * 440 * Double(n) / Double(sr)))
            withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
        }
        var d = Data(); func s(_ x: String){ d.append(x.data(using:.ascii)!) }
        func u32(_ v: UInt32){ withUnsafeBytes(of: v.littleEndian){ d.append(contentsOf:$0) } }
        func u16(_ v: UInt16){ withUnsafeBytes(of: v.littleEndian){ d.append(contentsOf:$0) } }
        s("RIFF"); u32(UInt32(36+pcm.count)); s("WAVE"); s("fmt "); u32(16); u16(1); u16(1)
        u32(UInt32(sr)); u32(UInt32(sr*2)); u16(2); u16(16); s("data"); u32(UInt32(pcm.count)); d.append(pcm)
        return d
    }

    private func vodPlaylist() -> HLSMediaPlaylist {
        HLSMediaPlaylist(targetDuration: 6, mediaSequence: 0,
            segments: (0..<4).map { HLSMediaSegment(uri: "s\($0).ts", duration: 6, discontinuityBefore: false) },
            hasEndList: true, isEncrypted: false, hasUnsupportedEncryption: false, hasMap: false)
    }

    func testVODStepDecodesSegmentContainingPlayhead() async {
        let playhead = 13.0                       // inside segment index 2 (12..18)
        let fetchedIdx = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let pl = vodPlaylist()
        let seg = wav(seconds: 6)
        let deps = AudioTapHLSReader.Dependencies(
            playhead: { playhead },
            mediaURL: URL(string: "https://h/media.m3u8")!,
            fetchPlaylist: { _ in pl },
            fetchSegment: { uri, _ in
                let idx = Int(uri.dropFirst(1).prefix(1)) ?? -1     // "s2.ts" -> 2
                fetchedIdx.value.append(idx); return seg
            },
            decodeSegment: { AudioTapSegmentDecoder().decode(selfContainedSegment: $0) },
            emit: { emitted.value.append($0) })
        let reader = AudioTapHLSReader(deps: deps)
        reader.primeForTest(playlist: pl)          // sets VOD mode + durations without network
        _ = await reader.stepVOD()
        XCTAssertEqual(fetchedIdx.value.first, 2)                       // fetched the playhead's segment
        XCTAssertTrue(emitted.value.first?.discontinuity ?? false)     // first buffer after anchor
        XCTAssertEqual(emitted.value.first?.sourceTime ?? -1, 12.0, accuracy: 0.05) // seg 2 start
    }

    func testVODReanchorsOnPlayheadJump() async {
        let playhead = Box<Double>(1.0)
        let emitted = Box<[AudioTapBuffer]>([])
        let pl = vodPlaylist()
        let seg = wav(seconds: 6)
        let deps = AudioTapHLSReader.Dependencies(
            playhead: { playhead.value },
            mediaURL: URL(string: "https://h/media.m3u8")!,
            fetchPlaylist: { _ in pl },
            fetchSegment: { _, _ in seg },
            decodeSegment: { AudioTapSegmentDecoder().decode(selfContainedSegment: $0) },
            emit: { emitted.value.append($0) })
        let reader = AudioTapHLSReader(deps: deps)
        reader.primeForTest(playlist: pl)
        _ = await reader.stepVOD()                 // decodes seg 0 at t=0, discontinuity=true
        playhead.value = 19.0                       // jump into seg 3
        let reanchor = await reader.stepVOD()       // pacing sees divergence -> reanchor
        XCTAssertEqual(reanchor, .reanchored)
        _ = await reader.stepVOD()                  // decodes seg 3 at t=18, discontinuity=true again
        let seg3 = emitted.value.filter { $0.sourceTime >= 18.0 }
        XCTAssertFalse(seg3.isEmpty)                // seg 3 audio present
        XCTAssertTrue(seg3.first?.discontinuity ?? false) // first buffer after reanchor flagged
    }

    /// #864 on the remote-HLS VOD path: 15 s segments at a parked playhead decode once each,
    /// then the reader waits instead of reading its own overshoot as a backward seek.
    func testVODLongSegmentsDoNotReanchorWithoutPlayheadMovement() async {
        let fetchedIdx = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let pl = HLSMediaPlaylist(targetDuration: 15, mediaSequence: 0,
            segments: (0..<10).map { HLSMediaSegment(uri: "s\($0).ts", duration: 15, discontinuityBefore: false) },
            hasEndList: true, isEncrypted: false, hasUnsupportedEncryption: false, hasMap: false)
        let seg = wav(seconds: 15)
        let deps = AudioTapHLSReader.Dependencies(
            playhead: { 95.1 },
            mediaURL: URL(string: "https://h/media.m3u8")!,
            fetchPlaylist: { _ in pl },
            fetchSegment: { uri, _ in
                fetchedIdx.value.append(Int(uri.dropFirst(1).prefix(1)) ?? -1); return seg
            },
            decodeSegment: { AudioTapSegmentDecoder().decode(selfContainedSegment: $0) },
            emit: { emitted.value.append($0) })
        let reader = AudioTapHLSReader(deps: deps)
        reader.primeForTest(playlist: pl)
        var steps: [AudioTapHLSReader.StepResult] = []
        for _ in 0..<8 { steps.append(await reader.stepVOD()) }
        XCTAssertEqual(fetchedIdx.value, [6, 7])
        XCTAssertFalse(steps.contains(.reanchored))
        XCTAssertLessThan(emitted.value.count, AudioTapController.streamCapacity)
        XCTAssertEqual(emitted.value.filter(\.discontinuity).count, 1)
    }

    private func livePlaylist(mediaSequence: Int = 100, count: Int = 6, segmentDuration: Double = 6) -> HLSMediaPlaylist {
        HLSMediaPlaylist(
            targetDuration: segmentDuration,
            mediaSequence: mediaSequence,
            segments: (0..<count).map {
                HLSMediaSegment(uri: "s\(mediaSequence + $0).ts", duration: segmentDuration, discontinuityBefore: false)
            },
            hasEndList: false,
            isEncrypted: false,
            hasUnsupportedEncryption: false,
            hasMap: false
        )
    }

    /// A live reader over boxes the test moves. `liveEdge` is AVPlayer's seekable end, which sits
    /// three target durations before the end of AVPlayer's playlist (measured on macOS 27.2: 18.0
    /// with a 6 x 6 s window loaded to 36). In these windows that puts segment n at
    /// `edge + 18 - 6 * (newest - n + 1)`.
    private func liveReader(playhead: Box<Double?>, liveEdge: Box<Double?>, playlist: Box<HLSMediaPlaylist>,
                            fetchedSeq: Box<[Int]>, emitted: Box<[AudioTapBuffer]>,
                            failing: Set<Int> = []) -> AudioTapHLSReader {
        struct FetchFailed: Error {}
        let seg = wav(seconds: 6)
        return AudioTapHLSReader(deps: AudioTapHLSReader.Dependencies(
            playhead: { playhead.value },
            liveEdge: { liveEdge.value },
            mediaURL: URL(string: "https://h/live.m3u8")!,
            fetchPlaylist: { _ in playlist.value },
            fetchSegment: { uri, _ in
                let seq = Int(uri.dropFirst(1).replacingOccurrences(of: ".ts", with: "")) ?? -1
                fetchedSeq.value.append(seq)
                if failing.contains(seq) { throw FetchFailed() }
                return seg
            },
            decodeSegment: { AudioTapSegmentDecoder().decode(selfContainedSegment: $0) },
            emit: { emitted.value.append($0) }
        ))
    }

    func testPR1258LiveJoinStartsAtTheSegmentUnderThePlayheadNotTheNewest() async {
        // Window seq 100..105, AVPlayer at its holdback point: playhead 100, seekable end 100, so
        // the playlist ends at 118 and seq 103 is 100..106. The newest, seq 105, plays at 112.
        let playhead = Box<Double?>(100.0)
        let liveEdge = Box<Double?>(100.0)
        let playlist = Box(livePlaylist(mediaSequence: 100))
        let fetchedSeq = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let reader = liveReader(playhead: playhead, liveEdge: liveEdge, playlist: playlist,
                                fetchedSeq: fetchedSeq, emitted: emitted)

        let step1 = await reader.stepLive()
        XCTAssertEqual(step1, .decoded)
        XCTAssertEqual(fetchedSeq.value, [103])
        XCTAssertTrue(emitted.value.first?.discontinuity ?? false)
        XCTAssertEqual(emitted.value.first?.sourceTime ?? -1, 100.0, accuracy: 0.05)

        let step2 = await reader.stepLive()
        XCTAssertEqual(step2, .decoded)
        XCTAssertEqual(fetchedSeq.value, [103, 104])
        let maxEmittedStart = emitted.value.map(\.sourceTime).max() ?? 0
        XCTAssertLessThan(maxEmittedStart, 100.0 + AudioTapDefaults.leadSeconds)
    }

    func testPR1258LiveWaitsForAPlayheadAndStepsPastAFailedSegment() async {
        let playhead = Box<Double?>(nil)
        let liveEdge = Box<Double?>(50.0)
        let playlist = Box(livePlaylist(mediaSequence: 200))
        let fetchedSeq = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let reader = liveReader(playhead: playhead, liveEdge: liveEdge, playlist: playlist,
                                fetchedSeq: fetchedSeq, emitted: emitted, failing: [203])

        // Cold-start nil and 0.0 must not anchor or fetch.
        let coldNil = await reader.stepLive()
        XCTAssertEqual(coldNil, .slept)
        playhead.value = 0.0
        let coldZero = await reader.stepLive()
        XCTAssertEqual(coldZero, .slept)
        XCTAssertTrue(fetchedSeq.value.isEmpty)

        // Playhead 50, edge 50: seq 203 (50..56) fails, the cursor moves on to seq 204 (56..62).
        playhead.value = 50.0
        let failedStep = await reader.stepLive()
        XCTAssertEqual(failedStep, .slept)
        XCTAssertEqual(fetchedSeq.value, [203])

        let recoveredStep = await reader.stepLive()
        XCTAssertEqual(recoveredStep, .decoded)
        XCTAssertEqual(fetchedSeq.value, [203, 204])
        XCTAssertTrue(emitted.value.first?.discontinuity ?? false)
        XCTAssertEqual(emitted.value.first?.sourceTime ?? -1, 56.0, accuracy: 0.05)
    }

    func testPR1258LiveReanchorsOnJumpToLive() async {
        let playhead = Box<Double?>(100.0)
        let liveEdge = Box<Double?>(100.0)
        let playlist = Box(livePlaylist(mediaSequence: 300))
        let fetchedSeq = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let reader = liveReader(playhead: playhead, liveEdge: liveEdge, playlist: playlist,
                                fetchedSeq: fetchedSeq, emitted: emitted)

        // Join at playhead 100 -> seq 303 (100..106).
        _ = await reader.stepLive()
        XCTAssertEqual(fetchedSeq.value, [303])

        // Jump to Live: the playhead lands at 114, past what the tap emitted.
        playhead.value = 114.0
        let reanchor = await reader.stepLive()
        XCTAssertEqual(reanchor, .reanchored)

        let afterJump = await reader.stepLive()
        XCTAssertEqual(afterJump, .decoded)
        XCTAssertEqual(fetchedSeq.value, [303, 305])
        let jumpBuffers = emitted.value.filter { $0.sourceTime >= 112.0 }
        XCTAssertEqual(jumpBuffers.first?.sourceTime ?? -1, 112.0, accuracy: 0.05)
        XCTAssertTrue(jumpBuffers.first?.discontinuity ?? false)
    }

    func testPR1258LiveKeepsItsPlacementWhenThePlaylistAdvancesBeforeTheEdge() async {
        // The tap's own fetch can list a segment AVPlayer has not reloaded yet. Measured against
        // that stale edge it would land a segment early; the placement must not move back.
        let playhead = Box<Double?>(100.0)
        let liveEdge = Box<Double?>(100.0)
        let playlist = Box(livePlaylist(mediaSequence: 100))
        let fetchedSeq = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let reader = liveReader(playhead: playhead, liveEdge: liveEdge, playlist: playlist,
                                fetchedSeq: fetchedSeq, emitted: emitted)

        // Join: seq 103 (100..106), 104 (106..112).
        _ = await reader.stepLive()
        _ = await reader.stepLive()
        XCTAssertEqual(fetchedSeq.value, [103, 104])

        // Play on. The playlist gains seq 106 while the edge stays at 100.
        playhead.value = 110.0
        playlist.value = livePlaylist(mediaSequence: 101)
        var steps: [AudioTapHLSReader.StepResult] = []
        for _ in 0..<6 { steps.append(await reader.stepLive()) }

        XCTAssertFalse(steps.contains(.reanchored))
        XCTAssertEqual(fetchedSeq.value, [103, 104, 105, 106])
        let seq106 = emitted.value.filter { $0.sourceTime >= 117.9 }
        XCTAssertEqual(seq106.first?.sourceTime ?? -1, 118.0, accuracy: 0.05)
        XCTAssertEqual(emitted.value.filter(\.discontinuity).count, 1)
    }

    func testPR1258LiveJoinOnANewerPlaylistIsCorrectedByTheNextMeasurement() async {
        // AVPlayer holds seq 100..105 (seq n at 82 + 6 * (n - 100)), seekable end 100. The tap's
        // first fetch already lists seq 106, so it measures every segment 6 s early.
        let playhead = Box<Double?>(100.0)
        let liveEdge = Box<Double?>(100.0)
        let playlist = Box(livePlaylist(mediaSequence: 101))
        let fetchedSeq = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let reader = liveReader(playhead: playhead, liveEdge: liveEdge, playlist: playlist,
                                fetchedSeq: fetchedSeq, emitted: emitted)

        _ = await reader.stepLive()
        XCTAssertEqual(fetchedSeq.value, [104])  // one early: seq 104 truly plays at 106

        // AVPlayer catches up and the tap's next fetch sees the same playlist: seq 102..107,
        // seekable end 112, so seq 107 truly ends at 130.
        playlist.value = livePlaylist(mediaSequence: 102)
        liveEdge.value = 112.0
        var steps: [AudioTapHLSReader.StepResult] = []
        for second in 0..<20 {
            playhead.value = 101.0 + Double(second)
            steps.append(await reader.stepLive())
            if steps.last == .reanchored { break }
        }
        XCTAssertEqual(steps.filter { $0 == .reanchored }.count, 1)

        // From here the true placement holds: the next segment is the one under the playhead,
        // stamped where AVPlayer plays it.
        let now = playhead.value ?? 0
        let trueSeq = 100 + Int((now - 82) / 6)
        emitted.value = []
        fetchedSeq.value = []
        _ = await reader.stepLive()
        XCTAssertEqual(fetchedSeq.value, [trueSeq])
        XCTAssertTrue(emitted.value.first?.discontinuity ?? false)
        // Buffers already behind the playhead are dropped, so the first one may start inside the
        // segment. A wrong placement would put it a whole segment off.
        let trueStart = 82 + 6 * Double(trueSeq - 100)
        let first = emitted.value.first?.sourceTime ?? -1
        XCTAssertGreaterThanOrEqual(first, trueStart - 0.05)
        XCTAssertLessThan(first, trueStart + 6)
    }

    func testPR1258LiveSeekBackKeepsThePlacementOnAPlaylistNewerThanTheEdge() async {
        // Placement measured at join (seq 103 at 100). After a seek back to 90 the tap fetches a
        // playlist with seq 106 that AVPlayer has not loaded yet. Measuring afresh against the old
        // edge would put seq 101 at 82; it truly plays at 88.
        let playhead = Box<Double?>(100.0)
        let liveEdge = Box<Double?>(100.0)
        let playlist = Box(livePlaylist(mediaSequence: 100))
        let fetchedSeq = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let reader = liveReader(playhead: playhead, liveEdge: liveEdge, playlist: playlist,
                                fetchedSeq: fetchedSeq, emitted: emitted)

        _ = await reader.stepLive()
        XCTAssertEqual(fetchedSeq.value, [103])

        playhead.value = 90.0
        playlist.value = livePlaylist(mediaSequence: 101)
        let reanchor = await reader.stepLive()
        XCTAssertEqual(reanchor, .reanchored)

        emitted.value = []
        let afterSeek = await reader.stepLive()
        XCTAssertEqual(afterSeek, .decoded)
        XCTAssertEqual(fetchedSeq.value, [103, 101])
        XCTAssertEqual(emitted.value.first?.sourceTime ?? -1, 88.0, accuracy: 0.05)
    }
}
