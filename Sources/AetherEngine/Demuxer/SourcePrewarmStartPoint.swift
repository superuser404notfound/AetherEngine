import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import os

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
        /// Bytes between `offset` and the keyframe: audio an MP4 keeps in front of it.
        var leadBytes: Int64 = 0
        /// `offset` is a Matroska Cluster, so the bytes there have to begin with its ID.
        var isCluster = false

        func starting(at other: Int64) -> Point {
            other == offset ? self : Point(offset: other, positions: positions)
        }

        /// AE#958: an origin can answer a range with other bytes under correct headers, and the reader has
        /// nothing to compare these with. A Cluster ID is the one thing known about them.
        func accepts(_ bytes: Data) -> Bool {
            !isCluster || bytes.starts(with: [0x1F, 0x43, 0xB6, 0x75])
        }
    }

    /// An MP4 whose audio lies further from its video than this is not read front to back anyway.
    static let maxLeadBytes: Int64 = 4 * 1024 * 1024

    /// Where to begin so that the audio for the keyframe's moment is in the span too. The demuxer places
    /// each MP4 track on its own, so an audio chunk can lie well before the picture.
    static func leadBytes(video: Int64, audio: [Int64]) -> Int64 {
        video - (audio.filter { $0 > 0 && $0 < video && video - $0 <= maxLeadBytes }.min() ?? video)
    }

    /// Nil wherever the session would not plan from an index either (no Cues, a `moov` past the warm
    /// head, MPEG-TS), and where the position falls into the first segment, which the head covers. Also nil when
    /// an unplayed track outlasts the film (`playedTracksDuration`): which audio will play isn't known here.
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
        // Without its Cues a Matroska still has entries, one per keyframe the parse met in the head.
        guard !isMatroska || entries.contains(where: { $0.pos >= Int64(head.count) }) else { return nil }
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
        // The software path has no segments: it seeks to the last keyframe before the position. Only what
        // the file declares is known here, not the load's options.
        guard let codec = stream.codecpar?.pointee else { return nil }
        let isSegmented = !VideoRoutingPolicy.requiresSoftwarePath(
            codecID: codec.codec_id, fieldOrder: codec.field_order,
            av1Available: VTCapabilityProbe.av1HardwareUsable)
        let seconds = Double(timeBase.num) / Double(timeBase.den)
        let zero = SWClockAnchorPolicy.resumeSessionZero(sourceOriginSeconds: demuxer.resolvedSourceStartOrigin)
        let starts = isSegmented
            ? plan.map { (pts: $0.startPts, seconds: $0.startSeconds) }
            : keyframes.sorted().map { (pts: $0, seconds: Double($0) * seconds - zero) }
        guard let index = starts.lastIndex(where: { $0.seconds <= startPosition }), index > 0,
              let position = entries.first(where: { $0.pts == starts[index].pts })?.pos,
              position > 0, position < total else { return nil }
        let end = index + 1 < starts.count ? starts[index + 1].seconds : .infinity
        var lead: Int64 = 0
        if !isMatroska {
            // 100 ms early: codec delay and edit lists shift the audio's index a little.
            let moment = Double(starts[index].pts) * seconds - 0.1
            lead = leadBytes(video: position, audio: demuxer.audioIndexPositions(atOrBefore: moment))
        }
        return Point(offset: position - lead, positions: starts[index].seconds..<end,
                     leadBytes: lead, isCluster: isMatroska)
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

    private let point: SourcePrewarmStartPoint.Point
    private let lock = NSLock()
    private var receivedBytes: (() -> Data?)?
    private var cancelTransfer: (() -> Void)?
    private var ended = false

    init(point: SourcePrewarmStartPoint.Point) {
        self.point = point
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
        guard let data = bytes?(), data.count >= Self.minimumBytes, point.accepts(data) else { return nil }
        return WarmedStart(span: ResidentSpan(start: point.offset, data: data), positions: point.positions)
    }
}
