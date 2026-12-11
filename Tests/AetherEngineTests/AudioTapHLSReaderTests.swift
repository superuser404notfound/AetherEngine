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

    func testLiveStepAlignsToPlayheadAndLiveEdgeInsteadOfStaleBacklog() async {
        // 6 x 6s = 36s live window (seq 100..105). AVPlayer playhead=100, liveEdge=112:
        // seq 100..103 end <= 100 (stale backlog); seq 104 is 100..106, seq 105 is 106..112.
        let playhead = Box<Double>(100.0)
        let liveEdge = Box<Double>(112.0)
        let fetchedSeq = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let pl = livePlaylist(mediaSequence: 100, count: 6, segmentDuration: 6)
        let seg = wav(seconds: 6)
        let deps = AudioTapHLSReader.Dependencies(
            playhead: { playhead.value },
            liveEdge: { liveEdge.value },
            mediaURL: URL(string: "https://h/live.m3u8")!,
            fetchPlaylist: { _ in pl },
            fetchSegment: { uri, _ in
                let seq = Int(uri.dropFirst(1).replacingOccurrences(of: ".ts", with: "")) ?? -1
                fetchedSeq.value.append(seq)
                return seg
            },
            decodeSegment: { AudioTapSegmentDecoder().decode(selfContainedSegment: $0) },
            emit: { emitted.value.append($0) }
        )
        let reader = AudioTapHLSReader(deps: deps)

        let step1 = await reader.stepLive()
        XCTAssertEqual(step1, .decoded)
        XCTAssertEqual(fetchedSeq.value, [104])
        XCTAssertTrue(emitted.value.first?.discontinuity ?? false)
        XCTAssertEqual(emitted.value.first?.sourceTime ?? -1, 100.0, accuracy: 0.05)

        // Second step decodes seq 105 (106..112) and paces held buffers at playhead + lead (110s).
        let step2 = await reader.stepLive()
        XCTAssertEqual(step2, .decoded)
        XCTAssertEqual(fetchedSeq.value, [104, 105])
        XCTAssertLessThan(emitted.value.count, AudioTapController.streamCapacity)
        let maxEmittedStart = emitted.value.map(\.sourceTime).max() ?? 0
        XCTAssertLessThan(maxEmittedStart, playhead.value + AudioTapDefaults.leadSeconds)
    }

    func testLiveStepWaitsForValidPlayheadAndAdvancesPastFailedSegment() async {
        struct FetchFailed: Error {}
        let playhead = Box<Double?>(nil)
        let liveEdge = Box<Double>(62.0)
        let fetchedSeq = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let pl = livePlaylist(mediaSequence: 200, count: 6, segmentDuration: 6)
        let seg = wav(seconds: 6)
        let deps = AudioTapHLSReader.Dependencies(
            playhead: { playhead.value },
            liveEdge: { liveEdge.value },
            mediaURL: URL(string: "https://h/live.m3u8")!,
            fetchPlaylist: { _ in pl },
            fetchSegment: { uri, _ in
                let seq = Int(uri.dropFirst(1).replacingOccurrences(of: ".ts", with: "")) ?? -1
                fetchedSeq.value.append(seq)
                if seq == 204 { throw FetchFailed() }
                return seg
            },
            decodeSegment: { AudioTapSegmentDecoder().decode(selfContainedSegment: $0) },
            emit: { emitted.value.append($0) }
        )
        let reader = AudioTapHLSReader(deps: deps)

        // Cold-start nil and 0.0 must not anchor or fetch.
        let coldNil = await reader.stepLive()
        XCTAssertEqual(coldNil, .slept)
        playhead.value = 0.0
        let coldZero = await reader.stepLive()
        XCTAssertEqual(coldZero, .slept)
        XCTAssertTrue(fetchedSeq.value.isEmpty)

        // Playhead=50, liveEdge=62 -> seq 204 (50..56) fails with 404, cursor advances to seq 205 (56..62).
        playhead.value = 50.0
        let failedStep = await reader.stepLive()
        XCTAssertEqual(failedStep, .slept)
        XCTAssertEqual(fetchedSeq.value, [204])

        let recoveredStep = await reader.stepLive()
        XCTAssertEqual(recoveredStep, .decoded)
        XCTAssertEqual(fetchedSeq.value, [204, 205])
        XCTAssertTrue(emitted.value.first?.discontinuity ?? false)
        XCTAssertEqual(emitted.value.first?.sourceTime ?? -1, 56.0, accuracy: 0.05)
    }

    func testLiveStepReanchorsOnJumpToLive() async {
        let playhead = Box<Double>(100.0)
        let liveEdge = Box<Double>(118.0)
        let fetchedSeq = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let pl = livePlaylist(mediaSequence: 300, count: 6, segmentDuration: 6)
        let seg = wav(seconds: 6)
        let deps = AudioTapHLSReader.Dependencies(
            playhead: { playhead.value },
            liveEdge: { liveEdge.value },
            mediaURL: URL(string: "https://h/live.m3u8")!,
            fetchPlaylist: { _ in pl },
            fetchSegment: { uri, _ in
                let seq = Int(uri.dropFirst(1).replacingOccurrences(of: ".ts", with: "")) ?? -1
                fetchedSeq.value.append(seq)
                return seg
            },
            decodeSegment: { AudioTapSegmentDecoder().decode(selfContainedSegment: $0) },
            emit: { emitted.value.append($0) }
        )
        let reader = AudioTapHLSReader(deps: deps)

        // Initial join at playhead=100, liveEdge=118 -> seq 303 (100..106).
        _ = await reader.stepLive()
        XCTAssertEqual(fetchedSeq.value, [303])

        // Jump to Live: playhead advances to 114 (beyond lastEmittedEndPTS + tolerance).
        playhead.value = 114.0
        let reanchor = await reader.stepLive()
        XCTAssertEqual(reanchor, .reanchored)

        let afterJump = await reader.stepLive()
        XCTAssertEqual(afterJump, .decoded)
        XCTAssertEqual(fetchedSeq.value, [303, 305])
        let jumpBuffers = emitted.value.filter { $0.sourceTime >= 112.0 }
        XCTAssertFalse(jumpBuffers.isEmpty)
        XCTAssertTrue(jumpBuffers.first?.discontinuity ?? false)
    }

    func testLiveStepKeepsAlignmentWhenPlaylistAdvancesBeforeLiveEdge() async {
        // The tap's own playlist fetch can see a new segment before AVPlayer reloads and moves
        // seekableEnd. Aligning that fetch against the stale edge would shift every start back one
        // segment and trip the drift re-anchor; the reader extends its mapping by EXTINF instead.
        let playhead = Box<Double>(100.0)
        let liveEdge = Box<Double>(112.0)
        let playlist = Box<HLSMediaPlaylist>(livePlaylist(mediaSequence: 100, count: 6, segmentDuration: 6))
        let fetchedSeq = Box<[Int]>([])
        let emitted = Box<[AudioTapBuffer]>([])
        let seg = wav(seconds: 6)
        let deps = AudioTapHLSReader.Dependencies(
            playhead: { playhead.value },
            liveEdge: { liveEdge.value },
            mediaURL: URL(string: "https://h/live.m3u8")!,
            fetchPlaylist: { _ in playlist.value },
            fetchSegment: { uri, _ in
                let seq = Int(uri.dropFirst(1).replacingOccurrences(of: ".ts", with: "")) ?? -1
                fetchedSeq.value.append(seq)
                return seg
            },
            decodeSegment: { AudioTapSegmentDecoder().decode(selfContainedSegment: $0) },
            emit: { emitted.value.append($0) }
        )
        let reader = AudioTapHLSReader(deps: deps)

        // Join: seq 104 (100..106), then seq 105 (106..112).
        _ = await reader.stepLive()
        _ = await reader.stepLive()
        XCTAssertEqual(fetchedSeq.value, [104, 105])

        // Play on and drain the held buffers; the playlist gains seq 106 while the edge stays at 112.
        playhead.value = 103.0
        playlist.value = livePlaylist(mediaSequence: 101, count: 6, segmentDuration: 6)
        var steps: [AudioTapHLSReader.StepResult] = []
        for _ in 0..<3 { steps.append(await reader.stepLive()) }

        XCTAssertFalse(steps.contains(.reanchored))
        XCTAssertEqual(fetchedSeq.value, [104, 105, 106])
        let seq106 = emitted.value.filter { $0.sourceTime >= 111.9 }
        XCTAssertEqual(seq106.first?.sourceTime ?? -1, 112.0, accuracy: 0.05)
        XCTAssertEqual(emitted.value.filter(\.discontinuity).count, 1)
    }
}
