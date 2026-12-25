import Foundation
import Testing
@testable import AetherEngine

/// AE#1319: a Matroska file whose audio runs ahead of the picture in file order. Audio is routed by its own
/// time, so it used to open each segment before the video cutter reached the keyframe, and the last pictures
/// of the previous GOP became the new segment's first samples. AVPlayer puts the first video sample on the
/// advertised start, so a Resume or a seek opening there ran up to 0.5 s beside the clock (`--picture-probe`).
@Suite("AE#1319: audio ahead of the picture does not open a segment", .serialized, .timeLimit(.minutes(3)))
struct AudioAheadSegmentOpeningTests {

    @Test("audio waits for its segment's keyframe, within limits")
    func waitRule() {
        func waits(_ segment: Int = 5, boundary: Int64? = 1000, head: Int64 = 900, lead: Double = 0.5) -> Bool {
            HLSSegmentProducer.heldAudioWaits(segment: segment, cutterSegment: 4, boundary: boundary,
                                              videoHead: head, leadSeconds: lead)
        }
        #expect(waits())
        // The open segment and older ones take their audio at once.
        #expect(!waits(4))
        #expect(!waits(3))
        // The video passed the boundary and no keyframe opened the segment.
        #expect(!waits(head: 1000))
        // Nothing to wait for: no video yet, or no such boundary.
        #expect(!waits(head: .min))
        #expect(!waits(boundary: nil))
        // An audio-only tail, or an interleave too deep to hold.
        #expect(!waits(lead: HLSSegmentProducer.heldAudioMaxLeadSeconds + 0.1))
    }

    @Test("a bridged packet across a boundary waits whole, a copied one goes by its start")
    func bridgedPacketsGoByTheirEnd() {
        #expect(HLSSegmentProducer.heldAudioDecisionPts(pts: 960, duration: 85, isBridged: true) == 1044)
        #expect(HLSSegmentProducer.heldAudioDecisionPts(pts: 960, duration: 85, isBridged: false) == 960)
        #expect(HLSSegmentProducer.heldAudioDecisionPts(pts: 960, duration: 0, isBridged: true) == 960)
    }

    @Test("every segment opens on its keyframe and keeps the audio from its start")
    func segmentsOpenOnTheirKeyframe() throws {
        let compressed = try #require(Data(base64Encoded: Self.clip, options: .ignoreUnknownCharacters))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-ahead-\(UUID().uuidString).mkv")
        try (compressed as NSData).decompressed(using: .zlib).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = HLSVideoEngine(url: url, dvModeAvailable: false)
        _ = try engine.start()
        defer { engine.stop() }
        let provider = try #require(engine.provider)
        let cache = try #require(engine.cache)
        let plan = engine.segmentPlan
        try #require(plan.count >= 2)
        for index in plan.indices {
            #expect(provider.mediaSegment(at: index) != nil)
            let opening = try #require(cache.openingVideoSeconds(index))
            #expect(abs(opening - plan[index].startSeconds) < 0.002, "seg\(index) opens at \(opening)")
            // One FLAC frame (85 ms) at most, the file's own 0.6 s gap at the head aside.
            if index > 0 { #expect(abs(cache.heldStartOffset(index) ?? 1) < 0.09) }
        }
    }

    /// 12 s, 24 fps H.264 with B-frames, keyframes at 0 / 4.125 / 8.25 s, silent FLAC whose blocks sit 0.6 s
    /// early in the file. Raw deflate, base64.
    private static let clip = """
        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
        """
}
