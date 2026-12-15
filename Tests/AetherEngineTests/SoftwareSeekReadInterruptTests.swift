import Testing
import Foundation
@testable import AetherEngine

/// The software route's seek interrupts the packet read in flight (`interruptParkedPacketRead()`), so a
/// seek made while the previous one is still loading does not wait for that load (AE#1285). The
/// interrupt must not outlive that read, or the new position's own reads fail with it.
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

    @Test("after an interrupt, the next reposition lands and reads", .timeLimit(.minutes(3)))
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

    @Test("an interrupt with no packet read in flight latches nothing", .timeLimit(.minutes(3)))
    func interruptWithoutParkedReadIsANoOp() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/long.ts", try LongGOPTransportStreamFixture.data(), contentType: "video/mp2t")
        let url = try #require(URL(string: "\(origin.baseURL)/long.ts"))

        let demuxer = Demuxer()
        defer { demuxer.close() }
        let first = readOnAThread(demuxer, openingURL: url)
        try await waitFor { first.finished }
        try #require(first.gotPacket, "the fixture must open and read before the interrupt")

        // Nothing holds the lock in a read, so a Cues load or reposition coming next must not be cut.
        demuxer.interruptParkedPacketRead()
        let next = readOnAThread(demuxer)
        try await waitFor { next.finished }
        #expect(next.gotPacket, "an interrupt aimed at no read must not fail the next one")
    }

    /// Answers false on its first call (the queue-side check) and true after (the check under the lock).
    private final class SupersededAfterFirstCheck: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        func check() -> Bool { lock.withLock { calls += 1; return calls > 1 } }
    }

    @Test("a seek replaced while it waits for the demuxer's lock does not run", .timeLimit(.minutes(3)))
    func supersededUnderTheLockDoesNotReposition() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/long.ts", try LongGOPTransportStreamFixture.data(), contentType: "video/mp2t")
        let url = try #require(URL(string: "\(origin.baseURL)/long.ts"))

        let demuxer = Demuxer()
        defer { demuxer.close() }
        let first = readOnAThread(demuxer, openingURL: url)
        try await waitFor { first.finished }
        try #require(first.gotPacket, "the fixture must open and read before the seek")

        let superseded = SupersededAfterFirstCheck()
        let queue = DispatchQueue(label: "test.software-seek-superseded")
        let outcome = await demuxer.seekBounded(to: 20, timeout: 5, on: queue,
                                                isSuperseded: { superseded.check() })
        #expect(outcome == .superseded, "the check under accessLock must stop a seek a newer one replaced")
    }
}
