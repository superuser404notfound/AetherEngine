import Testing
import Foundation
@testable import AetherEngine

/// A connection that passes the trickle floor and is still too slow for its source (AE#1504).
///
/// The field case: 1.9 Mbit/s on a 72.6 Mbit/s film. The floor is 0.8 Mbit/s, so nothing ended the
/// connection, and since each 32 MB range ran to its end, keep-alive handed it to the next 20.
///
/// The origin decides its pace per connection, and every request names the connection it came on.
@Suite("Slow connection", .serialized, .offCooperativePool)
struct SlowConnectionTests {

    private typealias Origin = TrickleWatchdogTests.PacedOrigin
    private typealias Pace = TrickleWatchdogTests.Pace

    private static let mb = 1024 * 1024
    private static let totalSize: Int64 = 256 * 1024 * 1024
    private static let firstRange: Int64 = 2 * 1024 * 1024
    /// Long enough that a loaded runner does not turn a late write into a delivery gap.
    private static let stallTimeout: TimeInterval = 2
    /// The source: 64 MB/s. Nothing below comes near it except `.fast`.
    private static let sourceRate = Double(64 * mb)
    /// 1 MB/s. Ten times the floor, which is 2 MiB per 20 s whatever the threshold.
    private static let crawl = Pace.drip(bytes: 50 * 1024, everyUs: 50_000)
    /// 20 MB/s, so a 32 MB range takes 1.6 s and is over before the watchdog's first tick.
    private static let slow = drip(mbPerSecond: 20)

    private static func drip(mbPerSecond rate: Int) -> Pace {
        .drip(bytes: 256 * 1024, everyUs: useconds_t(250_000 / rate))
    }

    /// Remembers the connection that carried the first range after the open. Which one that is differs:
    /// the reader can ask before the open's connection is back in the pool, and then gets a second one.
    private final class FirstRange: @unchecked Sendable {
        private let lock = NSLock()
        private var connection: Int?
        func isOn(_ candidate: Int) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if connection == nil { connection = candidate }
            return connection == candidate
        }
    }

    /// One pace per range, in the order the ranges are asked for. The last one stays when it does not repeat.
    private final class Turns: @unchecked Sendable {
        private let lock = NSLock()
        private let paces: [Int]
        private let repeats: Bool
        private var asked = 0
        init(_ paces: [Int], repeats: Bool = true) { self.paces = paces; self.repeats = repeats }
        func next() -> Int {
            lock.lock(); defer { lock.unlock() }
            defer { asked += 1 }
            return paces[repeats ? asked % paces.count : min(asked, paces.count - 1)]
        }
    }

    /// The open runs at full speed. The connection that then carries the first range has one pace for the
    /// rest of its life, every other connection has another.
    private static func origin(firstRange first: Pace, others: Pace) throws -> Origin {
        let firstRange = FirstRange()
        return try origin { firstRange.isOn($0) ? first : others }
    }

    /// The open runs at full speed, then `pace` is asked once per range, with the connection it came on.
    private static func origin(_ pace: @escaping @Sendable (_ connection: Int) -> Pace) throws -> Origin {
        let origin = Origin(totalSize: totalSize, connectionPace: { start, _, connection in
            isRange(start) ? pace(connection) : .fast
        })
        return try #require(origin)
    }

    /// Not the open's own request, and not its look at the file's tail.
    private static func isRange(_ start: Int64) -> Bool { start > 0 && start < totalSize - Int64(mb) }

    private static func open(_ origin: Origin, sourceRate: Double, windowHighWater: Int? = nil,
                             stallTimeout: TimeInterval = stallTimeout,
                             label: String = "source") async throws -> AVIOReader {
        let reader = AVIOReader(url: try #require(URL(string: "http://127.0.0.1:\(origin.port)/movie.bin")),
                                label: label, boundedInitialFetch: firstRange, connStallTimeout: stallTimeout,
                                windowHighWater: windowHighWater, backoffScale: 0.02)
        try reader.open()
        reader.noteSourceRate(bytesPerSecond: sourceRate)
        try await waitFor { !reader.hasLiveConnectionForTesting }
        return reader
    }

    /// Reads on its own thread until `target` bytes, an error, or the reader closes.
    private static func read(_ reader: AVIOReader, bytes target: Int) -> TrickleWatchdogTests.ReadProgress {
        let progress = TrickleWatchdogTests.ReadProgress()
        Thread.detachNewThread {
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 256 * 1024)
            defer { buf.deallocate() }
            var got = 0
            var n: Int32 = 0
            while got < target {
                n = reader.read(into: buf, size: Int32(min(256 * 1024, target - got)))
                if n <= 0 { break }
                got += Int(n)
                progress.add(Int(n))
            }
            progress.finish(last: n)
        }
        return progress
    }

    /// The connection each range after the open came on.
    private static func connections(_ origin: Origin) -> [Int] {
        origin.requests.filter { isRange($0.start) }.map(\.connection)
    }

    @Test("AE#1504: a connection above the floor but far below the source is replaced while a read waits",
          .timeLimit(.minutes(3)))
    func crawlingConnectionIsReplaced() async throws {
        let origin = try Self.origin(firstRange: Self.crawl, others: .fast)
        defer { origin.stop() }
        let label = "slow-\(UUID().uuidString.prefix(8))"
        let capture = EngineLogCapture()
        defer { capture.end() }
        let reader = try await Self.open(origin, sourceRate: Self.sourceRate, label: label)
        defer { reader.markClosed(); reader.close() }

        // 20 MB past the open would take the crawl 20 s.
        let target = 22 * Self.mb
        let progress = Self.read(reader, bytes: target)
        try await waitFor { progress.done }

        #expect(progress.got == target)
        #expect(reader.slowConnectionEndCountForTesting == 1)
        #expect(reader.trickleEndCountForTesting == 0, "the crawl is above the floor")
        let connections = Self.connections(origin)
        try #require(connections.count >= 2, "no replacement was asked for: \(connections)")
        #expect(!connections.dropFirst().contains(connections[0]), "the slow connection came back: \(connections)")
        let lifetime = try #require(reader.watchdogEndLifetimesForTesting.first)
        #expect(lifetime >= Self.stallTimeout)
        #expect(capture.matching("\(label) ").contains { $0.contains("slow connection while reads wait") })
    }

    @Test("AE#1504: a range that ends below the source's rate does not pass its connection on",
          .timeLimit(.minutes(3)))
    func slowRangeLeavesItsConnection() async throws {
        let origin = try Self.origin(firstRange: Self.slow, others: .fast)
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: Self.sourceRate)
        defer { reader.markClosed(); reader.close() }

        let target = 2 * Self.mb + 110 * Self.mb
        let progress = Self.read(reader, bytes: target)
        try await waitFor { progress.done }

        #expect(progress.got == target)
        #expect(reader.slowConnectionEndCountForTesting == 1)
        let connections = Self.connections(origin)
        try #require(connections.count >= 2)
        #expect(!connections.dropFirst().contains(connections[0]), "the slow connection came back: \(connections)")
    }

    /// The control for the two above: left alone, the slow connection does come back.
    @Test("AE#1504: with no known rate a later range reuses the slow connection as before",
          .timeLimit(.minutes(3)))
    func unknownRateKeepsTheConnection() async throws {
        let origin = try Self.origin(firstRange: Self.slow, others: .fast)
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: 0)
        defer { reader.markClosed(); reader.close() }

        let target = 2 * Self.mb + 110 * Self.mb
        let progress = Self.read(reader, bytes: target)
        try await waitFor { progress.done }

        #expect(progress.got == target)
        #expect(reader.slowConnectionEndCountForTesting == 0)
        let connections = Self.connections(origin)
        let first = try #require(connections.first)
        #expect(connections.dropFirst().contains(first), "ranges came on connections \(connections)")
    }

    @Test("AE#1504: a link that is simply slow gets one replacement per stall", .timeLimit(.minutes(3)))
    func slowLinkIsReplacedOnce() async throws {
        let origin = try Self.origin(firstRange: Self.slow, others: Self.slow)
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: Self.sourceRate)
        defer { reader.markClosed(); reader.close() }

        // Four ranges, each one below the source's rate.
        let target = 2 * Self.mb + 110 * Self.mb
        let progress = Self.read(reader, bytes: target)
        try await waitFor { progress.done }

        #expect(progress.got == target)
        #expect(reader.slowConnectionEndCountForTesting == 1)
        let connections = Self.connections(origin)
        #expect(connections.count == 4, "the slow link cost extra requests: \(connections)")
    }

    @Test("AE#1504: the next stall gets a replacement of its own", .timeLimit(.minutes(3)))
    func nextStallIsReplacedAgain() async throws {
        let origin = try Self.origin(firstRange: Self.slow, others: Self.slow)
        defer { origin.stop() }
        // A second of this source does not fit the window, so a stall is over at half of it: 4 MB.
        let reader = try await Self.open(origin, sourceRate: Self.sourceRate, windowHighWater: 8 * Self.mb)
        defer { reader.markClosed(); reader.close() }

        let first = Self.read(reader, bytes: 2 * Self.mb + 36 * Self.mb)
        try await waitFor { first.done }
        #expect(reader.slowConnectionEndCountForTesting == 1)

        // Nobody reads, so the window fills past the runway. The next read finds it and the stall is over.
        try await waitFor { reader.windowDiagnostics.aheadBytes >= 5 * Self.mb }
        let second = Self.read(reader, bytes: 80 * Self.mb)
        try await waitFor { second.done }
        #expect(second.got == 80 * Self.mb)
        #expect(reader.slowConnectionEndCountForTesting == 2)
    }

    @Test("AE#1504: a connection that keeps up with the source is left alone", .timeLimit(.minutes(3)))
    func connectionAtSourceRateIsLeftAlone() async throws {
        // A reader that takes bytes as they come waits all the time, also on a healthy connection. The
        // source is at a quarter of what the connection brings.
        let origin = try Self.origin(firstRange: Self.slow, others: Self.slow)
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: Double(5 * Self.mb))
        defer { reader.markClosed(); reader.close() }

        let target = 2 * Self.mb + 70 * Self.mb
        let progress = Self.read(reader, bytes: target)
        try await waitFor { progress.done }

        #expect(progress.got == target)
        #expect(reader.slowConnectionEndCountForTesting == 0)
    }

    /// The mode is for origins that can refuse the next request for minutes.
    @Test("AE#1504: a held connection is not given up for its rate", .timeLimit(.minutes(3)))
    func heldConnectionIsKept() async throws {
        let originMaybe = Origin(totalSize: Self.totalSize, pace: { _, _ in Self.crawl })
        let origin = try #require(originMaybe)
        defer { origin.stop() }
        let reader = AVIOReader(url: try #require(URL(string: "http://127.0.0.1:\(origin.port)/movie.bin")),
                                connStallTimeout: Self.stallTimeout, heldConnection: true, backoffScale: 0.02)
        defer { reader.markClosed(); reader.close() }
        reader.playIntentProvider = { true }
        try reader.open()
        reader.noteSourceRate(bytesPerSecond: Self.sourceRate)

        _ = Self.read(reader, bytes: 64 * Self.mb)
        let ended = try await waitFor(upTo: .seconds(3 * Self.stallTimeout)) {
            reader.slowConnectionEndCountForTesting > 0 || reader.trickleEndCountForTesting > 0
        }
        #expect(!ended)
        #expect(origin.requests.filter { $0.start < Self.totalSize - Int64(Self.mb) }.count == 1)
    }

    @Test("AE#1504: a player that pauses in the middle of a stall has its connection left alone",
          .timeLimit(.minutes(3)))
    func pausedReaderIsNotJudged() async throws {
        let origin = try Self.origin(firstRange: Self.crawl, others: Self.crawl)
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: Self.sourceRate)
        defer { reader.markClosed(); reader.close() }

        // Past the open's 2 MB, so the last reads waited on the crawl and the stall is on.
        let drawn = Self.read(reader, bytes: Self.mb * 9 / 4)
        try await waitFor { drawn.done }
        #expect(drawn.got == Self.mb * 9 / 4)
        let judged = try await waitFor(upTo: .seconds(3 * Self.stallTimeout)) {
            reader.slowConnectionEndCountForTesting > 0
        }
        #expect(!judged)
    }

    /// A cold origin can take 15 s to its first byte and run at full speed from there.
    @Test("AE#1504: the wait for the first byte does not count against a fast connection",
          .timeLimit(.minutes(3)))
    func lateFirstByteIsNotSlow() async throws {
        // 5 MB/s source, 8 MB/s connection, and three quarters of the threshold before its first byte. A
        // 32 MB range takes 4 s, so the watchdog judges it, and over the whole 2 s it is at 2 MB/s.
        let origin = try Self.origin { _ in
            usleep(useconds_t(Self.stallTimeout * 0.75 * 1_000_000))
            return Self.drip(mbPerSecond: 8)
        }
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: Double(5 * Self.mb))
        defer { reader.markClosed(); reader.close() }

        let progress = Self.read(reader, bytes: 30 * Self.mb)
        try await waitFor { progress.done }
        #expect(progress.got == 30 * Self.mb)
        #expect(reader.slowConnectionEndCountForTesting == 0)
    }

    @Test("AE#1504: a crawl behind a late first byte is ended one threshold after that byte",
          .timeLimit(.minutes(3)))
    func lateCrawlIsJudgedOnTime() async throws {
        // The first tick comes half a threshold after the byte. The next one has to come half a threshold
        // later, not a whole one: the player has nothing left by then.
        // Twice the suite's threshold: the late verdict would come at 8 s, the right one at 6 s, so a slow
        // runner has 1.4 s of room.
        let stallTimeout = 2 * Self.stallTimeout
        let origin = try Self.origin { _ in
            usleep(useconds_t(stallTimeout * 0.5 * 1_000_000))
            return Self.crawl
        }
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: Self.sourceRate, stallTimeout: stallTimeout)
        defer { reader.markClosed(); reader.close() }

        _ = Self.read(reader, bytes: 64 * Self.mb)
        try await waitFor { reader.slowConnectionEndCountForTesting == 1 }
        let lifetime = try #require(reader.watchdogEndLifetimesForTesting.first)
        #expect(lifetime >= 1.5 * stallTimeout)
        #expect(lifetime < 1.85 * stallTimeout)
    }

    @Test("AE#1504: the time a connection needs to reach its speed does not count against its range",
          .timeLimit(.minutes(3)))
    func rampUpIsNotSlow() async throws {
        // 7 MB/s source, 12 MB/s connection that stands still for 2.4 s after its first bytes. Over the
        // whole 32 MB that is 6.3 MB/s. This threshold leaves the first 2.5 s out, and a loaded runner can
        // lose more than a second of the rest before the range reads as slow.
        let pace = Pace.dripAfterHold(holdUs: 2_400_000, bytes: 256 * 1024, everyUs: 250_000 / 12)
        let origin = try Self.origin { _ in pace }
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: Double(7 * Self.mb), stallTimeout: 50)
        defer { reader.markClosed(); reader.close() }

        let target = 2 * Self.mb + 70 * Self.mb
        let progress = Self.read(reader, bytes: target)
        try await waitFor { progress.done }
        #expect(progress.got == target)
        #expect(reader.slowConnectionEndCountForTesting == 0)
    }

    /// The link of a film that only just fits: one range a little above the source, the next a little below.
    @Test("AE#1504: an uneven link near the source's rate does not get a connection per dip",
          .timeLimit(.minutes(3)))
    func unevenLinkIsNotReplacedOverAndOver() async throws {
        let paces = Turns([40, 25])
        let origin = try Self.origin { _ in Self.drip(mbPerSecond: paces.next()) }
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: Double(32 * Self.mb))
        defer { reader.markClosed(); reader.close() }

        let target = 2 * Self.mb + 220 * Self.mb
        let progress = Self.read(reader, bytes: target)
        try await waitFor { progress.done }
        #expect(progress.got == target)
        #expect(Self.connections(origin).count >= 7)
        #expect(reader.slowConnectionEndCountForTesting == 1)
    }

    @Test("AE#1504: a second bad connection in the same stall is left behind too", .timeLimit(.minutes(3)))
    func secondBadConnectionIsReplaced() async throws {
        // Slow, then one that keeps up, then one at a twentieth of it, then that for good.
        let paces = Turns([20, 80, 1, 1], repeats: false)
        let origin = try Self.origin { _ in Self.drip(mbPerSecond: paces.next()) }
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: Double(32 * Self.mb))
        defer { reader.markClosed(); reader.close() }

        _ = Self.read(reader, bytes: 200 * Self.mb)
        try await waitFor { reader.slowConnectionEndCountForTesting >= 2 }
        // The replacement crawls as well. That is the link now, and it is left at that.
        let third = try await waitFor(upTo: .seconds(3 * Self.stallTimeout)) {
            reader.slowConnectionEndCountForTesting > 2
        }
        #expect(!third)
    }

    /// Over HTTP/1.1 the cancel closes a silent connection. Over HTTP/2 it only ends the request, and the
    /// next one would go out on the same dead connection, so the session is what has to change.
    @Test("AE#1504: a connection that went silent is left behind as well", .timeLimit(.minutes(3)))
    func silentConnectionIsLeftBehind() async throws {
        let origin = try Self.origin(firstRange: .silentAfter(bytes: 64 * 1024), others: .fast)
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: 0)
        defer { reader.markClosed(); reader.close() }
        let before = reader.persistentSessionForTesting

        let target = 10 * Self.mb
        let progress = Self.read(reader, bytes: target)
        try await waitFor { progress.done }
        #expect(progress.got == target)
        #expect(reader.persistentSessionForTesting !== before)
    }

    @Test("AE#1504: live and a one-request origin keep their session when a connection goes silent",
          .timeLimit(.minutes(3)), arguments: [true, false])
    func limitedOriginKeepsItsSession(live: Bool) async throws {
        let first = FirstRange()
        let originMaybe = Origin(totalSize: Self.totalSize, connectionPace: { start, _, connection in
            guard live || Self.isRange(start) else { return .fast }
            return first.isOn(connection) ? .silentAfter(bytes: 64 * 1024) : .fast
        })
        let origin = try #require(originMaybe)
        defer { origin.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/movie.bin"))
        if !live { OriginRequestBudget.shared.setHostLimit(1, for: url) }
        defer { OriginRequestBudget.shared.setHostLimit(nil, for: url) }
        let reader = AVIOReader(url: url, isLive: live, boundedInitialFetch: live ? nil : Self.firstRange,
                                connStallTimeout: Self.stallTimeout, backoffScale: 0.02)
        defer { reader.markClosed(); reader.close() }
        try reader.open()
        let before = reader.persistentSessionForTesting

        let target = 10 * Self.mb
        let progress = Self.read(reader, bytes: target)
        try await waitFor { progress.done }
        #expect(progress.got == target)
        #expect(origin.requests.count >= 2, "nothing was replaced, so this proves nothing")
        #expect(reader.persistentSessionForTesting === before)
    }

    @Test("AE#1504: playback that moves elsewhere gets a replacement of its own", .timeLimit(.minutes(3)))
    func repositionStartsItsOwnStall() async throws {
        let origin = try Self.origin(firstRange: Self.slow, others: Self.slow)
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: Self.sourceRate)
        defer { reader.markClosed(); reader.close() }

        let first = Self.read(reader, bytes: 2 * Self.mb + 36 * Self.mb)
        try await waitFor { first.done }
        #expect(reader.slowConnectionEndCountForTesting == 1)

        // What a producer restart tells the reader. Without it these ranges are still the first stall
        // (`slowLinkIsReplacedOnce`).
        reader.notePlaybackRepositioned()
        let second = Self.read(reader, bytes: 70 * Self.mb)
        try await waitFor { second.done }
        #expect(second.got == 70 * Self.mb)
        #expect(reader.slowConnectionEndCountForTesting == 2)
    }

    @Test("AE#1504: an origin that takes one request at a time keeps its connection", .timeLimit(.minutes(3)))
    func oneRequestOriginKeepsItsConnection() async throws {
        let origin = try Self.origin(firstRange: Self.slow, others: Self.slow)
        defer { origin.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/movie.bin"))
        OriginRequestBudget.shared.setHostLimit(1, for: url)
        defer { OriginRequestBudget.shared.setHostLimit(nil, for: url) }
        let reader = try await Self.open(origin, sourceRate: Self.sourceRate)
        defer { reader.markClosed(); reader.close() }

        let target = 2 * Self.mb + 70 * Self.mb
        let progress = Self.read(reader, bytes: target)
        try await waitFor { progress.done }
        #expect(progress.got == target)
        #expect(reader.slowConnectionEndCountForTesting == 0)
    }

    @Test("AE#1504: the playback reader and its reopens learn the source's rate, a side reader does not",
          .timeLimit(.minutes(3)))
    func demuxerTellsThePlaybackReader() async throws {
        // 48 s of picture.
        let expected = Double(OneSecondClusterFixture.data.count) / 48
        for profile in [DemuxerOpenProfile.playback, .restartReopen] {
            let told = try await Self.rateTold(OneSecondClusterFixture.data, profile)
            #expect(abs(told - expected) < expected * 0.05, "told \(told) B/s, the file averages \(expected)")
        }
        #expect(try await Self.rateTold(OneSecondClusterFixture.data, .playback.asSideReader(label: "subs")) == 0)
    }

    /// The AE#1236 shape: the picture starts at 32 s, and the 48 s the file declares are its end.
    @Test("AE#1504: a Matroska file that may declare its end as its duration has no known rate",
          .timeLimit(.minutes(3)))
    func ambiguousDurationGivesNoRate() async throws {
        var file = [UInt8](OneSecondClusterFixture.data)
        var at = 0
        // The first 32 clusters become Void elements of the same size, so nothing else in the file moves.
        for _ in 0..<32 {
            while Array(file[at..<(at + 4)]) != [0x1F, 0x43, 0xB6, 0x75] { at += 1 }
            let payload = Int(file[at + 4] & 0x7F)
            try #require(file[at + 4] & 0x80 != 0 && payload + 3 < 0x7F)
            file[at] = 0xEC
            file[at + 1] = 0x80 | UInt8(payload + 3)
            at += 5 + payload
        }
        #expect(try await Self.rateTold(Data(file), .playback) == 0)
    }

    /// The rate a reader knows once the demuxer has opened `file` with it.
    private static func rateTold(_ file: Data, _ profile: DemuxerOpenProfile) async throws -> Double {
        let origin = try #require(KeepAliveRangeOrigin(data: file))
        defer { origin.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/clip.mkv"))
        return try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                let demuxer = Demuxer()
                defer { demuxer.close() }
                continuation.resume(with: Result {
                    try demuxer.open(url: url, profile: profile)
                    return try #require(demuxer.avioProvider as? AVIOReader).sourceBytesPerSecondForTesting
                })
            }
        }
    }

    /// 128 kbit/s audio over a connection that brings 400: under the 0.8 Mbit/s floor, and three times
    /// what the source needs.
    @Test("AE#1504: a source slower than the trickle floor is measured against itself",
          .timeLimit(.minutes(3)))
    func lowBitrateSourceIsNoTrickle() async throws {
        let pace = Pace.drip(bytes: 5 * 1024, everyUs: 100_000)
        let origin = try Self.origin(firstRange: pace, others: pace)
        defer { origin.stop() }
        let reader = try await Self.open(origin, sourceRate: 16_000)
        defer { reader.markClosed(); reader.close() }

        _ = Self.read(reader, bytes: 4 * Self.mb)
        try await waitFor { !Self.connections(origin).isEmpty }
        let ended = try await waitFor(upTo: .seconds(3 * Self.stallTimeout)) {
            reader.trickleEndCountForTesting > 0 || reader.slowConnectionEndCountForTesting > 0
        }
        #expect(!ended)
    }
}
