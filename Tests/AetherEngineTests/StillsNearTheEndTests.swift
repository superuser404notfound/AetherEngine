import AVFoundation
import Foundation
import Testing
@testable import AetherEngine

/// Stills stand back while playback is short of data. Near the end of a title there are never three more
/// seconds to hold, so without knowing that the buffer reaches the end every still there stood back for good.
/// The sessions here are judged by their own 1 Hz sampler, nothing is written into the yield state.
@Suite("Stills near the end of a title", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct StillsNearTheEndTests {

    private func load(_ data: Data, path: DecodePath) async throws -> AetherEngine {
        let engine = try AetherEngine()
        var options = LoadOptions(autoplay: false)
        options.preferredDecodePath = path
        try await engine.load(source: .custom(DataIOReader(data: data), formatHint: "matroska"), options: options)
        #expect(engine.playbackBackend == (path == .software ? .software : .native))
        return engine
    }

    /// Waits until the sampler itself lets stills through, then takes one from the start of the title.
    private func expectStill(_ engine: AetherEngine, _ data: Data) async throws {
        let extractor = try #require(engine.makeFrameExtractor(reader: DataIOReader(data: data), formatHint: "matroska"))
        var still = TimedStill(outcome: .yielded)
        try await waitFor {
            still = await engine.timedStill(atSeconds: 5, from: extractor, maxWidth: 64)
            if case .yielded = still.outcome { return false }
            return true
        }
        #expect(try GreyStepsFixture.step(of: #require(still.outcome.image)) == 2)
        await extractor.shutdown()
    }

    /// The whole title is 12 s. At 12 the playhead stands on the end of the buffer, with nothing ahead.
    @Test("paused near the end with everything loaded, a still comes", arguments: [0.0, 60.0], [11.4, 12.0])
    func pausedNearTheEnd(start: Double, position: Double) async throws {
        let data = try #require(GreyStepsFixture.matroska[start])
        let engine = try await load(data, path: .automatic)
        defer { engine.stop() }
        await engine.seek(to: position)
        // A tick taken here, so a healthy run from before the seek cannot let the still through.
        try await waitFor { engine.diagnostics.liveTelemetry?.forwardBufferSeconds.map { $0 < 1 } ?? false }
        try await expectStill(engine, data)
    }

    @Test("played to the end, a still comes", arguments: [DecodePath.automatic, .software])
    func afterTheEnd(path: DecodePath) async throws {
        let data = try #require(GreyStepsFixture.matroska[60])
        let engine = try await load(data, path: path)
        defer { engine.stop() }
        await engine.seek(to: 11)
        engine.play()
        try await waitFor { engine.state == .ended }
        // The run has to keep growing on samples of the ended session, not to be left over from before.
        let atTheEnd = engine.extractorYieldState.snapshot().consecutiveHealthyTicks
        try await waitFor {
            engine.extractorYieldState.snapshot().consecutiveHealthyTicks >= atTheEnd + FrameExtractor.yieldHealthyTicksRequired
        }
        try await expectStill(engine, data)
    }

    /// The file is far smaller than the runway a playing software session is asked for.
    @Test("a playing software session whose reader holds the rest of the file lets stills through")
    func softwareReaderAtTheEnd() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/steps.mkv", try #require(GreyStepsFixture.matroska[0]), contentType: "video/x-matroska")
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions()
        options.preferredDecodePath = .software
        try await engine.load(url: #require(URL(string: origin.baseURL + "/steps.mkv")), options: options)
        #expect(engine.playbackBackend == .software)
        try await waitFor {
            engine.state != .playing
                || engine.extractorYieldState.snapshot().consecutiveHealthyTicks >= FrameExtractor.yieldHealthyTicksRequired
        }
        #expect(engine.state == .playing)
        #expect(!engine.extractorYieldState.shouldYieldNow())
        #expect(engine.diagnostics.liveTelemetry?.readerWindowAheadBytes.map { $0 < ExtractorYieldState.softwareMinimumReaderRunwayBytes } == true)
    }

    @Test("a reader reaches the end only once it holds the rest of the file")
    func readerReachesTheEnd() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        let size = 40 * 1_048_576
        origin.serve("/large.bin", Data(count: size))
        let reader = AVIOReader(url: try #require(URL(string: origin.baseURL + "/large.bin")))
        defer { reader.markClosed(); reader.close() }
        try reader.open()
        try await waitFor { reader.windowDiagnostics.aheadBytes >= 8 * 1_048_576 }
        #expect(!reader.windowReachesEnd)

        func read(_ wanted: Int) -> Int {
            var buffer = [UInt8](repeating: 0, count: wanted)
            var got = 0
            while got < wanted {
                let count = reader.read(into: &buffer, size: Int32(wanted - got))
                guard count > 0 else { break }
                got += Int(count)
            }
            return got
        }
        // Read a little and hold the rest.
        let ahead = 6 * 1_048_576
        #expect(reader.seek(offset: Int64(size - ahead), whence: SEEK_SET) == Int64(size - ahead))
        #expect(read(65_536) == 65_536)
        try await waitFor { reader.windowReachesEnd }
        #expect(reader.windowDiagnostics.aheadBytes == ahead - 65_536)

        #expect(read(ahead - 65_536) == ahead - 65_536)
        #expect(reader.windowReachesEnd, "everything was read")
        #expect(reader.seek(offset: 0, whence: SEEK_SET) == 0)
        #expect(!reader.windowReachesEnd, "the reader went back in front of what it holds")
    }

    /// One sample of an AVPlayer that has half a second ahead of it.
    struct Sample: CustomTestStringConvertible {
        var name: String
        var rangeEnd: Double?
        var duration = 100.0
        var isLive = false
        var isSeeking = false
        var lets = false
        var testDescription: String { name }
    }

    @Test("a thin buffer counts only when it is known to reach the end", arguments: [
        Sample(name: "holds everything to the end", rangeEnd: 100, lets: true),
        Sample(name: "the last picture ends a little before the container does", rangeEnd: 99.6, lets: true),
        Sample(name: "the last segment has not arrived", rangeEnd: 98),
        Sample(name: "the playhead is ahead of what is loaded", rangeEnd: nil),
        Sample(name: "a seek is on its way", rangeEnd: 100, isSeeking: true),
        Sample(name: "live", rangeEnd: 100, isLive: true),
        Sample(name: "unknown duration", rangeEnd: 100, duration: 0),
    ])
    func thinBuffer(sample: Sample) async throws {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        engine.currentAVPlayer = AVPlayer(playerItem: AVPlayerItem(url: URL(fileURLWithPath: "/nonexistent-tail.mp4")))
        engine.duration = sample.duration
        engine.isLive = sample.isLive
        engine.isSeeking = sample.isSeeking
        let sampler = LiveTelemetrySampler(engine: engine, nativeRead: { _, _ in
            NativeAVFReadings(forwardBufferSeconds: 0.5, playheadRangeEndSeconds: sample.rangeEnd)
        })
        defer { sampler.stop() }
        sampler.start()
        try await waitFor { engine.diagnostics.liveTelemetry != nil }
        #expect((engine.extractorYieldState.snapshot().consecutiveHealthyTicks > 0) == sample.lets)
    }
}
