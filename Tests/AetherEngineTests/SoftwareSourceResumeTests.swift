import Foundation
import Testing
@testable import AetherEngine

/// AE#1497: a source that came back while the software read-ahead still held film was never asked again.
@Suite("Software read-ahead asks a lost source again (AE#1497)", .offCooperativePool)
struct SoftwareSourceResumeTests {

    /// Video and audio in turns. Pictures come in decode order with reordered times, a keyframe
    /// every ten. Two sound packets share one place in the file, as laced Matroska blocks do.
    private static func file(pictures: Int) -> [SoftwareStoredPacket] {
        (0..<pictures).flatMap { i -> [SoftwareStoredPacket] in
            let key = i % 10 == 0
            let pts = Int64(key ? i : (i % 2 == 1 ? i + 1 : i - 1)) * 40
            let place = Int64(i) * 1000
            return [packet(0, pts: pts, dts: Int64(i) * 40 - 80, position: place, key: key),
                    packet(1, pts: Int64(i) * 40, dts: Int64(i) * 40, position: place + 500, key: true),
                    packet(1, pts: Int64(i) * 40 + 20, dts: Int64(i) * 40 + 20, position: place + 500, key: true)]
        }
    }

    private static func packet(_ stream: Int32, pts: Int64, dts: Int64, position: Int64, key: Bool,
                               mark: UInt8 = 0) -> SoftwareStoredPacket {
        SoftwareStoredPacket(pts: pts, dts: dts, duration: stream == 0 ? 40 : 20, position: position,
                             streamIndex: stream, flags: key ? 1 : 0, timeBaseNumerator: 1,
                             timeBaseDenominator: 1000, bytes: Data([UInt8(truncatingIfNeeded: position / 500), mark]),
                             sideData: [])
    }

    private struct SourceLost: Error {}

    /// Fails at `failsAt` until `resumesBeforeBack` resumes have been refused, then reads on from
    /// where it was put.
    private final class Source: @unchecked Sendable {
        private let lock = NSLock()
        private let packets: [SoftwareStoredPacket]
        private let failsAt: Int
        private var refusals: Int
        private let landsAt: (@Sendable (Int64) -> Int)?
        private var next = 0
        private var down = true
        private(set) var tries = 0

        init(_ packets: [SoftwareStoredPacket], failsAt: Int, refusals: Int,
             landsAt: (@Sendable (Int64) -> Int)? = nil) {
            self.packets = packets; self.failsAt = failsAt; self.refusals = refusals; self.landsAt = landsAt
        }
        func read() throws -> SoftwareStoredPacket? {
            lock.lock(); defer { lock.unlock() }
            if down, next == failsAt { throw SourceLost() }
            guard next < packets.count else { return nil }
            next += 1
            return packets[next - 1]
        }
        func resume(_ pts: Int64) -> Bool {
            lock.lock(); defer { lock.unlock() }
            tries += 1
            guard refusals == 0 else { refusals -= 1; return false }
            down = false
            next = landsAt?(pts) ?? packets.lastIndex { $0.streamIndex == 0 && $0.flags & 1 != 0 && $0.pts <= pts } ?? 0
            return true
        }
        var tryCount: Int { lock.lock(); defer { lock.unlock() }; return tries }
    }

    private func readAhead(_ source: Source, resumes: Bool = true) throws -> SoftwarePacketReadAhead {
        let resume: SoftwarePacketReadAhead.ResumeSource = { pts, _ in source.resume(pts) }
        return SoftwarePacketReadAhead(
            video: .init(index: 0, numerator: 1, denominator: 1000),
            audio: .init(index: 1, numerator: 1, denominator: 1000),
            byteBudget: 8 << 20, forwardSeconds: 600, initialSourceClock: 0,
            fifo: try SoftwarePacketDiskFIFO(chunkTargetBytes: 64 * 1024,
                                             parentDirectory: FileManager.default.temporaryDirectory),
            resumeSource: resumes ? resume : nil,
            resumeDelay: { _, _ in 0.02 }
        ) { _ in try source.read() }
    }

    /// Lets the producer reach the failure and its tries before the first packet is taken.
    private func waitForTries(_ source: Source, _ count: Int) async throws {
        while source.tryCount < count { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test("the store goes on without a gap or a repeat, however many tries it takes",
          .timeLimit(.minutes(3)), arguments: [0, 3], [61, 62, 74, 75, 90])
    func continuesSeamlessly(refusals: Int, failsAt: Int) async throws {
        let film = Self.file(pictures: 60)
        let source = Source(film, failsAt: failsAt, refusals: refusals)
        let cache = try readAhead(source)
        defer { cache.close() }
        cache.start()
        try await waitForTries(source, refusals + 1)
        var got: [SoftwareStoredPacket] = []
        while let packet = try cache.read() { got.append(packet) }
        #expect(got.map(\.pts) == film.map(\.pts))
        #expect(got == film)
        #expect(source.tryCount == refusals + 1)
    }

    @Test("a source that comes back behind the last stored picture leaves no hole", .timeLimit(.minutes(3)))
    func landingPastTheEndFails() async throws {
        let film = Self.file(pictures: 60)
        let source = Source(film, failsAt: 75, refusals: 0, landsAt: { _ in 120 })
        let cache = try readAhead(source)
        defer { cache.close() }
        cache.start()
        try await waitForTries(source, 2)
        var got = 0
        #expect(throws: SourceLost.self) { while try cache.read() != nil { got += 1 } }
        #expect(got == 75)
    }

    @Test("with nothing stored, or nobody to put the source back, the failure ends the session",
          .timeLimit(.minutes(3)))
    func failsWithoutAWayBack() throws {
        let empty = Source(Self.file(pictures: 60), failsAt: 0, refusals: 0)
        let first = try readAhead(empty)
        defer { first.close() }
        first.start()
        #expect(throws: SourceLost.self) { _ = try first.read() }
        #expect(empty.tryCount == 0)

        let second = try readAhead(Source(Self.file(pictures: 60), failsAt: 75, refusals: 0), resumes: false)
        defer { second.close() }
        second.start()
        var got = 0
        #expect(throws: SourceLost.self) { while try second.read() != nil { got += 1 } }
        #expect(got == 75)
    }

    @Test("a landing behind the end is tried again further back", .timeLimit(.minutes(3)))
    func stepsBackAfterALandingPastTheEnd() async throws {
        let film = Self.file(pictures: 200)
        // The first keyframe the seek finds is one the store does not have, as an MPEG-TS search can do.
        let source = Source(film, failsAt: 455, refusals: 0, landsAt: { $0 > 5_000 ? 480 : 300 })
        let cache = try readAhead(source)
        defer { cache.close() }
        cache.start()
        var got: [SoftwareStoredPacket] = []
        try await waitForTries(source, 2)
        while let packet = try cache.read() { got.append(packet) }
        #expect(got == film)
        #expect(source.tryCount == 2)
    }

    @Test("pictures without a position or a time are repeated and stored like the others",
          .timeLimit(.minutes(3)), arguments: 58...66)
    func unplacedPictures(failsAt: Int) async throws {
        // Every second picture shares the PES of the one before it.
        var film = Self.file(pictures: 60).filter { $0.streamIndex == 0 }
        film = film.enumerated().flatMap { i, picture in
            [picture, Self.packet(0, pts: .min, dts: .min, position: -1, key: false, mark: UInt8(i))]
        }
        let source = Source(film, failsAt: failsAt, refusals: 0)
        let cache = try readAhead(source)
        defer { cache.close() }
        cache.start()
        try await waitForTries(source, 1)
        var got: [SoftwareStoredPacket] = []
        while let packet = try cache.read() { got.append(packet) }
        #expect(got == film)
    }

    @Test("the source is asked for a place before the stored sound", .timeLimit(.minutes(3)))
    func aimsBeforeTheSound() {
        var resume = SoftwareSourceResume(video: .init(index: 0, numerator: 1, denominator: 1000),
                                          audio: .init(index: 1, numerator: 1, denominator: 48_000))
        #expect(resume.aimPTS == nil)
        resume.noteStored(Self.packet(0, pts: 10_500, dts: 10_500, position: 1, key: true), epoch: 0)
        #expect(resume.aimPTS == 10_500)
        resume.noteStored(Self.packet(1, pts: 480_000, dts: 480_000, position: 0, key: true), epoch: 0)
        #expect(resume.aimPTS == 10_000)
        // Sound that ended long ago does not pull the seek back to it.
        resume.noteStored(Self.packet(0, pts: 60_000, dts: 60_000, position: 2, key: true), epoch: 0)
        #expect(resume.aimPTS == 60_000)
    }

    @Test("two subtitles of the same time are told apart by their place", .timeLimit(.minutes(3)))
    func subtitlesOfOneTime() {
        var resume = SoftwareSourceResume(video: .init(index: 0, numerator: 1, denominator: 1000), audio: nil)
        let first = Self.packet(2, pts: 900, dts: 900, position: 100, key: true)
        resume.noteStored(first, epoch: 0)
        resume.beginResume()
        #expect(resume.admit(first, epoch: 0) == .drop)
        #expect(resume.admit(Self.packet(2, pts: 900, dts: 900, position: 200, key: true), epoch: 0) == .store)
    }

    @Test("a paused viewer's source is not asked for ever", .timeLimit(.minutes(3)))
    func triesEnd() async throws {
        let source = Source(Self.file(pictures: 60), failsAt: 75, refusals: .max)
        let cache = try readAhead(source)
        defer { cache.close() }
        cache.start()
        try await waitForTries(source, SoftwareSourceResume.maximumTries)
        var got = 0
        #expect(throws: SourceLost.self) { while try cache.read() != nil { got += 1 } }
        #expect(got == 75)
        #expect(source.tryCount == SoftwareSourceResume.maximumTries)
    }

    @Test("tries come close together once little is stored", .timeLimit(.minutes(3)))
    func pacing() {
        #expect((0...5).map { SoftwareSourceResume.delay(attempt: $0, storedSeconds: 60) } == [5, 10, 20, 30, 30, 30])
        #expect(SoftwareSourceResume.delay(attempt: 4, storedSeconds: 9) == 2)
        #expect(SoftwareSourceResume.delay(attempt: 0, storedSeconds: nil) == 5)
    }
}
