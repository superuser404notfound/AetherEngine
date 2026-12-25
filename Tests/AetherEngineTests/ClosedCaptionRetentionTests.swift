import Foundation
import Testing
@testable import AetherEngine

/// Captions have one reader, the producer, and it never reads a cached segment twice. So a cue the
/// tap drops is gone for the session (AE#1380).
@Suite("Closed captions survive seeks and long sessions (AE#1380)")
struct ClosedCaptionTimelineTests {

    private func spans(_ timeline: ClosedCaptionTimeline) -> [String] {
        timeline.cues.map { "\($0.startTime)-\($0.endTime) \($0.text ?? "")" }
    }

    @Test("Captions from the start are still there an hour in")
    func keepsTheSession() {
        var timeline = ClosedCaptionTimeline()
        for i in 0..<1800 { timeline.apply(.display("line \(i)"), pts: Double(i) * 2) }
        #expect(timeline.cues.count == 1800)
        #expect(timeline.cues.first?.endTime == 2)
    }

    @Test("Reading a stretch twice changes nothing")
    func secondReadIsIdempotent() {
        var timeline = ClosedCaptionTimeline()
        func read() {
            timeline.apply(.display("A"), pts: 10)
            timeline.apply(.clear, pts: 12)
            timeline.apply(.display("B"), pts: 15)
            timeline.apply(.display("C"), pts: 17)
            timeline.apply(.clear, pts: 19)
        }
        read()
        let once = spans(timeline)
        timeline.beginRun()
        read()
        #expect(spans(timeline) == once)
        #expect(once == ["10.0-12.0 A", "15.0-17.0 B", "17.0-19.0 C"])
    }

    @Test("A caption cut off by the run's opening never replaces the whole one, and the reverse does")
    func longerTextWins() {
        var timeline = ClosedCaptionTimeline()
        timeline.apply(.display("HELLO THERE"), pts: 10)
        timeline.apply(.clear, pts: 12)
        timeline.beginRun()
        timeline.apply(.display("THERE"), pts: 10)
        timeline.apply(.clear, pts: 12)
        #expect(spans(timeline) == ["10.0-12.0 HELLO THERE"])

        timeline.removeAll()
        timeline.apply(.display("THERE"), pts: 10)
        timeline.apply(.clear, pts: 12)
        timeline.beginRun()
        timeline.apply(.display("HELLO THERE"), pts: 10)
        #expect(spans(timeline) == ["10.0-12.0 HELLO THERE"])
    }

    @Test("A run that ends inside a caption is closed by the next run's first erase")
    func seamClosesOpenCue() {
        var timeline = ClosedCaptionTimeline()
        timeline.apply(.display("A"), pts: 10)
        timeline.beginRun()
        timeline.apply(.clear, pts: 13)
        #expect(spans(timeline) == ["10.0-13.0 A"])
    }

    @Test("A new caption in front of an older stretch does not run into it")
    func provisionalEndStopsAtTheNextCue() {
        var timeline = ClosedCaptionTimeline()
        timeline.apply(.display("later"), pts: 20)
        timeline.beginRun()
        timeline.apply(.display("earlier"), pts: 15)
        #expect(spans(timeline) == ["15.0-20.0 earlier", "20.0-32.0 later"])
    }

    @Test("Past the cap the cues farthest from the run go, at either end")
    func capEvictsAwayFromTheRun() {
        var timeline = ClosedCaptionTimeline(maxCues: 100)
        for i in 1000...1100 { timeline.apply(.display("\(i)"), pts: Double(i)) }
        #expect(timeline.cues.count == 90)
        #expect(timeline.cues.last?.startTime == 1100)
        timeline.beginRun()
        for i in 0..<20 { timeline.apply(.display("\(i)"), pts: Double(i)) }
        #expect(timeline.cues.first?.startTime == 0)
        #expect(timeline.cues.contains { $0.startTime == 19 })
        #expect(timeline.cues.count <= 100)
    }

    @Test("A decoder that starts mid-caption reports the erase, one that knows its screen is blank does not")
    func firstEraseCounts() {
        let decoder = CEA608Decoder()
        #expect(decoder.feed(0x94, 0x2C) == [.clear])
        _ = decoder.feed(0x94, 0x20)
        #expect(decoder.feed(0x94, 0x2C) == [])
        decoder.reset()
        #expect(decoder.feed(0x94, 0x2C) == [.clear])
    }

    @Test("Editing codes for the next caption do not end the one on screen", arguments: [0xA1, 0xA4, 0xAD] as [UInt8])
    func editingIsNoErase(code: UInt8) {
        let decoder = CEA608Decoder()
        _ = decoder.feed(0x94, 0x20)
        #expect(decoder.feed(0x94, code) == [])
        #expect(decoder.feed(0x94, 0x2C) == [.clear])
    }
}

@Suite("Caption rendition reads its coverage, not its last cue (AE#1380)")
struct ClosedCaptionCoverageTests {

    private func store(shift: Double = 10) -> NativeSubtitleCueStore {
        let store = NativeSubtitleCueStore()
        store.setShiftSeconds(shift)
        var coverage = SubtitleHarvestCoverage()
        coverage.noteAnchor(.pump, at: 510)
        coverage.noteReach(.pump, through: 610)
        coverage.noteAnchor(.pump, at: 30)
        coverage.noteReach(.pump, through: 50)
        store.replaceCues([SubtitleCue(id: 0, startTime: 40, endTime: 42, body: .text("near")),
                           SubtitleCue(id: 1, startTime: 600, endTime: 602, body: .text("far"))],
                          coverage: coverage)
        return store
    }

    @Test("Cues far ahead do not count as read at the playhead")
    func readHeadStopsAtTheHole() {
        let store = store()
        #expect(store.readMaxCueEnd() == 592)
        #expect(store.readHead(fromSource: 35) == 40)
        #expect(store.readHead(fromSource: 200) == 40)   // the run's own head, so a wait can see it stall
        #expect(store.readHead(fromSource: 20) == 0)     // nothing leads there
        #expect(store.readHead(fromSource: 520) == 600)
    }

    @Test("A window is held only just ahead of the running pump")
    func holdsAheadOfThePump() {
        let store = store()
        #expect(!store.isAboutToCover(start: 25, end: 30, horizon: 30))    // read already
        #expect(store.isAboutToCover(start: 38, end: 43, horizon: 30))     // next to come
        #expect(!store.isAboutToCover(start: 100, end: 105, horizon: 30))  // too far off
        #expect(!store.isAboutToCover(start: 5, end: 10, horizon: 30))     // behind the run
    }

    @Test("Adjoining runs read as one stretch")
    func joinsSeams() {
        var coverage = SubtitleHarvestCoverage()
        coverage.noteAnchor(.pump, at: 0)
        coverage.noteReach(.pump, through: 20)
        coverage.noteAnchor(.pump, at: 20.1)
        coverage.noteReach(.pump, through: 40)
        #expect(coverage.span(containing: 5) == .init(from: 0, through: 40))
        #expect(coverage.span(containing: 41) == nil)
    }

    @Test("A store without coverage keeps the old rule")
    func legacyStore() {
        let store = NativeSubtitleCueStore()
        #expect(store.isAboutToCover(start: 500, end: 505, horizon: 30))
        store.appendCues([SubtitleCue(id: 0, startTime: 1, endTime: 3, body: .text("a"))])
        #expect(store.readHead(fromSource: 900) == 3)
        #expect(store.isAboutToCover(start: 5, end: 10, horizon: 30))
        #expect(!store.isAboutToCover(start: 500, end: 505, horizon: 30))
    }
}

@Suite("Caption tap across producers and seeks (AE#1380)")
@MainActor
struct ClosedCaptionTapRunTests {

    private func parity(_ v: UInt8) -> UInt8 { v.nonzeroBitCount % 2 == 0 ? v | 0x80 : v }

    /// One pop-on caption, shown at `pts`.
    private func feed(_ tap: ClosedCaptionTap, _ text: String, at pts: Double) {
        var pairs: [(UInt8, UInt8)] = [(0x14, 0x20), (0x14, 0x2E), (0x14, 0x40)]
        let bytes = Array(text.utf8)
        for i in stride(from: 0, to: bytes.count, by: 2) {
            pairs.append((bytes[i], i + 1 < bytes.count ? bytes[i + 1] : 0))
        }
        pairs.append((0x14, 0x2F))
        tap.ingestA53Ordered(pairs.map { .init(type: 0, data0: parity($0.0), data1: parity($0.1)) },
                             ptsSeconds: pts)
    }

    private func starts(_ tap: ClosedCaptionTap) -> [Double] {
        tap.harvestForParking().timeline.cues.map(\.startTime)
    }

    @Test("A restarted producer keeps the earlier stretch, in both directions")
    func producerRestartKeepsCues() throws {
        let tap = ClosedCaptionTap(engine: try AetherEngine(), ccStreamIndex: 3)
        tap.beginRun(at: 0)
        feed(tap, "ONE", at: 20)
        tap.beginRun(at: 250)
        feed(tap, "TWO", at: 260)
        tap.beginRun(at: 70)
        feed(tap, "THREE", at: 75)
        #expect(starts(tap) == [20, 75, 260])
    }

    /// The decoder reports from the keyframe on, so a skip ahead can start behind where it had read to.
    @Test("A software seek keeps the cues wherever its first frame lands", arguments: [false, true])
    func softwareSeekKeepsCues(isLive: Bool) throws {
        let tap = ClosedCaptionTap(engine: try AetherEngine(), ccStreamIndex: 3, isLive: isLive)
        feed(tap, "ONE", at: 90)
        feed(tap, "TWO", at: 102)
        tap.beginRunAfterSoftwareSeek()
        feed(tap, "THREE", at: 100)
        #expect(starts(tap) == [90, 100, 102])
        feed(tap, "FOUR", at: 20)
        #expect(starts(tap) == [20])
    }

    @Test("Timestamps that restart on their own drop the cues, on live also across a reopen")
    func restartedClockDropsCues() throws {
        let vod = ClosedCaptionTap(engine: try AetherEngine(), ccStreamIndex: 3)
        feed(vod, "ONE", at: 100)
        feed(vod, "TWO", at: 20)
        #expect(starts(vod) == [20])

        let live = ClosedCaptionTap(engine: try AetherEngine(), ccStreamIndex: 3, isLive: true)
        _ = live.beginRun(at: nil)
        feed(live, "ONE", at: 100)
        _ = live.beginRun(at: nil)
        feed(live, "TWO", at: 20)
        #expect(starts(live) == [20])
    }

    @Test("A seek landing leaves the published captions alone")
    func landingKeepsPublishedCues() throws {
        let engine = try AetherEngine()
        engine.subtitleTracks = [TrackInfo(id: 3, name: "CC", codec: "eia_608", language: nil, isDefault: false)]
        engine.activeEmbeddedSubtitleStreamIndex = 3
        let cues = [SubtitleCue(id: 0, startTime: 15, endTime: 17, body: .text("A"))]
        engine.subtitleCues = cues
        engine.ccCueSnapshots[3] = cues
        engine.reanchorSubtitleOverlays()
        #expect(engine.subtitleCues.map(\.startTime) == [15])
        #expect(engine.ccCueSnapshots[3]?.map(\.startTime) == [15])
    }

    @Test("Adopted captions reach the store, and the next run adds to them", .timeLimit(.minutes(3)))
    func adoptsParkedCaptions() throws {
        let old = ClosedCaptionTap(engine: try AetherEngine(), ccStreamIndex: 3)
        _ = old.beginRun(at: 0)
        feed(old, "ONE", at: 20)
        let store = NativeSubtitleCueStore()
        let tap = ClosedCaptionTap(engine: try AetherEngine(), ccStreamIndex: 3)
        tap.nativeStore = store
        tap.adopt(old.harvestForParking())
        #expect(store.cueCount == 1)
        _ = tap.beginRun(at: 60)
        feed(tap, "TWO", at: 65)
        #expect(starts(tap) == [20, 65])
    }

    @Test("A window at a restarted producer's opening is held before its first packet")
    func restartIsKnownToTheStore() throws {
        let store = NativeSubtitleCueStore()
        let tap = ClosedCaptionTap(engine: try AetherEngine(), ccStreamIndex: 3)
        tap.nativeStore = store
        tap.beginRun(at: 0)
        #expect(!store.isAboutToCover(start: 250, end: 255, horizon: 30))
        tap.beginRun(at: 250)
        #expect(store.isAboutToCover(start: 250, end: 255, horizon: 30))
    }

    @Test("A producer that was replaced can no longer feed the tap")
    func replacedProducerIsRefused() throws {
        let tap = ClosedCaptionTap(engine: try AetherEngine(), ccStreamIndex: Int32(AetherEngine.a53ClosedCaptionTrackID))
        let show: [CCDataParser.CCTriplet] = [(0x14, 0x26), (0x14, 0x40), (0x48, 0x49), (0x14, 0x2D)]
            .map { .init(type: 0, data0: parity($0.0), data1: parity($0.1)) }
        let old = tap.beginRun(at: 0)
        let new = tap.beginRun(at: 10)
        tap.ingestA53(show, ptsSeconds: 500, dtsSeconds: 500, run: old)
        #expect(starts(tap).isEmpty)
        tap.ingestA53(show, ptsSeconds: 12, dtsSeconds: 12, run: new)
        #expect(starts(tap) == [12])
    }

    @Test("Adopted captions from the video bitstream list their track at once", .timeLimit(.minutes(3)))
    func adoptedA53SurfacesTrack() async throws {
        let id = AetherEngine.a53ClosedCaptionTrackID
        let old = ClosedCaptionTap(engine: try AetherEngine(), ccStreamIndex: Int32(id))
        feed(old, "ONE", at: 20)
        let engine = try AetherEngine()
        let tap = ClosedCaptionTap(engine: engine, ccStreamIndex: Int32(id))
        engine.closedCaptionTap = tap
        tap.adopt(old.harvestForParking())
        try await waitFor { engine.subtitleTracks.contains { $0.id == id } }
    }
}
