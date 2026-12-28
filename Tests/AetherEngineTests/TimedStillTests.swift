import Foundation
import Testing
@testable import AetherEngine

/// A host that shows a still while the viewer scrubs has to know when the picture is from, on the axis
/// it scrubs on. An extractor alone only knows the source's timestamps.
@Suite("Stills with their time on the session axis", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct TimedStillTests {

    /// Loads `data` through a reader that cannot be cloned, the shape of a host that opens a second
    /// reader itself.
    private func load(_ data: Data, hint: String, path: DecodePath = .automatic,
                      decryption: ClearKeyDecryption? = nil) async throws -> AetherEngine {
        let engine = try AetherEngine()
        var options = LoadOptions(decryption: decryption, autoplay: false)
        options.preferredDecodePath = path
        try await engine.load(source: .custom(DataIOReader(data: data), formatHint: hint), options: options)
        #expect(engine.playbackBackend == (path == .software ? .software : .native))
        return engine
    }

    /// Asks as a host does, again after `.yielded`, and reports a healthy pipeline each time so the
    /// answer does not wait for the 1 Hz sampler.
    private func settledStill(_ engine: AetherEngine, at seconds: Double,
                              from extractor: FrameExtractor) async throws -> TimedStill {
        var settled: TimedStill?
        try await waitFor {
            for _ in 0..<FrameExtractor.yieldHealthyTicksRequired { engine.extractorYieldState.recordTick(healthy: true) }
            let still = await engine.timedStill(atSeconds: seconds, from: extractor, maxWidth: 64)
            if case .yielded = still.outcome { return false }
            settled = still
            return true
        }
        return try #require(settled)
    }

    /// The native route shows the container's start at 0 whatever it is. The software route does so only
    /// past its 2 s tolerance, so a source that starts at 1.5 s has its first frame at 1.5 there.
    @Test("the picture and its time are the ones seek(to:) means, on a source that does not start at 0", arguments: [
        (DecodePath.automatic, 0.0, 0.0), (.automatic, 1.5, 0.0), (.automatic, 60, 0.0),
        (.software, 0, 0.0), (.software, 1.5, 1.5), (.software, 60, 0.0),
    ])
    func timeIsOnTheSessionAxis(path: DecodePath, start: Double, firstFrame: Double) async throws {
        let data = try #require(GreyStepsFixture.matroska[start])
        let engine = try await load(data, hint: "matroska", path: path)
        defer { engine.stop() }
        #expect(engine.makeFrameExtractor() == nil)
        let extractor = try #require(engine.makeFrameExtractor(reader: DataIOReader(data: data), formatHint: "matroska"))

        // The second request falls in the first one's cache bucket and has to keep the measured time.
        for target in [5.0, 5.2, 10.9] {
            let still = try await settledStill(engine, at: target, from: extractor)
            let image = try #require(still.outcome.image)
            let actual = try #require(still.actualSeconds)
            let step = ((target - firstFrame) / 2).rounded(.down)
            #expect(try GreyStepsFixture.step(of: image) == Int(step))
            #expect(abs(actual - (firstFrame + step * 2)) < 0.01, "\(target) came back as \(actual)")
        }

        // The stills from the session's own buffer were on the seek axis before, so they are the check
        // on the arithmetic above.
        var resident: ScrubFrame?
        try await waitFor {
            resident = await engine.scrubPreviewFrame(atSeconds: 5, refined: false, maxWidth: 64, isCancelled: { false })
            return resident != nil
        }
        let frame = try #require(resident)
        let still = try await settledStill(engine, at: frame.actualSeconds, from: extractor)
        #expect(abs(try #require(still.actualSeconds) - frame.actualSeconds) < 0.01)
        #expect(try GreyStepsFixture.step(of: #require(still.outcome.image)) == GreyStepsFixture.step(of: frame.image))
        await extractor.shutdown()
    }

    @Test("an extractor over the host's reader decrypts with the session's keys", arguments: [false, true])
    func encryptedSource(fragmented: Bool) async throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: fragmented, from: .nativeVideo)
        let engine = try await load(clip.data, hint: "mp4", decryption: ClearKeyDecryption(defaultKey: clip.key))
        defer { engine.stop() }
        let extractor = try #require(engine.makeFrameExtractor(reader: DataIOReader(data: clip.data), formatHint: "mp4"))
        // A keyframe every 4 s.
        let still = try await settledStill(engine, at: 9, from: extractor)
        #expect(still.outcome.image != nil)
        #expect(abs(try #require(still.actualSeconds) - 8) < 0.01)
        await extractor.shutdown()

        // The same bytes without the session's keys, so the picture above did need them.
        let keyless = FrameExtractor(reader: DataIOReader(data: clip.data), formatHint: "mp4")
        #expect(await keyless.thumbnail(at: 9) == nil)
        await keyless.shutdown()
    }

    @Test("a still that stood back for playback says so, and answers when asked again")
    func yieldsThenAnswers() async throws {
        let data = try #require(GreyStepsFixture.matroska[60])
        let engine = try await load(data, hint: "matroska")
        defer { engine.stop() }
        let extractor = try #require(engine.makeFrameExtractor(reader: DataIOReader(data: data), formatHint: "matroska"))

        engine.extractorYieldState.recordTick(healthy: false)
        let starved = await engine.timedStill(atSeconds: 7, from: extractor)
        guard case .yielded = starved.outcome else {
            Issue.record("expected .yielded, got \(starved)")
            return
        }
        #expect(starved.actualSeconds == nil)

        let answered = try await settledStill(engine, at: 7, from: extractor)
        #expect(answered.outcome.image != nil)
        #expect(abs(try #require(answered.actualSeconds) - 6) < 0.01)
        await extractor.shutdown()
    }

    @Test("a still cancelled while its picture waits for the main actor is not delivered")
    func cancelledBeforeDelivery() async throws {
        let data = try #require(GreyStepsFixture.matroska[0])
        let engine = try AetherEngine()
        defer { engine.stop() }
        try await engine.load(source: .custom(DataIOReader(data: data), formatHint: "matroska"),
                              options: LoadOptions(autoplay: false))
        let gate = StillGateReader(data: data)
        let extractor = try #require(engine.makeFrameExtractor(reader: gate, formatHint: "matroska"))
        // The session's own sampler could report playback short of data and make the still stand back.
        engine.liveTelemetrySampler?.stop()
        for _ in 0..<FrameExtractor.yieldHealthyTicksRequired { engine.extractorYieldState.recordTick(healthy: true) }
        gate.arm()
        let pending = Task { @MainActor in await engine.timedStill(atSeconds: 5, from: extractor, maxWidth: 64) }
        defer { gate.release(); pending.cancel() }
        for _ in 0..<3000 where !gate.isBlocked { try await Task.sleep(for: .milliseconds(10)) }
        try #require(gate.isBlocked)
        let decoded = DispatchSemaphore(value: 0)
        Task.detached {
            gate.release()
            while await extractor.queueJobsInFlight > 0 { await Task.yield() }
            decoded.signal()
        }
        // Holds the main actor, as an input handler does, until the extractor is done, then cancels.
        func liftFinger() throws {
            try #require(decoded.wait(timeout: .now() + 60) == .success)
            pending.cancel()
        }
        try liftFinger()
        let still = await pending.value
        guard case .yielded = still.outcome else { Issue.record("got \(still.outcome)"); return }
        #expect(still.actualSeconds == nil)
        await extractor.shutdown()
    }

    /// AVI and VFW Matroska keyframes arrive without a presentation time. Playback takes the decoder's
    /// own placement for those, and so does a still.
    @Test("a keyframe the container stamps no presentation time on is timed the way playback times it")
    func containerWithoutPresentationTimes() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("grey-steps-\(UUID().uuidString).avi")
        try GreyStepsFixture.avi.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        try await engine.load(url: file, options: LoadOptions(autoplay: false))
        #expect(engine.playbackBackend == .software)
        let extractor = try #require(engine.makeFrameExtractor())

        // `ffprobe -show_entries frame` stamps this keyframe 5.5 s, the clock playback shows it at.
        let still = try await settledStill(engine, at: 4.7, from: extractor)
        #expect(try GreyStepsFixture.step(of: #require(still.outcome.image)) == 2)
        #expect(abs(try #require(still.actualSeconds) - 5.5) < 0.01)

        // The session's own still reads the file too, and may not label the keyframe with the request.
        let frame = try #require(await engine.scrubPreviewFrame(
            atSeconds: 4.7, refined: false, maxWidth: 64, isCancelled: { false }))
        #expect(abs(frame.actualSeconds - 5.5) < 0.01)

        // Decoding on to a target needs the times as well: without them the first keyframe passed for it.
        let exact = try #require(await engine.scrubPreviewFrame(
            atSeconds: 1.5, refined: true, maxWidth: 64, isCancelled: { false }))
        #expect(abs(exact.actualSeconds - 1.5) < 0.01)
        await extractor.shutdown()
    }

    @Test("without a session axis there is no still, and only a load in progress is worth asking again")
    func noAxis() async throws {
        let data = try #require(GreyStepsFixture.matroska[0])
        let engine = try AetherEngine()
        defer { engine.stop() }
        #expect(engine.makeFrameExtractor(reader: DataIOReader(data: data)) == nil)
        #expect(engine.stillAxis == .unrelated)
        engine.state = .loading
        #expect(engine.stillAxis == .unsettled)

        let extractor = FrameExtractor(reader: DataIOReader(data: data), formatHint: "matroska")
        guard case .yielded = await engine.timedStill(atSeconds: 1, from: extractor).outcome else {
            Issue.record("a load in progress is worth asking again")
            return
        }
        engine.state = .idle
        guard case .unavailable = await engine.timedStill(atSeconds: 1, from: extractor).outcome else {
            Issue.record("nothing is loaded")
            return
        }
        await extractor.shutdown()
    }

    /// Counts what is asked of the reader a host opened for stills.
    private final class CountingReader: IOReader, @unchecked Sendable {
        private let base: DataIOReader
        private let seekable: Bool
        private let lock = NSLock()
        private var count = 0
        init(_ data: Data, seekable: Bool = true) { base = DataIOReader(data: data); self.seekable = seekable }
        var reads: Int { lock.withLock { count } }
        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            lock.withLock { count += 1 }
            return base.read(buffer, size: size)
        }
        func seek(offset: Int64, whence: Int32) -> Int64 { seekable ? base.seek(offset: offset, whence: whence) : -1 }
        func close() { base.close() }
        var discImageProbeEnabled: Bool { false }
    }

    /// Such a source may restart its timestamps at a seam, and playback folds them where a second reader
    /// cannot.
    @Test("a source that only reads front to back has no still, and its second reader is left alone", arguments: [
        (declared: true, seekable: true, path: DecodePath.software),
        (true, true, .automatic), (false, false, .automatic),
    ])
    func frontToBackSourceHasNoAxis(declared: Bool, seekable: Bool, path: DecodePath) async throws {
        let data = try #require(GreyStepsFixture.matroska[0])
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(autoplay: false)
        options.preferredDecodePath = path
        if declared {
            options.sequentialOrigin = true
            options.declaredDurationSeconds = 12
        }
        try await engine.load(source: .custom(CountingReader(data, seekable: seekable), formatHint: "matroska"),
                              options: options)
        #expect(engine.playbackBackend == (declared && path == .automatic ? .native : .software))

        let second = CountingReader(data)
        let extractor = try #require(engine.makeFrameExtractor(reader: second, formatHint: "matroska"))
        guard case .unavailable = try await settledStill(engine, at: 5, from: extractor).outcome else {
            Issue.record("a still from a second reader cannot be placed on this session's axis")
            return
        }
        #expect(second.reads == 0)
        await extractor.shutdown()
    }

    @Test("a disc the host opens for stills gives the title that plays, not the main one")
    func discOverAHostReader() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        func folder() -> DiscPlaylistSelectionTests.Folder { DiscPlaylistSelectionTests.twoTitleFolder() }
        try await engine.load(source: .custom(folder()), options: LoadOptions(autoplay: false), discPlaylist: "00801")

        let second = folder()
        let extractor = try #require(engine.makeFrameExtractor(reader: second))
        _ = try await settledStill(engine, at: 1, from: extractor)
        #expect(second.openedPaths.filter { $0.hasPrefix("BDMV/STREAM/") }.allSatisfy { $0 == "BDMV/STREAM/00001.m2ts" })
        #expect(second.openedPaths.contains("BDMV/STREAM/00001.m2ts"))
        await extractor.shutdown()
    }

    @Test("a live session has no fixed relation to a second reader's timestamps")
    func liveHasNoAxis() async throws {
        let engine = try await load(try #require(GreyStepsFixture.matroska[0]), hint: "matroska")
        defer { engine.stop() }
        #expect(engine.stillAxis == .origin(0))
        engine.isLive = true
        #expect(engine.stillAxis == .unrelated)
        engine.isLive = false
    }
}
