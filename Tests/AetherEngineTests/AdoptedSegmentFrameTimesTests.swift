// AE#1319: a session that adopts a parked session's segments starts its producer past them, and only the
// producer reports `NativeVideoFrameTime`, so the whole adopted stretch played without a frame time.
import CoreMedia
import Foundation
import Testing
@testable import AetherEngine

private let witness = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/restart-witness-av.mp4")
private let witnessExists = FileManager.default.fileExists(atPath: witness.path)

private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [NativeVideoFrameTime] = []
    func record(_ frame: NativeVideoFrameTime) { lock.lock(); frames.append(frame); lock.unlock() }
    var all: [NativeVideoFrameTime] { lock.lock(); defer { lock.unlock() }; return frames }
}

@Suite("AE#1319: adopted segments report their frame times", .serialized, .timeLimit(.minutes(3)))
struct AdoptedSegmentFrameTimesTests {

    private struct Frame: Equatable {
        let source: CMTime, item: CMTime, segment: Int, isKeyframe: Bool
        init(_ frame: NativeVideoFrameTime) {
            source = frame.source; item = frame.item
            segment = frame.segmentIndex; isKeyframe = frame.isKeyframe
        }
    }

    private func makeSession(_ store: ParkedSegmentSessionStore, start: Double? = nil,
                             observer: Collector?) -> HLSVideoEngine {
        let engine = HLSVideoEngine(url: witness, dvModeAvailable: false)
        engine.parkingStore = store
        engine.parkingOptions = LoadOptions().normalizedForSessionParking
        engine.initialStartSeconds = start
        if let observer { engine.setNativeVideoFrameTimeObserver { observer.record($0) } }
        return engine
    }

    /// Cuts every segment, then parks the session.
    private func playThroughAndPark(_ engine: HLSVideoEngine, _ store: ParkedSegmentSessionStore) async throws {
        _ = try engine.start()
        let provider = try #require(engine.provider)
        for index in 0..<engine.segmentPlan.count {
            #expect(provider.mediaSegment(at: index) != nil)
        }
        engine.parksSegmentsAtStop = true
        engine.stop()
        try await waitFor { store.parkedBytes > 0 }
    }

    @Test("AE#1319: the second and the third load report what the first one muxed, under one newer epoch",
          .enabled(if: witnessExists, "run Scripts/fetch-fixtures.sh to generate the witness clip"))
    func adoptedSegmentsReport() async throws {
        let store = ParkedSegmentSessionStore()
        defer { store.discard(reason: "test finished") }
        let muxed = Collector()
        let first = makeSession(store, observer: muxed)
        try await playThroughAndPark(first, store)
        let expected = muxed.all.map(Frame.init)
        try #require(expected.count > 24)
        var newestEpoch = try #require(muxed.all.map(\.epoch).max())

        for load in 2...3 {
            let adopted = Collector()
            let session = makeSession(store, start: 4.5, observer: adopted)
            try await playThroughAndPark(session, store)
            #expect(session.initialProducerBaseIndex > 0, "load \(load) adopted nothing")
            let frames = adopted.all
            #expect(Set(frames.map(\.epoch)).count == 1, "the first muxed frame retired the replayed ones")
            #expect(frames.allSatisfy { $0.epoch > newestEpoch })
            // The producer opens on the last segment itself and may drop its leading pictures, so
            // only the adopted ones have to match frame for frame.
            let frontier = session.initialProducerBaseIndex
            #expect(frames.map(Frame.init).filter { $0.segment < frontier }
                    == expected.filter { $0.segment < frontier })
            #expect(frames.contains { $0.segmentIndex == frontier })
            newestEpoch = try #require(frames.map(\.epoch).max())
        }
    }

    @Test("AE#1319: an observer the first session did not have gets the adopted frames too",
          .enabled(if: witnessExists, "run Scripts/fetch-fixtures.sh to generate the witness clip"))
    func observerInstalledForTheSecondLoadOnly() async throws {
        let store = ParkedSegmentSessionStore()
        defer { store.discard(reason: "test finished") }
        try await playThroughAndPark(makeSession(store, observer: nil), store)
        let adopted = Collector()
        try await playThroughAndPark(makeSession(store, observer: adopted), store)
        #expect(adopted.all.contains { $0.segmentIndex == 0 && $0.isKeyframe })
    }

    @Test("AE#1319: a restarted producer reports the adopted segments again, under its own epoch",
          .enabled(if: witnessExists, "run Scripts/fetch-fixtures.sh to generate the witness clip"))
    func restartReportsAgain() async throws {
        let store = ParkedSegmentSessionStore()
        defer { store.discard(reason: "test finished") }
        let first = makeSession(store, observer: nil)
        try await playThroughAndPark(first, store)
        let collector = Collector()
        let session = makeSession(store, observer: collector)
        _ = try session.start()
        defer { session.stop() }
        let last = session.segmentPlan.count - 1
        #expect(try #require(session.provider).mediaSegment(at: last) != nil)
        let before = try #require(collector.all.map(\.epoch).max())
        session.requestRestart(at: last, authoritative: true)
        try await waitFor { collector.all.contains { $0.epoch > before && $0.segmentIndex == last } }
        let newest = try #require(collector.all.map(\.epoch).max())
        #expect(Set(collector.all.filter { $0.epoch == newest }.map(\.segmentIndex)).isSuperset(of: 0..<last))
    }

    @Test("AE#1319: the adopted start's keyframe lead counts for the first placement only, across loads too",
          .enabled(if: witnessExists, "run Scripts/fetch-fixtures.sh to generate the witness clip"))
    func keyframeLeadCountsOnce() async throws {
        let store = ParkedSegmentSessionStore()
        defer { store.discard(reason: "test finished") }
        try await playThroughAndPark(makeSession(store, observer: nil), store)

        // The clip is an MP4 with two frames of reorder: a keyframe presents 0.083 s past its advertised start.
        // Resumed twice at the same segment: the second load finds the mark the first one left there.
        var start = 0
        for load in 2...3 {
            let resumed = makeSession(store, start: 4.5, observer: nil)
            _ = try resumed.start()
            start = try #require(resumed.segmentPlan.lastIndex { $0.startSeconds <= 4.5 })
            try #require(start > 0 && resumed.epochAxisByIndex.opening(at: start)?.gateBackoffSeconds == 0)
            let carried = try #require(resumed.epochAxisByIndex.carried(at: start))
            resumed.handleSegmentPlaced(at: start)
            #expect(abs(resumed.playlistShiftSeconds - carried - 2.0 / 24) < 0.002, "load \(load)")
            let axis = resumed.playlistShiftSeconds
            resumed.handleSegmentPlaced(at: start)
            #expect(resumed.playlistShiftSeconds == axis)
            resumed.parksSegmentsAtStop = true
            resumed.stop()
            try await waitFor { store.parkedBytes > 0 }
        }

        // A later load from the top plays into that segment, where it adds nothing.
        let fromTop = makeSession(store, observer: nil)
        _ = try fromTop.start()
        defer { fromTop.stop() }
        fromTop.handleSegmentPlaced(at: 0)
        let top = fromTop.playlistShiftSeconds
        fromTop.handleSegmentPlaced(at: start)
        #expect(abs(fromTop.playlistShiftSeconds - top) < 0.002)
    }

    /// The witness clip has closed GOPs, so the delivery states the 0.25 s lead of an open-GOP keyframe.
    @Test("a quick second seek keeps the rebuilt landing's lead, and the next placement does not add it again",
          .enabled(if: witnessExists, "run Scripts/fetch-fixtures.sh to generate the witness clip"))
    func seekLandingLeadSurvivesASecondSeekAndDoesNotCompose() throws {
        let engine = HLSVideoEngine(url: witness, dvModeAvailable: false)
        _ = try engine.start()
        defer { engine.stop() }
        let last = engine.segmentPlan.count - 1
        #expect(try #require(engine.provider).mediaSegment(at: last) != nil)
        engine.handleSegmentPlaced(at: 0)
        engine.resolveUnreadablePlacement(heldInBuffer: true, answered: true)
        let top = engine.playlistShiftSeconds
        let start = engine.segmentPlan[last].startSeconds
        let carried = try #require(engine.epochAxisByIndex.carried(at: last))
        let run = (start, start + 6)

        engine.snapAxisAfterSeek(landingItemSeconds: start + 1, landingIsPlaced: false)
        engine.recordSegmentDelivery(index: last, delivered: true, heldStartOffset: 0,
                                     openingSyncSeconds: start + 0.25)
        engine.snapAxisAfterSeek(landingItemSeconds: start + 2, landingIsPlaced: true, landingRange: run)
        #expect(engine.applyLandingAxisReading(landingItemSeconds: start + 2, ranges: [run]))
        #expect(abs(engine.playlistShiftSeconds - carried - 0.25) < 0.002)

        engine.handleSegmentPlaced(at: 0)
        #expect(abs(engine.playlistShiftSeconds - top) < 0.002)
    }

    @Test("a seek back to the adopted start still reads the keyframe lead after that segment is placed",
          .enabled(if: witnessExists, "run Scripts/fetch-fixtures.sh to generate the witness clip"))
    func seekBackToTheAdoptedStart() async throws {
        let store = ParkedSegmentSessionStore()
        defer { store.discard(reason: "test finished") }
        try await playThroughAndPark(makeSession(store, observer: nil), store)
        let engine = makeSession(store, start: 4.5, observer: nil)
        _ = try engine.start()
        defer { engine.stop() }
        let index = try #require(engine.segmentPlan.lastIndex { $0.startSeconds <= 4.5 })
        let start = engine.segmentPlan[index].startSeconds
        let carried = try #require(engine.epochAxisByIndex.carried(at: index))
        engine.handleSegmentPlaced(at: index)
        engine.resolveUnreadablePlacement(heldInBuffer: true, answered: true)

        engine.snapAxisAfterSeek(landingItemSeconds: start + 1, landingIsPlaced: false)
        engine.handleSegmentPlaced(at: index)
        engine.recordSegmentDelivery(index: index, delivered: true, heldStartOffset: 0,
                                     openingSyncSeconds: start + 0.25)
        engine.resolveUnreadablePlacement(heldInBuffer: true, answered: true)
        #expect(engine.applyLandingAxisReading(landingItemSeconds: start + 1, ranges: [(start, start + 6)]))
        #expect(abs(engine.playlistShiftSeconds - carried - 0.25) < 0.002)
    }

    @Test("AE#1319: a session that cannot park keeps no frame times",
          .enabled(if: witnessExists, "run Scripts/fetch-fixtures.sh to generate the witness clip"))
    func ordinarySessionKeepsNothing() throws {
        let engine = HLSVideoEngine(url: witness, dvModeAvailable: false)
        _ = try engine.start()
        defer { engine.stop() }
        #expect(try #require(engine.provider).mediaSegment(at: 0) != nil)
        #expect(try #require(engine.cache).residentFrameTimes().isEmpty)
    }
}
