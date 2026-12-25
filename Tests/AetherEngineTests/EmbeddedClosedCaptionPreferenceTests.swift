import Foundation
import Testing
@testable import AetherEngine

// `LoadOptions.embeddedClosedCaptionPreference`: which of CEA-608 and CEA-708 the tap decodes from
// captions embedded in the video, and which caption track each lands on. Every byte here is synthetic.
@Suite("Embedded closed caption preference: which format feeds which track", .timeLimit(.minutes(3)))
@MainActor
struct EmbeddedClosedCaptionPreferenceTests {

    private typealias Bytes = CEA708TestBytes

    private static let mainID = Int32(AetherEngine.a53ClosedCaptionTrackID)
    private static func serviceID(_ service: Int) -> Int32 {
        Int32(AetherEngine.cea708ClosedCaptionTrackIDBase + service)
    }

    private func makeTap(_ preference: EmbeddedClosedCaptionPreference) throws -> (AetherEngine, ClosedCaptionTap) {
        let engine = try AetherEngine()
        let tap = ClosedCaptionTap(engine: engine, ccStreamIndex: Self.mainID, preference: preference)
        engine.closedCaptionTap = tap
        return (engine, tap)
    }

    /// Feeds a tap frame by frame, the way decoded pictures deliver caption data, and keeps the
    /// DTVCC sequence number going across frames.
    private final class Feeder {
        let tap: ClosedCaptionTap
        var sequence = 0
        init(_ tap: ClosedCaptionTap) { self.tap = tap }

        /// One 608 pop-on caption, complete in the frame at `pts`.
        func caption608(_ text: String, at pts: Double) {
            tap.ingestA53Ordered(Bytes.popOn608(text), ptsSeconds: pts)
        }

        /// One 708 pop-on caption as a real stream sends it: the text goes into a hidden window at
        /// `pts`, and the window is shown 0.2 s later.
        func caption708(_ text: String, service: Int = 1, at pts: Double) {
            send708(Bytes.deleteWindows(0xFF) + Bytes.defineWindow(0, visible: false, rows: 1)
                    + Bytes.text(text), service: service, at: pts)
            send708(Bytes.displayWindows(0x01), service: service, at: pts + 0.2)
        }

        func send708(_ bytes: [UInt8], service: Int = 1, at pts: Double) {
            tap.ingestA53Ordered(Bytes.triplets(service: service, sequence: &sequence, bytes) + [Bytes.nullPair608],
                                 ptsSeconds: pts)
        }

        /// A 708 packet that holds nothing but null service blocks, as some encoders send all the time.
        func padding708(at pts: Double) {
            tap.ingestA53Ordered(Bytes.triplets(forPacket: Bytes.packet(sequence: sequence, [0x00, 0x00, 0x00]))
                                 + [Bytes.nullPair608], ptsSeconds: pts)
            sequence += 1
        }
    }

    private func texts(_ tap: ClosedCaptionTap, _ track: Int32) -> [String] {
        tap.cues(forTrack: track).compactMap(\.text)
    }

    // MARK: The three values

    @Test("prefer608 ignores CEA-708: one track, 608 text, as before 708 existed")
    func prefer608IgnoresCEA708() throws {
        let (_, tap) = try makeTap(.prefer608)
        let feed = Feeder(tap)
        feed.caption708("FROM SEVEN OH EIGHT", at: 1.0)
        feed.caption608("FROM SIX OH EIGHT", at: 1.1)
        #expect(texts(tap, Self.mainID) == ["FROM SIX OH EIGHT"])
        #expect(texts(tap, Self.serviceID(1)).isEmpty)
        #expect(tap.surfacedTrackIDs == [Self.mainID])
    }

    @Test("both gives 608 and CEA-708 a track each, with their own text")
    func bothKeepsFormatsApart() async throws {
        let (engine, tap) = try makeTap(.both)
        let feed = Feeder(tap)
        feed.caption708("FROM SEVEN OH EIGHT", at: 1.0)
        feed.caption608("FROM SIX OH EIGHT", at: 1.1)
        #expect(texts(tap, Self.mainID) == ["FROM SIX OH EIGHT"])
        #expect(texts(tap, Self.serviceID(1)) == ["FROM SEVEN OH EIGHT"])

        try await waitFor { engine.subtitleTracks.count == 2 }
        let main = try #require(engine.subtitleTracks.first { $0.id == Int(Self.mainID) })
        let service1 = try #require(engine.subtitleTracks.first { $0.id == Int(Self.serviceID(1)) })
        #expect(main.codec == "eia_608")
        #expect(service1.codec == "eia_708")
        #expect(AetherEngine.isEmbeddedClosedCaptionCodec(service1.codec))
        try await waitFor { engine.ccCueSnapshots[Self.serviceID(1)]?.isEmpty == false }
        #expect(engine.ccCueSnapshots[Self.serviceID(1)]?.compactMap(\.text) == ["FROM SEVEN OH EIGHT"])
        try await waitFor { engine.ccCueSnapshots[Self.mainID]?.isEmpty == false }
        #expect(engine.ccCueSnapshots[Self.mainID]?.compactMap(\.text) == ["FROM SIX OH EIGHT"])
    }

    @Test("prefer708 shows CEA-708 service 1 on the one main track and keeps 608 out")
    func prefer708UsesCEA708() async throws {
        let (engine, tap) = try makeTap(.prefer708)
        let feed = Feeder(tap)
        feed.caption708("FROM SEVEN OH EIGHT", at: 1.0)
        feed.caption608("FROM SIX OH EIGHT", at: 1.1)
        feed.caption708("SECOND", at: 3.0)
        feed.caption608("SECOND ON SIX OH EIGHT", at: 3.1)
        #expect(texts(tap, Self.mainID) == ["FROM SEVEN OH EIGHT", "SECOND"])
        #expect(texts(tap, Self.serviceID(1)).isEmpty)
        #expect(tap.surfacedTrackIDs == [Self.mainID])

        try await waitFor { !engine.subtitleTracks.isEmpty }
        #expect(engine.subtitleTracks.map(\.id) == [Int(Self.mainID)])
    }

    // MARK: Fallback

    @Test("prefer708 falls back to 608 when the CEA-708 packets are only padding")
    func prefer708FallsBackOnPaddingOnlyStream() throws {
        let (_, tap) = try makeTap(.prefer708)
        let feed = Feeder(tap)
        for frame in 0..<10 { feed.padding708(at: Double(frame) * 0.1) }
        feed.caption608("ONLY SIX OH EIGHT", at: 1.0)
        for frame in 11..<20 { feed.padding708(at: Double(frame) * 0.1) }
        #expect(texts(tap, Self.mainID) == ["ONLY SIX OH EIGHT"])
        #expect(tap.surfacedTrackIDs == [Self.mainID])
    }

    @Test("prefer708 hands the main track to 608 when CEA-708 goes quiet and takes it back when it returns")
    func prefer708FallsBackMidStream() throws {
        let (_, tap) = try makeTap(.prefer708)
        let feed = Feeder(tap)
        feed.caption708("SEVEN OH EIGHT", at: 1.0)
        // Inside the fallback window after the last 708 text: 608 stays out.
        feed.caption608("TOO SOON", at: 1.0 + ClosedCaptionTap.cea708FallbackSeconds)
        // 708 has written nothing for longer than the window: 608 takes over.
        feed.caption608("SIX OH EIGHT TAKES OVER", at: 20.0)
        feed.caption608("AND GOES ON", at: 22.0)
        // 708 comes back and owns the track again.
        feed.caption708("SEVEN OH EIGHT IS BACK", at: 30.0)
        feed.caption608("KEPT OUT AGAIN", at: 30.5)
        #expect(texts(tap, Self.mainID)
                == ["SEVEN OH EIGHT", "SIX OH EIGHT TAKES OVER", "AND GOES ON", "SEVEN OH EIGHT IS BACK"])
    }

    @Test("A CEA-708 clear does not blank the 608 caption while 608 holds the main track")
    func clearFrom708LeavesThe608CaptionUp() throws {
        let (_, tap) = try makeTap(.prefer708)
        let feed = Feeder(tap)
        feed.caption708("SEVEN OH EIGHT", at: 1.0)
        feed.caption608("SIX OH EIGHT TAKES OVER", at: 20.0)
        // 708 comes back with commands only: its windows are deleted, and no text follows yet.
        feed.send708(Bytes.deleteWindows(0xFF), at: 21.0)
        feed.send708(Bytes.defineWindow(0, visible: true, rows: 1) + Bytes.clearWindows(0x01), at: 21.5)
        let last = try #require(tap.cues(forTrack: Self.mainID).last)
        #expect(last.text == "SIX OH EIGHT TAKES OVER")
        #expect(last.endTime > 21.5)
    }

    @Test("A 608 erase takes the 608 caption down while CEA-708 is still loading its next one")
    func eraseFrom608ClearsThe608CaptionDuringHandBack() throws {
        let (_, tap) = try makeTap(.prefer708)
        let feed = Feeder(tap)
        feed.caption708("SEVEN OH EIGHT", at: 1.0)
        feed.caption608("SIX OH EIGHT TAKES OVER", at: 20.0)
        // 708 comes back and loads a caption into a hidden window. It counts as alive from here.
        feed.send708(Bytes.deleteWindows(0xFF) + Bytes.defineWindow(0, visible: false, rows: 1)
                     + Bytes.text("NOT SHOWN YET"), at: 24.0)
        tap.ingestA53Ordered(Bytes.erase608, ptsSeconds: 25.0)
        let last = try #require(tap.cues(forTrack: Self.mainID).last)
        #expect(last.text == "SIX OH EIGHT TAKES OVER")
        #expect(last.endTime == 25.0)
        // A new 608 caption is still kept out: 708 owns the next one.
        feed.caption608("KEPT OUT", at: 25.5)
        feed.send708(Bytes.displayWindows(0x01), at: 26.0)
        #expect(texts(tap, Self.mainID) == ["SEVEN OH EIGHT", "SIX OH EIGHT TAKES OVER", "NOT SHOWN YET"])
    }

    // MARK: Which services become tracks

    @Test("A CEA-708 service that only sends commands never becomes a track")
    func commandOnlyServiceIsNotATrack() throws {
        let (_, tap) = try makeTap(.both)
        let feed = Feeder(tap)
        feed.caption708("REAL TEXT", service: 1, at: 1.0)
        for service in 2...6 { feed.send708(Bytes.deleteWindows(0x0F), service: service, at: 2.0) }
        feed.send708(Bytes.defineWindow(0, visible: true, rows: 2) + Bytes.carriageReturn, service: 7, at: 2.0)
        #expect(tap.surfacedTrackIDs == [Self.serviceID(1)])
    }

    @Test("A second CEA-708 service with text gets a track of its own under prefer708 too")
    func secondServiceGetsATrack() async throws {
        let (engine, tap) = try makeTap(.prefer708)
        let feed = Feeder(tap)
        feed.caption708("ENGLISH", service: 1, at: 1.0)
        feed.caption708("ESPANOL", service: 2, at: 1.0)
        #expect(texts(tap, Self.mainID) == ["ENGLISH"])
        #expect(texts(tap, Self.serviceID(2)) == ["ESPANOL"])
        #expect(tap.surfacedTrackIDs == [Self.mainID, Self.serviceID(2)])

        try await waitFor { engine.subtitleTracks.count == 2 }
        let second = try #require(engine.subtitleTracks.first { $0.id == Int(Self.serviceID(2)) })
        #expect(second.codec == "eia_708")
        #expect(second.name.contains("2"))
    }

    // MARK: The shared path in front of the decoder

    @Test("CEA-708 in H.264 SEI is put back in presentation order before packets are assembled")
    func seiInDecodeOrderIsReordered() throws {
        let (_, tap) = try makeTap(.both)
        // One caption, two triplets per picture, so its packets span several pictures.
        var sequence = 0
        let caption = Bytes.triplets(service: 1, sequence: &sequence,
                                     Bytes.defineWindow(0, visible: false, rows: 1)
                                     + Bytes.text("PRESENTATION ORDER") + Bytes.displayWindows(0x01))
        var pictures: [[CCDataParser.CCTriplet]] = stride(from: 0, to: caption.count, by: 2).map {
            Array(caption[$0..<min($0 + 2, caption.count)]) + [Bytes.nullPair608]
        }
        while pictures.count % 3 != 1 { pictures.append([Bytes.nullPair608]) }
        pictures += [[Bytes.nullPair608], [Bytes.nullPair608], [Bytes.nullPair608]]   // lets the last group drain

        // Decode order of an I/P picture followed by its two B pictures: 0, 3, 1, 2, 6, 4, 5, ...
        var decodeOrder = [0]
        for anchor in stride(from: 3, to: pictures.count, by: 3) { decodeOrder += [anchor, anchor - 2, anchor - 1] }
        #expect(decodeOrder.sorted() == Array(0..<pictures.count))
        let run = tap.beginRun(at: 0)
        for (dts, picture) in decodeOrder.enumerated() {
            let unit = Bytes.h264AccessUnit(pictures[picture])
            let triplets = unit.withUnsafeBufferPointer {
                A53SEIParser.triplets(in: $0.baseAddress!, size: $0.count, codec: .h264, framing: .annexB)
            }
            #expect(triplets == pictures[picture])
            // PTS runs one frame ahead of DTS, as with one frame of reorder delay.
            tap.ingestA53(triplets, ptsSeconds: Double(picture + 1) / 30, dtsSeconds: Double(dts) / 30, run: run)
        }
        #expect(texts(tap, Self.serviceID(1)) == ["PRESENTATION ORDER"])
    }

    @Test("A seek keeps every caption track's cues, and reading a stretch again does not double them")
    func seekKeepsEveryTrack() throws {
        let (_, tap) = try makeTap(.both)
        let feed = Feeder(tap)
        feed.caption708("SEVEN OH EIGHT", at: 1.0)
        feed.caption608("SIX OH EIGHT", at: 1.1)
        tap.beginRun(at: 50)
        feed.caption708("LATER", at: 50.0)
        tap.beginRun(at: 0)
        feed.caption708("SEVEN OH EIGHT", at: 1.0)
        feed.caption608("SIX OH EIGHT", at: 1.1)
        #expect(texts(tap, Self.mainID) == ["SIX OH EIGHT"])
        #expect(texts(tap, Self.serviceID(1)) == ["SEVEN OH EIGHT", "LATER"])
    }

    @Test("A half-sent CEA-708 caption does not leak into the run after a seek")
    func seekDropsHalfSentText() throws {
        let (_, tap) = try makeTap(.prefer708)
        let feed = Feeder(tap)
        feed.send708(Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("OLD PLACE"), at: 1.0)
        tap.beginRun(at: 50)
        feed.send708(Bytes.displayWindows(0x01), at: 50.0)
        #expect(texts(tap, Self.mainID).isEmpty)
    }

    @Test("The first erase after a seek ends a caption the new run did not see start",
          arguments: [EmbeddedClosedCaptionPreference.prefer708, .both])
    func firstEraseAfterSeekCounts(preference: EmbeddedClosedCaptionPreference) throws {
        let (_, tap) = try makeTap(preference)
        let feed = Feeder(tap)
        feed.caption708("KEPT", at: 10.0)
        tap.beginRun(at: 12)
        feed.send708(Bytes.deleteWindows(0xFF), at: 13.0)
        #expect(tap.cues(forTrack: tap.trackID(forService: 1)).map(\.endTime) == [13.0])
    }

    @Test("A CEA-708 service that only erases leaves a 608 caption alone")
    func commandOnlyServiceDoesNotClaimTheTrack() throws {
        let (_, tap) = try makeTap(.prefer708)
        let feed = Feeder(tap)
        feed.send708(Bytes.deleteWindows(0xFF), at: 0.5)
        #expect(!tap.mainTrackIsFedBy708)
        feed.caption608("SIX", at: 1.0)
        tap.beginRun(at: 2)
        feed.send708(Bytes.deleteWindows(0xFF), at: 3.0)
        #expect(tap.cues(forTrack: Self.mainID).map(\.endTime) == [13.0])
        #expect(!tap.mainTrackIsFedBy708)
    }

    @Test("Parked 608 captions fill the stretches where CEA-708 was silent")
    func parked608FillsSilentStretches() throws {
        let (_, parked) = try makeTap(.both)
        let feed = Feeder(parked)
        feed.caption608("COPY A", at: 0.9)
        feed.caption708("A", at: 1.0)
        feed.send708(Bytes.deleteWindows(0xFF), at: 4.0)
        feed.caption608("ADVERT", at: 20.0)
        feed.caption608("ADVERT TWO", at: 24.0)
        feed.caption608("COPY B", at: 40.0)
        feed.caption708("B", at: 40.1)
        let (_, tap) = try makeTap(.prefer708)
        tap.adopt(parked.harvestForParking())
        #expect(texts(tap, Self.mainID) == ["A", "ADVERT", "ADVERT TWO", "B"])
    }

    @Test("Painted CEA-708 text shows after its quiet period when the pictures after it carry no caption data")
    func quietPeriodRunsWithoutCaptionData() throws {
        let (_, tap) = try makeTap(.prefer708)
        var sequence = 0
        let painted = Bytes.triplets(service: 1, sequence: &sequence,
                                     Bytes.defineWindow(0, visible: true, rows: 1) + Bytes.text("PAINTED"))
        tap.ingestA53Ordered(painted, ptsSeconds: 10.0)
        tap.ingestA53Ordered([], ptsSeconds: 10.6)
        #expect(texts(tap, Self.mainID) == ["PAINTED"])

        // The producer route: the picture's group also has to leave the reorder buffer.
        let (_, live) = try makeTap(.prefer708)
        let run = live.beginRun(at: 0)
        live.ingestA53(painted, ptsSeconds: 10.0, dtsSeconds: 9.9, run: run)
        live.ingestA53([], ptsSeconds: 10.6, dtsSeconds: 10.6, run: run)
        #expect(texts(live, Self.mainID) == ["PAINTED"])
    }

    @Test("After a seek the lagging 608 copy does not cut a kept CEA-708 caption")
    func seekHolds608BackFrom708Track() throws {
        let (_, tap) = try makeTap(.prefer708)
        let feed = Feeder(tap)
        feed.caption708("HELLO THERE", at: 9.8)
        feed.send708(Bytes.deleteWindows(0xFF), at: 14.0)
        feed.caption608("ADVERT", at: 20.0)   // the viewer leaves from a stretch 608 fed
        tap.beginRun(at: 10.05)
        let erase608 = CCDataParser.CCTriplet(type: 0, data0: 0x94, data1: 0x2C)
        tap.ingestA53Ordered([erase608], ptsSeconds: 10.2)
        feed.caption608("THERE", at: 10.3)
        #expect(texts(tap, Self.mainID) == ["HELLO THERE", "ADVERT"])
        #expect(tap.cues(forTrack: Self.mainID).first?.endTime == 14.0)
        feed.caption608("NO 708 HERE", at: 16.0)
        #expect(texts(tap, Self.mainID) == ["HELLO THERE", "NO 708 HERE", "ADVERT"])
    }

    @Test("Text loaded early and shown late still holds the 608 copy back")
    func displayCountsAsAlive() throws {
        let (_, tap) = try makeTap(.prefer708)
        let feed = Feeder(tap)
        feed.send708(Bytes.defineWindow(0, visible: false, rows: 1) + Bytes.text("SEVEN"), at: 0)
        feed.send708(Bytes.displayWindows(0x01), at: 4.8)
        feed.caption608("SIX", at: 5.2)
        #expect(texts(tap, Self.mainID) == ["SEVEN"])
    }

    @Test("Parked captions of a mixed main track are split by the format each came from")
    func mixedMainTrackIsSplitPerCue() throws {
        let (_, parked) = try makeTap(.prefer708)
        let feed = Feeder(parked)
        feed.caption708("SEVEN", at: 1.0)
        feed.caption608("ADVERT", at: 20.0)
        let (_, tap) = try makeTap(.both)
        tap.adopt(parked.harvestForParking())
        #expect(texts(tap, Self.serviceID(1)) == ["SEVEN"])
        #expect(texts(tap, Self.mainID) == ["ADVERT"])
    }

    @Test("A second reload before any caption still knows that CEA-708 fed the main track")
    func sourceSurvivesASecondReload() throws {
        let (engine, tap) = try makeTap(.prefer708)
        engine.loadedURL = URL(fileURLWithPath: "/synthetic.ts")
        engine.reselectEmbeddedSubtitleAfterReload(
            index: Int(Self.mainID), startAt: 0, mainTrackWasFedBy708: true, preference: .prefer708)
        #expect(tap.mainTrackIsFedBy708)
        #expect(engine.captureSubtitleSessionCarryover().mainCaptionTrackFedBy708)
    }

    @Test("Timestamps that restart on their own drop every track's cues")
    func restartedClockDropsEveryTrack() throws {
        let (_, tap) = try makeTap(.both)
        let feed = Feeder(tap)
        feed.caption708("SEVEN OH EIGHT", at: 100.0)
        feed.caption608("SIX OH EIGHT", at: 100.5)
        feed.caption608("NEW CLOCK", at: 1.0)
        #expect(texts(tap, Self.mainID) == ["NEW CLOCK"])
        #expect(texts(tap, Self.serviceID(1)).isEmpty)
    }

    @Test("Parked captions come back on the track the next session's preference shows them on")
    func parkedCaptionsFollowThePreference() async throws {
        func resumed(from old: EmbeddedClosedCaptionPreference, to new: EmbeddedClosedCaptionPreference)
            throws -> (AetherEngine, ClosedCaptionTap) {
            let (_, parked) = try makeTap(old)
            let feed = Feeder(parked)
            feed.caption708("SEVEN", at: 1.0)
            feed.caption608("SIX", at: 1.3)
            feed.caption708("SECOND", service: 2, at: 2.0)
            let (engine, tap) = try makeTap(new)
            tap.adopt(parked.harvestForParking())
            return (engine, tap)
        }
        let (engine, same) = try resumed(from: .both, to: .both)
        #expect(texts(same, Self.mainID) == ["SIX"])
        #expect(texts(same, Self.serviceID(1)) == ["SEVEN"])
        try await waitFor { engine.subtitleTracks.count == 3 }
        try await waitFor { engine.ccCueSnapshots[Self.serviceID(2)]?.compactMap(\.text) == ["SECOND"] }

        let (_, merged) = try resumed(from: .both, to: .prefer708)
        #expect(texts(merged, Self.mainID) == ["SEVEN"])
        #expect(merged.mainTrackIsFedBy708)
        #expect(merged.surfacedTrackIDs == [Self.mainID, Self.serviceID(2)])

        let (_, split) = try resumed(from: .prefer708, to: .both)
        #expect(texts(split, Self.serviceID(1)) == ["SEVEN"])
        #expect(split.surfacedTrackIDs == [Self.serviceID(1), Self.serviceID(2)])

        let (_, only608) = try resumed(from: .both, to: .prefer608)
        #expect(texts(only608, Self.mainID) == ["SIX"])
        #expect(only608.surfacedTrackIDs == [Self.mainID])
    }

    // MARK: Engine side

    @Test("Snapshots are ordered per track: one track's newer sequence does not block another's")
    func snapshotOrderIsPerTrack() throws {
        let (engine, tap) = try makeTap(.both)
        let cue = { (text: String) in [SubtitleCue(id: 1, startTime: 1, endTime: 2, body: .text(text))] }
        engine.updateClosedCaptionCues(cue("service"), seq: 6, ccStreamIndex: Self.serviceID(1), from: tap)
        engine.updateClosedCaptionCues(cue("main"), seq: 5, ccStreamIndex: Self.mainID, from: tap)
        #expect(engine.ccCueSnapshots[Self.mainID]?.compactMap(\.text) == ["main"])
        engine.updateClosedCaptionCues(cue("stale"), seq: 4, ccStreamIndex: Self.mainID, from: tap)
        #expect(engine.ccCueSnapshots[Self.mainID]?.compactMap(\.text) == ["main"])
    }

    @Test("A session start drops the synthetic CEA-708 tracks its preference cannot feed")
    func sessionStartDropsUnfedTracks() throws {
        let track = { (id: Int, codec: String) in
            TrackInfo(id: id, name: "CC", codec: codec, language: nil, isDefault: false)
        }
        let base = AetherEngine.cea708ClosedCaptionTrackIDBase
        let carried = [track(Int(Self.mainID), "eia_608"), track(base + 1, "eia_708"), track(base + 2, "eia_708")]
        for (preference, kept) in [(EmbeddedClosedCaptionPreference.both, [Int(Self.mainID), base + 1, base + 2]),
                                   (.prefer708, [Int(Self.mainID), base + 2]),
                                   (.prefer608, [Int(Self.mainID)])] {
            let engine = try AetherEngine()
            engine.subtitleTracks = carried
            engine.resetClosedCaptionStateForSessionStart(preference: preference)
            #expect(engine.subtitleTracks.map(\.id) == kept)
        }
    }

    @Test("A session start under prefer708 lists the main track where service 1 had its own")
    func sessionStartMovesServiceOneToTheMainTrack() throws {
        let base = AetherEngine.cea708ClosedCaptionTrackIDBase
        let engine = try AetherEngine()
        // A stream without 608, played under `.both`: the main track was never listed.
        engine.subtitleTracks = [base + 1, base + 2].map {
            TrackInfo(id: $0, name: "CC", codec: "eia_708", language: nil, isDefault: false)
        }
        engine.resetClosedCaptionStateForSessionStart(preference: .prefer708)
        #expect(engine.subtitleTracks.map(\.id) == [Int(Self.mainID), base + 2])
        #expect(engine.subtitleTracks.first?.codec == "eia_608")
    }

    @Test("After a reload a selected CEA-708 service follows its text to the track that carries it now")
    func reloadMovesTheSelectionWithThePreference() {
        let base = AetherEngine.cea708ClosedCaptionTrackIDBase
        let main = Int(Self.mainID)
        let moved = { (index: Int, preference: EmbeddedClosedCaptionPreference) in
            AetherEngine.closedCaptionSelectionAfterReload(index, preference: preference, mainTrack: main)
        }
        // Still a track of its own.
        #expect(moved(base + 1, .both) == base + 1)
        #expect(moved(base + 2, .prefer708) == base + 2)
        // Service 1 feeds the main track under prefer708, and its 608 copy does under prefer608.
        #expect(moved(base + 1, .prefer708) == main)
        #expect(moved(base + 1, .prefer608) == main)
        // Another service has no 608 copy: subtitles go off.
        #expect(moved(base + 2, .prefer608) == nil)
        // Anything that is not a 708 service track is left alone.
        #expect(moved(main, .prefer608) == main)
        #expect(moved(main, .both) == main)
        #expect(moved(3, .prefer708) == 3)
    }

    @Test("After a reload to both, a selected main track that CEA-708 fed follows that text to service 1's track")
    func reloadToBothMovesAMainTrackFedBy708() {
        let base = AetherEngine.cea708ClosedCaptionTrackIDBase
        let main = Int(Self.mainID)
        let moved = { (index: Int, preference: EmbeddedClosedCaptionPreference, fedBy708: Bool) in
            AetherEngine.closedCaptionSelectionAfterReload(
                index, preference: preference, mainTrack: main, mainTrackFedBy708: fedBy708)
        }
        #expect(moved(main, .both, true) == base + 1)
        // 608 fed it: the main track still carries that text under `.both`.
        #expect(moved(main, .both, false) == main)
        // The main track keeps the text under the other two values, whichever format fed it.
        #expect(moved(main, .prefer708, true) == main)
        #expect(moved(main, .prefer608, true) == main)
        // A demuxable caption stream and other subtitle streams are not the A/53 main track.
        #expect(moved(3, .both, true) == 3)
        #expect(moved(base + 2, .both, true) == base + 2)
    }

    @Test("A stream with only CEA-708 keeps its captions through a reload from prefer708 to both")
    func reloadToBothKeepsCaptionsOnA708OnlyStream() async throws {
        let base = AetherEngine.cea708ClosedCaptionTrackIDBase
        let (engine, tap) = try makeTap(.prefer708)
        engine.loadedURL = URL(fileURLWithPath: "/synthetic.ts")
        engine.selectSubtitleTrack(index: Int(Self.mainID), startAt: 0)
        Feeder(tap).caption708("BEFORE THE RELOAD", at: 1.0)
        try await waitFor { engine.subtitleCues.contains { $0.text == "BEFORE THE RELOAD" } }
        let carryover = engine.captureSubtitleSessionCarryover()
        #expect(carryover.activeSubtitleTrackIndex == Int(Self.mainID))
        #expect(carryover.mainCaptionTrackFedBy708)

        // The reload: a new session and a new tap under `.both`, then the selection is restored.
        engine.resetClosedCaptionStateForSessionStart(preference: .both)
        let reloaded = ClosedCaptionTap(engine: engine, ccStreamIndex: Self.mainID, preference: .both)
        engine.closedCaptionTap = reloaded
        engine.reselectEmbeddedSubtitleAfterReload(
            index: Int(Self.mainID), startAt: 0, mainTrackWasFedBy708: carryover.mainCaptionTrackFedBy708,
            preference: .both)
        #expect(engine.activeSubtitleTrackIndex == base + 1)
        Feeder(reloaded).caption708("AFTER THE RELOAD", at: 2.0)
        try await waitFor { engine.subtitleCues.contains { $0.text == "AFTER THE RELOAD" } }
    }

    @Test("A selection restored from a parked snapshot brings along which format fed the main track")
    func parkedSnapshotCarriesTheMainTrackSource() {
        var parked = SubtitleSessionCarryover()
        parked.activeSubtitleTrackIndex = Int(Self.mainID)
        parked.mainCaptionTrackFedBy708 = true
        // The live session lost its selection in the background; the parked one is restored.
        let merged = AetherEngine.mergedSubtitleCarryover(live: SubtitleSessionCarryover(), snapshot: parked)
        #expect(merged.activeSubtitleTrackIndex == Int(Self.mainID))
        #expect(merged.mainCaptionTrackFedBy708)
        // A live selection wins, with its own answer.
        var live = SubtitleSessionCarryover()
        live.activeSubtitleTrackIndex = 3
        #expect(AetherEngine.mergedSubtitleCarryover(live: live, snapshot: parked).mainCaptionTrackFedBy708 == false)
    }

    @Test("A main track that CEA-608 fed stays selected through a reload from prefer708 to both")
    func reloadToBothLeavesAMainTrackFedBy608() async throws {
        let (engine, tap) = try makeTap(.prefer708)
        engine.loadedURL = URL(fileURLWithPath: "/synthetic.ts")
        engine.selectSubtitleTrack(index: Int(Self.mainID), startAt: 0)
        Feeder(tap).caption608("FROM 608", at: 1.0)
        try await waitFor { engine.subtitleCues.contains { $0.text == "FROM 608" } }
        let carryover = engine.captureSubtitleSessionCarryover()
        #expect(carryover.mainCaptionTrackFedBy708 == false)
        engine.resetClosedCaptionStateForSessionStart(preference: .both)
        engine.closedCaptionTap = ClosedCaptionTap(engine: engine, ccStreamIndex: Self.mainID, preference: .both)
        engine.reselectEmbeddedSubtitleAfterReload(
            index: Int(Self.mainID), startAt: 0, mainTrackWasFedBy708: carryover.mainCaptionTrackFedBy708,
            preference: .both)
        #expect(engine.activeSubtitleTrackIndex == Int(Self.mainID))
    }

    @Test("A reload under prefer708 leaves service 1's selection on the main track, where its cues arrive")
    func reselectingAfterReloadLandsOnTheFedTrack() async throws {
        let base = AetherEngine.cea708ClosedCaptionTrackIDBase
        let (engine, tap) = try makeTap(.prefer708)
        engine.loadedURL = URL(fileURLWithPath: "/synthetic.ts")
        // Played under `.both` with service 1 selected; the session rebuild keeps the track list.
        engine.subtitleTracks = [base + 1, base + 2].map {
            TrackInfo(id: $0, name: "CC", codec: "eia_708", language: nil, isDefault: false)
        }
        engine.resetClosedCaptionStateForSessionStart(preference: .prefer708)
        engine.closedCaptionTap = tap
        engine.reselectEmbeddedSubtitleAfterReload(
            index: base + 1, startAt: 0, mainTrackWasFedBy708: false, preference: .prefer708)
        #expect(engine.activeSubtitleTrackIndex == Int(Self.mainID))
        Feeder(tap).caption708("AFTER THE RELOAD", at: 1.0)
        try await waitFor { engine.subtitleCues.contains { $0.text == "AFTER THE RELOAD" } }
    }

    @Test("A caption track selected before the tap has listed it is fed by the tap, not by a stream reader")
    func selectingAnUnlistedCaptionTrackWaitsForTheTap() async throws {
        // After a reload that probes again, the track list is rebuilt and the selection is restored first.
        let (engine, tap) = try makeTap(.prefer708)
        engine.loadedURL = URL(fileURLWithPath: "/synthetic.ts")
        #expect(engine.subtitleTracks.isEmpty)
        engine.reselectEmbeddedSubtitleAfterReload(
            index: AetherEngine.cea708ClosedCaptionTrackIDBase + 1, startAt: 0, mainTrackWasFedBy708: false,
            preference: .prefer708)
        #expect(engine.activeSubtitleTrackIndex == Int(Self.mainID))
        #expect(engine.subtitleDrainTargets[.primary] == nil)
        Feeder(tap).caption708("LISTED LATER", at: 1.0)
        try await waitFor { engine.subtitleCues.contains { $0.text == "LISTED LATER" } }
        #expect(engine.subtitleTracks.map(\.id) == [Int(Self.mainID)])
    }

    @Test("A reload under prefer608 turns subtitles off when the selected service has no 608 copy")
    func reselectingAfterReloadClearsAnUnfedService() throws {
        let base = AetherEngine.cea708ClosedCaptionTrackIDBase
        let engine = try AetherEngine()
        engine.loadedURL = URL(fileURLWithPath: "/synthetic.ts")
        engine.subtitleTracks = [TrackInfo(id: base + 2, name: "CC", codec: "eia_708", language: nil, isDefault: false)]
        engine.selectSubtitleTrack(index: base + 2, startAt: 0)
        #expect(engine.activeSubtitleTrackIndex == base + 2)
        engine.resetClosedCaptionStateForSessionStart(preference: .prefer608)
        engine.reselectEmbeddedSubtitleAfterReload(
            index: base + 2, startAt: 0, mainTrackWasFedBy708: false, preference: .prefer608)
        #expect(engine.activeSubtitleTrackIndex == nil)
        #expect(engine.isSubtitleActive == false)
    }

    @Test("Synthetic caption tracks are never taken for a demuxable caption stream")
    func syntheticTracksAreNotDemuxable() throws {
        let engine = try AetherEngine()
        let base = AetherEngine.cea708ClosedCaptionTrackIDBase
        engine.subtitleTracks = [
            TrackInfo(id: base + 1, name: "CC", codec: "eia_708", language: nil, isDefault: false),
            TrackInfo(id: Int(Self.mainID), name: "CC", codec: "eia_608", language: nil, isDefault: false),
        ]
        #expect(engine.demuxableClosedCaptionTrack == nil)
        engine.subtitleTracks.append(TrackInfo(id: 2, name: "CC", codec: "eia_608", language: nil, isDefault: false))
        #expect(engine.demuxableClosedCaptionTrack?.id == 2)
        #expect(base + 63 < AetherEngine.externalSubtitleTrackIDBase)
        #expect(!AetherEngine.isSyntheticClosedCaptionTrackID(base))
    }

    @Test("LoadOptions starts with the engine default, set in one place")
    func defaultComesFromOnePlace() {
        #expect(LoadOptions().embeddedClosedCaptionPreference == EmbeddedClosedCaptionPreference.engineDefault)
        var options = LoadOptions()
        options.embeddedClosedCaptionPreference = .prefer608
        #expect(options != LoadOptions(embeddedClosedCaptionPreference: .prefer708))
    }
}
