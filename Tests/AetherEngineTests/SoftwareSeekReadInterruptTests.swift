import Testing
import Foundation
@testable import AetherEngine

/// The software route's seek interrupts the read in flight (`interruptActiveRead()`), so a seek made
/// while the previous one is still loading does not wait for that load. The reposition that follows
/// must then lift the interrupt, or the new position's own reads fail with it.
@Suite("A seek's reposition lifts the read interrupt it used", .serialized)
struct SoftwareSeekReadInterruptTests {

    /// Cross-thread carrier for a packet read on a thread of its own.
    private final class ReadOutcome: @unchecked Sendable {
        private let lock = NSLock()
        private var _finished = false
        private var _gotPacket = false
        var finished: Bool { lock.withLock { _finished } }
        var gotPacket: Bool { lock.withLock { _gotPacket } }
        func finish(gotPacket: Bool) { lock.withLock { _finished = true; _gotPacket = gotPacket } }
    }

    /// Opens (when asked) and reads one packet off the test's thread; blocking reads never run on it.
    private func readOnAThread(_ demuxer: Demuxer, openingURL url: URL? = nil) -> ReadOutcome {
        let outcome = ReadOutcome()
        Thread.detachNewThread {
            do {
                if let url { try demuxer.open(url: url) }
                guard let packet = try demuxer.readPacket() else {
                    outcome.finish(gotPacket: false)
                    return
                }
                av_packet_free_safe(packet)
                outcome.finish(gotPacket: true)
            } catch {
                outcome.finish(gotPacket: false)
            }
        }
        return outcome
    }

    @Test("after an interrupt, the next reposition lands and reads", .timeLimit(.minutes(2)))
    func repositionAfterInterruptReads() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/long.ts", try LongGOPTransportStreamFixture.data(), contentType: "video/mp2t")
        let url = try #require(URL(string: "\(origin.baseURL)/long.ts"))

        let demuxer = Demuxer()
        defer { demuxer.close() }
        let first = readOnAThread(demuxer, openingURL: url)
        try await waitFor { first.finished }
        try #require(first.gotPacket, "the fixture must open and read before the seek")

        // What the software host does for a seek that has to reposition the source.
        demuxer.interruptActiveRead()
        let queue = DispatchQueue(label: "test.software-seek-interrupt")
        let outcome = await demuxer.seekBounded(to: 20, timeout: 5, on: queue)
        #expect(outcome == .landed, "the reposition ran with the old read's interrupt still set")

        let next = readOnAThread(demuxer)
        try await waitFor { next.finished }
        #expect(next.gotPacket, "the new position's reads must not inherit the interrupt")
    }
}
