import Foundation
import Testing
@testable import AetherEngine

/// AE#1401: a source that gives nothing for longer than the read-ahead lasts. The demux loop slept in the
/// read, the only place that could pause the clock, and the film ran on unseen for as long as the outage took.
@Suite("Software on demand: a source outage pauses the film", .timeLimit(.minutes(3)))
struct Issue1401SourceOutageTests {

    /// Serves the file, but from `startOutage()` on every read inside `held` waits until `release()`.
    private final class OutageReader: IOReader, @unchecked Sendable {
        private let data: Data
        private let held: Range<Int>
        private let condition = NSCondition()
        private var position = 0
        private var released = true

        init(data: Data, held: Range<Int>) {
            self.data = data
            self.held = held
        }

        func startOutage() {
            condition.withLock { released = false }
        }

        func release() {
            condition.withLock { released = true; condition.broadcast() }
        }

        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            condition.lock()
            defer { condition.unlock() }
            while held.contains(position), !released { condition.wait() }
            guard let buffer, position < data.count else { return 0 }
            var end = min(position + Int(size), data.count)
            if !released, position < held.lowerBound { end = min(end, held.lowerBound) }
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
        let reader = OutageReader(data: source, held: resumes..<source.count)
        defer { reader.release() }
        let engine = try AetherEngine()
        defer { engine.stop() }
        // The open looks at the end for the duration, so the outage starts after it.
        engine.softwareHostLoadedForTesting = { _ in reader.startOutage() }
        var options = LoadOptions(preferredDecodePath: .software)
        options.maxAnalyzeDuration = 1_000_000
        try await engine.load(source: .custom(reader, formatHint: "mpegts"),
                              options: options)
        try await waitFor { engine.isBuffering || engine.errorInfo != nil }
        #expect(engine.errorInfo == nil)
        let stopped = engine.currentTime
        #expect(stopped > 1 && stopped < 8)

        engine.play()
        try await Task.sleep(for: .seconds(1))
        engine.pause()
        engine.play()
        try await Task.sleep(for: .seconds(1.5))
        #expect(engine.isBuffering)
        #expect(abs(engine.currentTime - stopped) < 0.4)

        reader.release()
        try await waitFor { !engine.isBuffering || engine.errorInfo != nil }
        #expect(engine.errorInfo == nil)
        #expect(engine.currentTime < stopped + 1)
        try await waitFor { engine.currentTime > stopped + 0.5 || engine.state == .idle }
    }
}
