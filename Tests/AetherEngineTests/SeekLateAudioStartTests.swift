import Foundation
import Testing
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// An AC-3 dub whose first packet is at 16.91 s, chosen in place at 28.5 s, then a seek to 0: AVPlayer
/// completed at 16.91 s, the recovery held the clock at 0 for four waits and reported a 16 s stall
/// (measured on 2026-12-13 on a MacBook Pro, M5 Pro).
@Suite("A seek before a late audio start", .timeLimit(.minutes(3)))
struct SeekLateAudioStartTests {

    private func start(_ audio: Double, video: Double = 0) -> HLSSegmentProducer.LateAudioStart? {
        .init(videoSeconds: video, audioSeconds: audio)
    }

    @Test("a seek before the audio start lands where the audio begins")
    func landingAtAudioStartCounts() {
        #expect(AetherEngine.seekLandedAtLateAudioStart(
            rendered: 16.91, target: 0, start: start(16.91), renderedAtSeekStart: 28.5, playedSinceSeek: 0.06))
        #expect(AetherEngine.seekLandedAtLateAudioStart(
            rendered: 16.4, target: 0, start: start(16.91), renderedAtSeekStart: 28.5, playedSinceSeek: 0.06))
    }

    @Test("an item that played on past the audio start still counts, within the time since the seek")
    func playingPastAudioStartCounts() {
        #expect(AetherEngine.seekLandedAtLateAudioStart(
            rendered: 21.0, target: 0, start: start(16.91), renderedAtSeekStart: 28.5, playedSinceSeek: 4.5))
        #expect(!AetherEngine.seekLandedAtLateAudioStart(
            rendered: 21.0, target: 0, start: start(16.91), renderedAtSeekStart: 28.5, playedSinceSeek: 1.0))
    }

    @Test("the pinned pre-seek playhead is never a landing")
    func pinnedPlayheadIsNotALanding() {
        #expect(!AetherEngine.seekLandedAtLateAudioStart(
            rendered: 28.5, target: 0, start: start(16.91), renderedAtSeekStart: 28.5, playedSinceSeek: 12))
    }

    @Test("a target the audio already covers keeps the exact landing rule")
    func targetInsideAudioIsLeftToTheExactRule() {
        #expect(!AetherEngine.seekLandedAtLateAudioStart(
            rendered: 28.05, target: 28.028, start: start(28.046), renderedAtSeekStart: 40, playedSinceSeek: 0.1))
        #expect(!AetherEngine.seekLandedAtLateAudioStart(
            rendered: 16.91, target: 0, start: nil, renderedAtSeekStart: 28.5, playedSinceSeek: 0.1))
        #expect(!AetherEngine.seekLandedAtLateAudioStart(
            rendered: 10, target: 0, start: start(16.91), renderedAtSeekStart: 28.5, playedSinceSeek: 0.1))
    }

    @Test("a seek to the head right after opening lands at the audio start the playhead already stood near")
    func headSeekRightAfterOpeningCounts() {
        #expect(AetherEngine.seekLandedAtLateAudioStart(
            rendered: 1.70, target: 0, start: start(1.70), renderedAtSeekStart: 1.70, playedSinceSeek: 0.12))
        #expect(AetherEngine.seekLandedAtLateAudioStart(
            rendered: 1.70, target: 0, start: start(1.70), renderedAtSeekStart: 2.2, playedSinceSeek: 0.12))
        #expect(AetherEngine.seekLandedAtLateAudioStart(
            rendered: 1.70, target: 0, start: start(1.70), renderedAtSeekStart: 0.28, playedSinceSeek: 0.12))
    }

    @Test("a playhead that stayed past the audio start is still not a landing")
    func pinnedPlayheadPastTheAudioStartIsNotALanding() {
        #expect(!AetherEngine.seekLandedAtLateAudioStart(
            rendered: 3.0, target: 0, start: start(1.70), renderedAtSeekStart: 3.0, playedSinceSeek: 2))
    }

    @Test("the audio of a restart right behind its picture is no late start, so a pinned playhead there is no landing")
    func restartIsNotALateStart() {
        #expect(start(96.03, video: 96.0) == nil)
        #expect(!AetherEngine.seekLandedAtLateAudioStart(
            rendered: 96.5, target: 60, start: start(96.03, video: 96.0), renderedAtSeekStart: 96.5, playedSinceSeek: 8))
    }

    @Test("a producer whose picture begins after the target does not answer for it")
    func producerPastTheTargetDoesNotAnswer() {
        #expect(!AetherEngine.seekLandedAtLateAudioStart(
            rendered: 16.91, target: 0, start: start(16.91, video: 10), renderedAtSeekStart: 28.5, playedSinceSeek: 0.1))
    }

    @Test("the position AVPlayer completed at is a landing while the rendered frame is still the old one")
    func completionPositionAnswersFirst() {
        func landing(completedAt: Double?, rendered: Double) -> Double? {
            AetherEngine.lateAudioStartLanding(
                completedAt: completedAt, rendered: rendered, target: 0, start: start(16.91),
                renderedAtSeekStart: 28.5, playedSinceSeek: 0.06)
        }
        #expect(landing(completedAt: 16.91, rendered: 28.5) == 16.91)
        #expect(landing(completedAt: nil, rendered: 28.5) == nil)
        #expect(landing(completedAt: 28.5, rendered: 28.5) == nil, "a clamp to the old position is no landing")
        #expect(landing(completedAt: nil, rendered: 16.95) == 16.95)
    }

    @Test("a duration reads as seconds")
    func durationReadsAsSeconds() {
        #expect(AetherEngine.seconds(of: .milliseconds(1500)) == 1.5)
    }
}

/// The start of the title can play from the cache long after the producer that cut it was replaced: a far
/// seek, a seek back into the cached stretch, then a seek to 0. The producer running then has aligned audio
/// and a picture that begins past the target.
@Suite("A late audio start outlives the producer that measured it", .serialized, .offCooperativePool)
struct LateAudioStartRetentionTests {

    private final class Session {
        let engine = HLSVideoEngine(url: URL(fileURLWithPath: "/nonexistent/late-audio.mkv"),
                                    dvModeAvailable: false)
        private var codecpar: UnsafeMutablePointer<AVCodecParameters>?

        init() {
            codecpar = avcodec_parameters_alloc()
            codecpar!.pointee.codec_id = AV_CODEC_ID_H264
            codecpar!.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            engine.segmentPlan = (0..<20).map { i in
                HLSVideoEngine.Segment(startPts: Int64(i) * 4000, endPts: Int64(i + 1) * 4000,
                                       startSeconds: Double(i) * 4.0, durationSeconds: 4.0)
            }
            engine.cache = SegmentCache(forwardWindow: 20, backwardWindow: 20)
            engine.demuxer = Demuxer()
            engine.savedVideoConfig = .init(codecpar: UnsafePointer(codecpar!),
                                            timeBase: AVRational(num: 1, den: 1000),
                                            codecTagOverride: nil)
        }

        deinit {
            engine.stop()
            avcodec_parameters_free(&codecpar)
        }

        @discardableResult
        func install(at index: Int) throws -> HLSSegmentProducer {
            let producer = try engine.makeProducer(baseIndex: index)
            engine.producer = producer
            return producer
        }
    }

    private func start(_ audio: Double, video: Double = 0) throws -> HLSSegmentProducer.LateAudioStart {
        try #require(.init(videoSeconds: video, audioSeconds: audio))
    }

    @Test("a producer restarted further on, with aligned audio, does not erase it")
    func restartKeepsIt() throws {
        let session = Session()
        let late = try start(16.91)
        try session.install(at: 0).onLateAudioStart?(late)
        #expect(session.engine.lateAudioStart(before: 0) == late)

        session.engine.producer = nil   // performRestart tears it down before building the next one
        try session.install(at: 15)
        #expect(session.engine.lateAudioStart(before: 0) == late)
        #expect(session.engine.lateAudioStart(before: 40) == nil, "it answers only for the stretch before the audio")
    }

    @Test("a late start measured further on does not take the place of the one at the head")
    func laterGapKeepsTheHead() throws {
        let session = Session()
        let head = try start(16.91), later = try start(43, video: 40)
        try session.install(at: 0).onLateAudioStart?(head)
        try session.install(at: 10).onLateAudioStart?(later)
        #expect(session.engine.lateAudioStart(before: 0) == head)
        #expect(session.engine.lateAudioStart(before: 41) == later)
    }

    @Test("of two producers before the same audio frame, the one that began earlier answers")
    func earlierPictureWins() throws {
        let session = Session()
        let resumed = try start(16.91, video: 8), head = try start(16.91)
        try session.install(at: 2).onLateAudioStart?(resumed)
        #expect(session.engine.lateAudioStart(before: 0) == nil)
        try session.install(at: 0).onLateAudioStart?(head)
        try session.install(at: 2).onLateAudioStart?(resumed)
        #expect(session.engine.lateAudioStart(before: 0) == head)
    }

    @Test("a replaced producer records nothing, and a stopped session keeps nothing")
    func staleProducerAndStop() throws {
        let session = Session()
        let late = try start(16.91)
        let stale = try session.install(at: 0)
        let current = try session.install(at: 15)
        stale.onLateAudioStart?(late)
        #expect(session.engine.lateAudioStart(before: 0) == nil)
        current.onLateAudioStart?(late)
        #expect(session.engine.lateAudioStart(before: 0) == late)
        session.engine.stop()
        #expect(session.engine.lateAudioStart(before: 0) == nil)
    }

    /// Stores `segments`, stops the way a host with `retainsSessionCacheAfterStop` does, and hands the
    /// parked session to a new one for the same source.
    private func parkAndAdopt(_ session: Session, segments: Range<Int>) async throws -> Session {
        let store = ParkedSegmentSessionStore()
        let next = Session()
        for engine in [session.engine, next.engine] {
            engine.parkingStore = store
            engine.parkingOptions = LoadOptions()
        }
        let cache = try #require(session.engine.cache)
        cache.setInit(Data("init".utf8))
        for index in segments { #expect(cache.store(index: index, data: Data(count: 64))) }
        // Only a finished pump lets the segments park, and this one never ran.
        session.engine.producer = nil
        session.engine.parksSegmentsAtStop = true
        session.engine.stop()
        // The park runs on the stop's own cleanup thread. The time limit catches a hang.
        try await waitFor { store.parkedBytes > 0 }
        let key = try #require(next.engine.parkingKey)
        next.engine.parkedCandidate = try #require(store.take(matching: key))
        next.engine.adoptParkedSegmentsIfPlanMatches(
            plan: next.engine.segmentPlan, cache: try #require(next.engine.cache))
        #expect(next.engine.initialProducerBaseIndex == segments.upperBound)
        return next
    }

    @Test("a session that adopts the parked segments knows where their audio begins (AE#1095)",
          .timeLimit(.minutes(3)))
    func adoptionCarriesIt() async throws {
        let session = Session()
        let head = try start(16.91), later = try start(47, video: 44)
        try session.install(at: 0).onLateAudioStart?(head)
        try session.install(at: 11).onLateAudioStart?(later)
        let second = try await parkAndAdopt(session, segments: 0..<10)
        #expect(session.engine.lateAudioStart(before: 0) == nil)
        #expect(second.engine.lateAudioStart(before: 0) == head)
        #expect(second.engine.lateAudioStart(before: 45) == nil, "its segments were not adopted")

        // The second session's producer opens past the audio start and measures nothing there.
        try second.install(at: 10)
        let third = try await parkAndAdopt(second, segments: 10..<12)
        #expect(third.engine.lateAudioStart(before: 0) == head, "a second park hands it on again")
    }

    @Test("a park that ends inside the silent stretch keeps its start", .timeLimit(.minutes(3)))
    func adoptionInsideTheStretch() async throws {
        let session = Session()
        let head = try start(16.91)
        try session.install(at: 0).onLateAudioStart?(head)
        let second = try await parkAndAdopt(session, segments: 0..<4)
        #expect(second.engine.lateAudioStart(before: 0) == head)
        // Its own producer opens at 16 s and meets the same first audio frame.
        try second.install(at: 4).onLateAudioStart?(try start(16.91, video: 16))
        #expect(second.engine.lateAudioStart(before: 0) == head)
    }
}
