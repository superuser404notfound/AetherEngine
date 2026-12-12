import Foundation
import AVFAudio

/// #95 follow-up: network-sourced, playhead-following twin of LoopbackAudioReader for the
/// loadRemoteHLS path (which has no loopback producer/cache to read). VOD follows the playhead by
/// cumulative-EXTINF index; live aligns segments against AVPlayer's live edge and playhead so
/// captions harness AVPlayer's natural live holdback as read-ahead instead of lagging behind.
/// Best-effort, lossy, never stalls playback. sourceTime rides the reader's own cumulative clock
/// (not container PTS), so it aligns with nativeHost.currentTime on VOD and is aligned to
/// AVPlayer's playback timeline on live.
final class AudioTapHLSReader: @unchecked Sendable {

    struct Dependencies: @unchecked Sendable {
        let playhead: @Sendable () -> Double?
        let liveEdge: @Sendable () -> Double?
        let mediaURL: URL
        let fetchPlaylist: @Sendable (URL) async throws -> HLSMediaPlaylist
        let fetchSegment: @Sendable (_ uri: String, _ crypt: HLSSegmentCrypt?) async throws -> Data
        let decodeSegment: @Sendable (Data) -> [AudioTapChunk]
        let emit: @Sendable (AudioTapBuffer) -> Void

        init(
            playhead: @escaping @Sendable () -> Double?,
            liveEdge: @escaping @Sendable () -> Double? = { nil },
            mediaURL: URL,
            fetchPlaylist: @escaping @Sendable (URL) async throws -> HLSMediaPlaylist,
            fetchSegment: @escaping @Sendable (_ uri: String, _ crypt: HLSSegmentCrypt?) async throws -> Data,
            decodeSegment: @escaping @Sendable (Data) -> [AudioTapChunk],
            emit: @escaping @Sendable (AudioTapBuffer) -> Void
        ) {
            self.playhead = playhead
            self.liveEdge = liveEdge
            self.mediaURL = mediaURL
            self.fetchPlaylist = fetchPlaylist
            self.fetchSegment = fetchSegment
            self.decodeSegment = decodeSegment
            self.emit = emit
        }
    }

    enum StepResult: Equatable { case decoded, slept, reanchored, finished }

    private static let liveDriftReanchorThreshold: Double = 4.0

    private let deps: Dependencies
    private var task: Task<Void, Never>?
    private let lock = NSLock()
    private var stopped = false

    // Stepping state (single ingest task).
    private var isVOD = false
    private var durations: [Double] = []
    private var cumulativeStart: [Double] = []     // playlist-axis start time per segment index
    private var playlist: HLSMediaPlaylist?
    private var nextIndex: Int?
    private var nextLiveSequence: Int?
    private var liveSequenceRegressionCount = 0
    private var liveAlignedStarts: [Double] = []
    private var liveAlignedEnds: [Double] = []
    /// Aligned start per media sequence from the last alignment. A refetched playlist that overlaps
    /// it is extended by EXTINF, and a new measurement against AVPlayer's edge can only move it
    /// forward: the tap often sees a new segment before AVPlayer reloads, and that stale edge would
    /// shift every start back a segment.
    private var liveStartBySequence: [Int: Double] = [:]
    /// The mapping came from the holdback estimate before AVPlayer reported an edge.
    private var liveMappingIsEstimate = false
    private var lastDecodedEndPTS: Double?          // end of the reader's cumulative clock
    private var lastEmittedEndPTS: Double?          // pacing input: what the consumer has
    private var previousPlayhead: Double?
    private var held = AudioTapHeldBuffers()
    private var pendingDiscontinuity = true

    init(deps: Dependencies) { self.deps = deps }

    func start() {
        task = BlockingWork.detached(priority: .utility) { [self] in await run() }
    }

    func stop() {
        lock.lock(); stopped = true; let t = task; task = nil; lock.unlock()
        t?.cancel()
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func run() async {
        guard let media = try? await deps.fetchPlaylist(deps.mediaURL) else { return }
        prime(playlist: media)
        while !isStopped {
            let step = isVOD ? await stepVOD() : await stepLive()
            if step == .finished { return }
            if step != .decoded {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    /// Test seam: set VOD mode + durations without hitting the network.
    func primeForTest(playlist: HLSMediaPlaylist) { prime(playlist: playlist) }

    private func prime(playlist media: HLSMediaPlaylist) {
        playlist = media
        isVOD = media.hasEndList
        durations = media.segments.map { $0.duration }
        cumulativeStart = []
        var acc = 0.0
        for d in durations { cumulativeStart.append(acc); acc += d }
    }

    // MARK: - VOD (internal for await-driven tests)

    func stepVOD() async -> StepResult {
        guard let media = playlist else { return .finished }
        let playhead = deps.playhead() ?? 0
        let decision = AudioTapPacing.decide(lastDecodedEndPTS: lastEmittedEndPTS, playhead: playhead,
                                             previousPlayhead: previousPlayhead,
                                             leadSeconds: AudioTapDefaults.leadSeconds,
                                             toleranceSeconds: AudioTapDefaults.toleranceSeconds)
        previousPlayhead = playhead
        switch decision {
        case .reanchor:
            nextIndex = VideoSegmentProvider.segmentIndex(forPlaylistTime: playhead, durations: durations)
            lastDecodedEndPTS = nil
            lastEmittedEndPTS = nil
            held.clear()
            pendingDiscontinuity = true
            return .reanchored
        case _ where !held.isEmpty:
            return releaseHeld(playhead: playhead) ? .decoded : .slept
        case .sleep:
            return .slept
        case .decodeNext:
            break
        }
        let idx = nextIndex ?? VideoSegmentProvider.segmentIndex(forPlaylistTime: playhead, durations: durations)
        nextIndex = idx
        guard idx < media.segments.count else { return .slept }   // VOD end
        let segment = media.segments[idx]
        guard let bytes = try? await deps.fetchSegment(segment.uri, segment.crypt), !bytes.isEmpty else {
            nextIndex = idx + 1
            pendingDiscontinuity = true
            return .slept
        }
        let chunks = deps.decodeSegment(bytes)
        guard !chunks.isEmpty else { nextIndex = idx + 1; pendingDiscontinuity = true; return .slept }
        stamp(chunks: chunks, segmentStart: cumulativeStart[idx]) { start, buffer in
            held.append(start: start, buffer: buffer)
        }
        nextIndex = idx + 1
        _ = releaseHeld(playhead: playhead)
        return .decoded
    }

    private func releaseHeld(playhead: Double) -> Bool {
        guard let end = held.release(before: playhead + AudioTapDefaults.leadSeconds,
                                     droppingEndsBefore: playhead - AudioTapDefaults.toleranceSeconds,
                                     emit: deps.emit) else { return false }
        lastEmittedEndPTS = end
        return true
    }

    // MARK: - Live (internal for await-driven tests)

    func stepLive() async -> StepResult {
        guard let playhead = deps.playhead(), playhead.isFinite, playhead > 0 else {
            return .slept
        }

        let decision = AudioTapPacing.decide(
            lastDecodedEndPTS: lastEmittedEndPTS,
            playhead: playhead,
            previousPlayhead: previousPlayhead,
            leadSeconds: AudioTapDefaults.leadSeconds,
            toleranceSeconds: AudioTapDefaults.toleranceSeconds
        )
        previousPlayhead = playhead
        switch decision {
        case .reanchor:
            resetLiveAnchor()
            return .reanchored
        case _ where !held.isEmpty:
            return releaseHeld(playhead: playhead) ? .decoded : .slept
        case .sleep:
            return .slept
        case .decodeNext:
            break
        }

        let needsPlaylistFetch: Bool = {
            guard let cached = playlist, !cached.segments.isEmpty,
                  liveAlignedStarts.count == cached.segments.count,
                  let cursor = nextLiveSequence else {
                return true
            }
            let cachedStart = cached.mediaSequence
            let cachedEnd = cachedStart &+ cached.segments.count
            return cursor < cachedStart || cursor >= cachedEnd
        }()

        let media: HLSMediaPlaylist
        if needsPlaylistFetch {
            guard let fetched = try? await deps.fetchPlaylist(deps.mediaURL),
                  !fetched.segments.isEmpty else {
                return .slept
            }
            prime(playlist: fetched)
            media = fetched
            computeLiveAlignment(for: fetched, playhead: playhead)
        } else if let cached = playlist {
            media = cached
        } else {
            return .slept
        }

        let count = media.segments.count
        guard count > 0, liveAlignedStarts.count == count, liveAlignedEnds.count == count else {
            return .slept
        }

        let windowStart = media.mediaSequence
        let windowEnd = windowStart &+ count
        let idx: Int
        let cursor: Int

        if let existingCursor = nextLiveSequence {
            if existingCursor > windowEnd {
                liveSequenceRegressionCount += 1
                if liveSequenceRegressionCount >= HLSPlaylistTracker.sequenceResetRejoinThreshold {
                    resetLiveAnchor()
                    return .reanchored
                }
                return .slept
            }
            liveSequenceRegressionCount = 0
            if existingCursor == windowEnd {
                return .slept
            }
            if existingCursor < windowStart {
                resetLiveAnchor()
                return .reanchored
            }
            cursor = existingCursor
            idx = existingCursor &- windowStart

            let alignedStart = liveAlignedStarts[idx]
            let alignedEnd = liveAlignedEnds[idx]
            if alignedEnd <= playhead - AudioTapDefaults.toleranceSeconds {
                resetLiveAnchor()
                return .reanchored
            }
            if needsPlaylistFetch,
               let decodedEnd = lastDecodedEndPTS,
               !pendingDiscontinuity,
               abs(decodedEnd - alignedStart) > Self.liveDriftReanchorThreshold {
                resetLiveAnchor()
                return .reanchored
            }
        } else {
            // Initial join or post-reanchor: skip stale segments behind playhead and start at
            // the first segment whose aligned end sits ahead of AVPlayer's playhead.
            let anchorIdx = (0..<count).first { liveAlignedEnds[$0] > playhead } ?? (count - 1)
            idx = anchorIdx
            cursor = windowStart &+ anchorIdx
            nextLiveSequence = cursor
            pendingDiscontinuity = true
        }

        let segment = media.segments[idx]
        let alignedStart = liveAlignedStarts[idx]
        if segment.discontinuityBefore {
            pendingDiscontinuity = true
        }

        if isStopped { return .slept }

        guard let bytes = try? await deps.fetchSegment(segment.uri, segment.crypt), !bytes.isEmpty else {
            nextLiveSequence = cursor &+ 1
            lastDecodedEndPTS = (lastDecodedEndPTS ?? alignedStart) + segment.duration
            pendingDiscontinuity = true
            return .slept
        }
        let chunks = deps.decodeSegment(bytes)
        guard !chunks.isEmpty else {
            nextLiveSequence = cursor &+ 1
            lastDecodedEndPTS = (lastDecodedEndPTS ?? alignedStart) + segment.duration
            pendingDiscontinuity = true
            return .slept
        }

        stamp(chunks: chunks, segmentStart: alignedStart) { start, buffer in
            held.append(start: start, buffer: buffer)
        }
        nextLiveSequence = cursor &+ 1
        _ = releaseHeld(playhead: playhead)
        return .decoded
    }

    private func resetLiveAnchor() {
        nextLiveSequence = nil
        lastDecodedEndPTS = nil
        lastEmittedEndPTS = nil
        held.clear()
        pendingDiscontinuity = true
        liveSequenceRegressionCount = 0
        // The mapping stays: a seek or Jump to Live moves the playhead, not where a segment sits on
        // the item's timeline. A reload replaces the whole tap.
    }

    private func computeLiveAlignment(for media: HLSMediaPlaylist, playhead: Double) {
        let count = media.segments.count
        var endBehindEdge = Array(repeating: 0.0, count: count)
        var startBehindEdge = Array(repeating: 0.0, count: count)
        var trailing = 0.0
        for i in stride(from: count - 1, through: 0, by: -1) {
            endBehindEdge[i] = trailing
            trailing += media.segments[i].duration
            startBehindEdge[i] = trailing
        }
        // AVPlayer's seekable end on a live item is its holdback point, not the end of the playlist.
        // Measured on macOS 27.2 with a 6 x 6 s window: seekableEnd 18.0 while 36 s were loaded, and
        // the playhead started at 18.2. Without HOLD-BACK it holds back three target durations
        // (RFC 8216bis), at most the whole window. seekableEnd alone, never the playhead: it only
        // moves on a playlist reload, and the playhead runs up to a segment past it in between.
        let holdback = min(trailing, 3.0 * media.targetDuration)
        let measuredEdge = deps.liveEdge().flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let measuredEnd = (measuredEdge ?? playhead) + holdback
        var playlistEnd = measuredEnd
        if let overlap = (0..<count).first(where: { liveStartBySequence[media.mediaSequence &+ $0] != nil }),
           let base = liveStartBySequence[media.mediaSequence &+ overlap] {
            let extendedEnd = base + startBehindEdge[overlap]
            // The tap's fetch can list a segment AVPlayer has not reloaded yet, and that fetch
            // measures one segment early. The later measurement is the right one, so the mapping
            // only moves forward. An estimate without AVPlayer's edge never moves a measured one.
            if measuredEdge == nil, !liveMappingIsEstimate {
                playlistEnd = extendedEnd
            } else if liveMappingIsEstimate, measuredEdge != nil {
                playlistEnd = measuredEnd
            } else {
                playlistEnd = max(extendedEnd, measuredEnd)
            }
        }
        liveMappingIsEstimate = measuredEdge == nil
        liveAlignedStarts = startBehindEdge.map { max(0, playlistEnd - $0) }
        liveAlignedEnds = endBehindEdge.map { max(0, playlistEnd - $0) }
        var bySequence: [Int: Double] = [:]
        for i in 0..<count { bySequence[media.mediaSequence &+ i] = liveAlignedStarts[i] }
        liveStartBySequence = bySequence
    }

    // MARK: - Stamp

    /// Stamp a segment's chunks on the reader's cumulative clock and hand each to `deliver` with
    /// its start. The first chunk after an anchor lands at `segmentStart` and carries the pending
    /// discontinuity; subsequent chunks continue from lastDecodedEndPTS so seams abut (the
    /// monotonic filter trims priming overlaps).
    private func stamp(chunks: [AudioTapChunk], segmentStart: Double,
                       deliver: (Double, AudioTapBuffer) -> Void) {
        var cursor = pendingDiscontinuity ? segmentStart : (lastDecodedEndPTS ?? segmentStart)
        for chunk in chunks {
            deliver(cursor, AudioTapBuffer(buffer: chunk.buffer, sourceTime: cursor,
                                           discontinuity: pendingDiscontinuity,
                                           channels: chunk.channels))
            pendingDiscontinuity = false
            cursor += Double(chunk.buffer.frameLength) / AudioTapDefaults.sampleRate
        }
        lastDecodedEndPTS = cursor
    }
}
