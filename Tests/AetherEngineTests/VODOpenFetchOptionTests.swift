import Foundation
import Testing
@testable import AetherEngine

/// What a VOD open asks the origin for first: `LoadOptions.sourceTailPrefetchBytes` (the suffix beside the
/// head) and `LoadOptions.boundsResumedHeadFetch` (the head of a load that starts somewhere else). Judged
/// at the origin, on the ranges it was asked for.
@Suite("VOD open fetches", .offCooperativePool, .timeLimit(.minutes(3)))
struct VODOpenFetchOptionTests {

    private let fileSize: Int64 = 512 * 1024 * 1024

    /// Also forgets any suffix-range verdict an earlier test left on this port (`forgetForTesting`).
    private func url(_ server: ThrottledOriginServer) -> URL {
        let url = URL(string: "http://127.0.0.1:\(server.port)/movie.bin")!
        SuffixRangeSupport.shared.forgetForTesting(url)
        return url
    }

    private func read(_ reader: AVIOReader, _ size: Int) -> Int32 {
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buf.deallocate() }
        return reader.read(into: buf, size: Int32(size))
    }

    // MARK: - Tail prefetch

    @Test("the tail prefetch is clamped to 64 KB...4 MB, and nil is the reader's own", arguments: [
        (nil, 65_536), (Int.min, 65_536), (0, 65_536), (65_536, 65_536), (512 * 1024, 512 * 1024),
        (4 << 20, 4 << 20), (Int.max, 4 << 20),
    ] as [(Int?, Int)])
    func tailClamp(requested: Int?, expected: Int) {
        #expect(AVIOReader.tailPrefetchBytes(requested: requested) == expected)
    }

    @Test("the origin is asked for the suffix the load named", arguments: [(nil, 65_536), (512 * 1024, 512 * 1024)]
        as [(Int?, Int64)])
    func tailRequestSize(requested: Int?, expected: Int64) async throws {
        let server = try #require(ThrottledOriginServer(totalSize: fileSize))
        defer { server.stop() }
        let reader = AVIOReader(url: url(server), tailPrefetchBytes: requested)
        defer { reader.markClosed(); reader.close() }
        try reader.open()
        try await waitFor { server.requestedRanges.contains { $0.start == fileSize - expected } }
    }

    /// The round trip the option removes: an index that starts 400 KB before the end, as a large film's
    /// Cues do. Budgets pinned for the reason `Issue281ColdStartRoundTripTests` gives.
    @Test("a read in front of the default tail is served from a larger prefetch", arguments: [true, false])
    func largerTailServesTheIndex(asksForMore: Bool) async throws {
        let server = try #require(ThrottledOriginServer(totalSize: fileSize))
        defer { server.stop() }
        let reader = AVIOReader(url: url(server), detourFetchBudget: 90,
                                tailPrefetchBytes: asksForMore ? 512 * 1024 : nil)
        reader.tailPrefetchWaitBudgetForTesting = 90
        defer { reader.markClosed(); reader.close() }
        try reader.open()
        _ = read(reader, 64 * 1024)
        let tail = Int64(asksForMore ? 512 * 1024 : AVIOReader.tailPrefetchBytes)
        try await waitFor { server.requestedRanges.contains { $0.start == fileSize - tail } }

        let index = fileSize - 400 * 1024
        #expect(reader.seek(offset: index, whence: SEEK_SET) == index)
        #expect(read(reader, 4096) == 4096)
        #expect(server.requestedRanges.contains { $0.start == index } == !asksForMore,
                "\(server.requestedRanges)")
    }

    // MARK: - Resumed head

    @Test("the head is bounded only for a resumed VOD load that asked for it")
    @MainActor
    func resumedHeadBound() throws {
        let engine = try AetherEngine()
        let asked = LoadOptions(boundsResumedHeadFetch: true)
        #expect(engine.playbackOpenProfile(options: asked, resumingAt: 600).boundedInitialFetch
                == DemuxerOpenProfile.resumedHeadFetchBytes)
        // A start from zero wants the bytes behind the head next.
        for position in [nil, 0, -1, .nan] as [Double?] {
            #expect(engine.playbackOpenProfile(options: asked, resumingAt: position).boundedInitialFetch == nil)
        }
        #expect(engine.playbackOpenProfile(options: LoadOptions(), resumingAt: 600).boundedInitialFetch == nil)

        var live = asked
        live.isLive = true
        #expect(engine.playbackOpenProfile(options: live, resumingAt: 600).boundedInitialFetch == nil)
        var held = asked
        held.heldSourceConnection = true
        #expect(engine.playbackOpenProfile(options: held, resumingAt: 600).boundedInitialFetch == nil)
    }

    @Test("a bound the profile already carries stays")
    func existingBoundStays() {
        let reopen = DemuxerOpenProfile.restartReopen
        #expect(reopen.boundedInitialFetch != nil)
        #expect(reopen.withResumedHeadBound(true, resumingAt: 600, isLive: false).boundedInitialFetch
                == reopen.boundedInitialFetch)
    }

    @Test("the options ride the profile to the reader's first requests")
    @MainActor
    func profileReachesTheOrigin() async throws {
        let server = try #require(ThrottledOriginServer(totalSize: fileSize))
        defer { server.stop() }
        let engine = try AetherEngine()
        let options = LoadOptions(sourceTailPrefetchBytes: 1 << 20, boundsResumedHeadFetch: true)
        let profile = engine.playbackOpenProfile(options: options, resumingAt: 600)
        let source = url(server)
        // The body is no container, so the open fails. The requests it made are what is judged.
        await Task.detached { [profile] in
            let demuxer = Demuxer()
            defer { demuxer.close() }
            _ = try? demuxer.open(url: source, extraHeaders: [:], profile: profile)
        }.value
        try await waitFor { server.requestedRanges.contains { $0.start == fileSize - (1 << 20) } }
        let head = try #require(server.requestedRanges.first { $0.start == 0 })
        #expect(head.end == DemuxerOpenProfile.resumedHeadFetchBytes - 1)
    }
}
