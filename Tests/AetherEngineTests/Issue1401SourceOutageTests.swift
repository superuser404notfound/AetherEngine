import Foundation
import Testing
@testable import AetherEngine

/// AE#1401: a source that gives nothing for longer than the read-ahead lasts. The demux loop slept in the
/// read, the only place that could pause the clock, and the film ran on unseen for as long as the outage took.
@Suite("Software on demand: a source outage pauses the film", .timeLimit(.minutes(3)))
struct Issue1401SourceOutageTests {

    /// Serves the file, but a read that arrives at `outage` waits there until `release()`. The open's look at
    /// the end of the file lands behind it and is served.
    private final class OutageReader: IOReader, @unchecked Sendable {
        private let data: Data
        private let outage: Int
        private let condition = NSCondition()
        private var position = 0
        private var released = false

        init(data: Data, outage: Int) {
            self.data = data
            self.outage = outage
        }

        func release() {
            condition.withLock { released = true; condition.broadcast() }
        }

        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            condition.lock()
            defer { condition.unlock() }
            while position == outage, !released { condition.wait() }
            guard let buffer, position < data.count else { return 0 }
            var end = min(position + Int(size), data.count)
            if !released, position < outage { end = min(end, outage) }
            data.copyBytes(to: buffer, from: position..<end)
            defer { position = end }
            return Int32(end - position)
        }

        func seek(offset: Int64, whence: Int32) -> Int64 {
            condition.lock()
            defer { condition.unlock() }
            switch whence {
            case SEEK_SET: position = Int(offset)
            case SEEK_CUR: position += Int(offset)
            case SEEK_END: position = data.count + Int(offset)
            default: return Int64(data.count)
            }
            return Int64(position)
        }

        func close() { release() }
        func cancel() { release() }
    }

    /// The 32 s clip with 1 MB of null packets after its first eighth, and where the film goes on behind them.
    /// They keep the rest out of FFmpeg's 256 KB buffer, so the outage reaches the reads.
    private static func padded(_ clip: Data) -> (Data, Int) {
        let cut = clip.count / 8 / 188 * 188
        let null = Data([0x47, 0x1F, 0xFF, 0x10]) + Data(repeating: 0xFF, count: 184)
        var out = Data(clip.prefix(cut))
        for _ in 0..<5600 { out.append(null) }
        let resumes = out.count
        out.append(clip.dropFirst(cut))
        return (out, resumes)
    }

    @MainActor
    @Test("the clock stops with the sound, a play() does not start it early, and the film goes on where it stopped")
    func outagePausesAndResumes() async throws {
        let (source, resumes) = Self.padded(try LongGOPTransportStreamFixture.data())
        let reader = OutageReader(data: source, outage: resumes)
        defer { reader.release() }
        let engine = AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(preferredDecodePath: .software)
        options.maxAnalyzeDuration = 1_000_000
        try await engine.load(source: .custom(reader, formatHint: "mpegts"),
                              options: options)
        try await waitFor { engine.isBuffering || engine.errorInfo != nil }
        #expect(engine.errorInfo == nil)
        let stopped = engine.currentTime
        #expect(stopped > 1 && stopped < 8)
        let stoppedClock = try #require(engine.softwareHost?.rendererSourceClock?.seconds)

        engine.play()
        try await Task.sleep(for: .seconds(1))
        engine.pause()
        engine.play()
        try await Task.sleep(for: .seconds(1.5))
        #expect(engine.isBuffering)
        #expect(abs(engine.currentTime - stopped) < 0.4)

        let released = ContinuousClock.now
        reader.release()
        try await waitFor { !engine.isBuffering || engine.errorInfo != nil }
        #expect(engine.errorInfo == nil)
        // The running clock, since the published time still names the stop. It may have played on for as long as
        // a busy machine kept this task waiting, but not further (AE#1325).
        let resumed = try #require(engine.softwareHost?.rendererSourceClock?.seconds)
        #expect(resumed < stoppedClock + (ContinuousClock.now - released) / .seconds(1) + 1)
        try await waitFor { engine.currentTime > stopped + 0.5 || engine.state == .idle }
    }
}
