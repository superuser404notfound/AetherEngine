import Foundation

/// The bytes at a resume position, fetched by a warm beside the head.
struct WarmedStart: Sendable, Equatable {
    let span: ResidentSpan
    /// The start positions this span serves, in seconds: the planned segment it opens. A load that
    /// starts elsewhere does not read here, so it does not take the span.
    let positions: Range<Double>
}

/// Where a load that resumes mid-file reads its first media, worked out from a warm's own bytes.
///
/// The head and the tail of a Matroska with Cues, or the head of a fast-start MP4, hold the container's
/// keyframe index. Reading it here costs no request. The index goes through the planner the session
/// uses, because the first producer starts at the segment that holds the position and not at the
/// position.
enum SourcePrewarmStartPoint {

    struct Point: Equatable {
        let offset: Int64
        let positions: Range<Double>
    }

    /// How far before the keyframe an MP4 warm begins: its index names the video sample, and the audio
    /// chunk for the same moment may sit just before it. A Matroska index names the Cluster, which holds both.
    static let mp4LeadBytes: Int64 = 512 * 1024

    /// Nil wherever the session would not plan from an index either (no Cues, a `moov` past the warm
    /// head, MPEG-TS), and where the position falls into the first segment, which the head covers.
    static func locate(head: Data, tail: ResidentSpan?, total: Int64,
                       startPosition: Double, vodSegmentDuration: Double?) -> Point? {
        guard startPosition.isFinite, startPosition > 0 else { return nil }
        let isMatroska = SourcePrewarmPlan.isMatroska(head)
        guard isMatroska || SourcePrewarmPlan.isMP4Family(head) else { return nil }

        let reader = SpanReader(spans: [ResidentSpan(start: 0, data: head)] + (tail.map { [$0] } ?? []),
                                total: total)
        let demuxer = Demuxer()
        defer { demuxer.close() }
        guard (try? demuxer.open(reader: reader, profile: .subtitleSideDemuxer(
            callerProbesize: nil, callerMaxAnalyzeDuration: nil))) != nil else { return nil }
        let video = demuxer.videoStreamIndex
        guard video >= 0, let stream = demuxer.stream(at: video)?.pointee else { return nil }
        let timeBase = stream.time_base
        if isMatroska {
            // libavformat reads the Cues on the first seek.
            _ = demuxer.seekBounded(to: demuxer.indexPrewarmTargetSeconds, timeout: 1)
        }
        let entries = demuxer.indexedKeyframeEntries(streamIndex: video)
        let keyframes = entries.map(\.pts)
        // Without the stream analysis an MP4 states its length on the track only.
        let trackSeconds = stream.duration > 0 && timeBase.den > 0
            ? Double(stream.duration) * Double(timeBase.num) / Double(timeBase.den) : 0
        let duration = demuxer.duration > 0 ? demuxer.duration : trackSeconds
        guard HLSVideoEngine.keyframeIndexIsTrustworthy(
            keyframes: keyframes, videoTimeBase: timeBase, sourceDurationSeconds: duration) else { return nil }

        let cut = VODSegmentCut(requestedSeconds: vodSegmentDuration)
        let plan = HLSVideoEngine.collapseShortSegments(
            HLSVideoEngine.buildKeyframeSegmentPlan(
                keyframes: keyframes, videoTimeBase: timeBase,
                sourceDurationSeconds: duration, targetSeconds: cut.targetSeconds),
            minDurationSeconds: cut.shortSegmentFloorSeconds)
        guard let index = plan.lastIndex(where: { $0.startSeconds <= startPosition }), index > 0 else { return nil }
        let segment = plan[index]
        guard let position = entries.first(where: { $0.pts == segment.startPts })?.pos,
              position > 0, position < total else { return nil }
        let end = index + 1 < plan.count ? plan[index + 1].startSeconds : .infinity
        return Point(offset: max(0, position - (isMatroska ? 0 : mp4LeadBytes)),
                     positions: segment.startSeconds..<end)
    }

    /// Reads the resident spans at their real offsets. Anything between them is a read error, so a
    /// container that wants more than the warm holds fails its open instead of seeing a truncated file.
    final class SpanReader: IOReader, @unchecked Sendable {
        private let spans: [ResidentSpan]
        private let total: Int64
        private let lock = NSLock()
        private var position: Int64 = 0

        init(spans: [ResidentSpan], total: Int64) {
            self.spans = spans
            self.total = total
        }

        var discImageProbeEnabled: Bool { false }

        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            guard let buffer, size > 0 else { return -1 }
            lock.lock()
            defer { lock.unlock() }
            guard position < total else { return 0 }
            for span in spans {
                if let count = span.serve(into: buffer, maxLen: Int(size), at: position) {
                    position += Int64(count)
                    return Int32(count)
                }
            }
            return -1
        }

        func seek(offset: Int64, whence: Int32) -> Int64 {
            if whence == 65536 { return total }  // AVSEEK_SIZE
            lock.lock()
            defer { lock.unlock() }
            let base: Int64
            switch whence {
            case SEEK_SET: base = 0
            case SEEK_CUR: base = position
            case SEEK_END: base = total
            default: return -1
            }
            let (target, overflow) = base.addingReportingOverflow(offset)
            guard !overflow, target >= 0 else { return -1 }
            position = target
            return target
        }

        func close() {}
        func cancel() {}
        func makeIndependentReader() -> IOReader? { nil }
    }
}

/// The start span of a warm while it is still arriving. Its head is stored and adoptable by then, so a
/// load that comes early takes what has arrived here as well and ends the transfer.
final class InFlightWarmedStart: @unchecked Sendable {
    /// Below this the span saves nothing worth holding.
    static let minimumBytes = 256 * 1024

    let start: Int64
    let positions: Range<Double>
    private let lock = NSLock()
    private var receivedBytes: (() -> Data?)?
    private var cancelTransfer: (() -> Void)?
    private var ended = false

    init(point: SourcePrewarmStartPoint.Point) {
        start = point.offset
        positions = point.positions
    }

    func attach(receivedBytes: @escaping () -> Data?, cancel: @escaping () -> Void) {
        lock.lock()
        let late = ended
        if !late {
            self.receivedBytes = receivedBytes
            cancelTransfer = cancel
        }
        lock.unlock()
        if late { cancel() }
    }

    /// Ends the transfer. Returns what it delivered, or nil below `minimumBytes`.
    func takePartial() -> WarmedStart? {
        lock.lock()
        let bytes = receivedBytes
        let cancel = cancelTransfer
        receivedBytes = nil
        cancelTransfer = nil
        ended = true
        lock.unlock()
        defer { cancel?() }
        guard let data = bytes?(), data.count >= Self.minimumBytes else { return nil }
        return WarmedStart(span: ResidentSpan(start: start, data: data), positions: positions)
    }
}
