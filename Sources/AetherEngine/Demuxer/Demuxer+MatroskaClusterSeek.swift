import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import Foundation

/// AE#1320: time seeks in a Matroska file whose Cues are missing or stop short of the target.
extension Demuxer {
    enum MatroskaClusterLanding {
        /// A few seconds before the target, on any cluster. For the producer, whose gate drops what comes first.
        case nearby
        /// On the last keyframe at or before the target, for a caller that decodes from the landing.
        case keyframe
    }

    /// libavformat may seek this far past the last indexed keyframe itself: the scan stays short, and a file
    /// with Cues lands here in its last GOP.
    static let matroskaIndexReachSeconds = 10.0
    /// How far before the target a landing may lie.
    static let matroskaClusterWindowSeconds = 8.0
    /// How far back `.keyframe` starts looking, one step per attempt.
    static let matroskaKeyframeLeadSeconds: [Double] = [4, 20, 60]
    /// Budget for the search where the caller armed no deadline of its own.
    static let matroskaClusterSearchTimeout: TimeInterval = 15

    /// Seeks by Cluster timestamps when the index does not reach `timestamp` (in `streamIndex`'s time base, or
    /// `AV_TIME_BASE` for -1). nil when libavformat's own seek is the right one, with nothing moved but the read
    /// position. When the search runs out of time or the origin fails, it lands on the closest cluster it found,
    /// so the rest is ordinary reading that the caller can interrupt.
    /// Caller holds `accessLock` and has run `beginByteSpaceRepositionLocked`.
    func seekMatroskaByClusterLocked(
        _ ctx: UnsafeMutablePointer<AVFormatContext>, to timestamp: Int64, streamIndex: Int32,
        landing: MatroskaClusterLanding, armsDeadline: Bool
    ) -> Bool? {
        guard timeSeekableReader == nil, !isDiscSource, ctx.pointee.duration > 0,
              Self.isMatroska(ctx), let scale = Self.matroskaTimestampScale(ctx) else { return nil }
        let anchor = streamIndex >= 0 ? streamIndex : av_find_default_stream_index(ctx)
        guard anchor >= 0, anchor < Int32(ctx.pointee.nb_streams),
              let stream = ctx.pointee.streams[Int(anchor)] else { return nil }
        let target = streamIndex >= 0 ? timestamp : av_rescale_q(timestamp, Self.avTimeBase, stream.pointee.time_base)
        let reach = Int64(Self.matroskaIndexReachSeconds / scale)
        guard !matroskaIndexCovers(ctx, target: target, scale: scale, reach: reach) else { return nil }
        guard let pb = ctx.pointee.pb, let start = Self.firstMatroskaIndexEntry(ctx) else { return nil }
        let size = avio_size(pb)
        guard size > start.position, Self.isPlausibleIndexTimestamp(target, timeBase: stream.pointee.time_base) else { return nil }

        if matroskaIndexedThrough == nil {
            // The Cues are read on the first seek. This one goes to the first entry, inside what the open read.
            // Under the caller's deadline or none: Cues cut short stay partial for the whole session.
            _ = Self.seekToMatroskaEntry(ctx, stream: stream, start)
            clearLatchedReadStateLocked(ctx)
            latchMatroskaIndexReachLocked(ctx)
            guard !matroskaIndexCovers(ctx, target: target, scale: scale, reach: reach) else { return nil }
        }

        let armsDeadline = armsDeadline && !callerArmedReadDeadline
        if armsDeadline { avioProvider?.beginReadDeadline(secondsFromNow: Self.matroskaClusterSearchTimeout) }
        defer { if armsDeadline { avioProvider?.endReadDeadline() } }
        let began = DispatchTime.now()
        let window = Int64(Self.matroskaClusterWindowSeconds / scale)
        let endSeconds = (Double(max(0, ctx.pointee.start_time)) + Double(ctx.pointee.duration)) / Double(AV_TIME_BASE)
        let endTicks = Int64(min(endSeconds / scale, Self.maxPlausibleIndexTicks))
        var probes = 0
        var bytesRead: Int64 = 0
        let sparing = openProfile.avioHeldConnection
            || (avioProvider as? AVIOReader)?.originAllowsOneRequest == true
        func locate(_ ticks: Int64) -> MatroskaClusterLocator.Cluster {
            let result = MatroskaClusterLocator.locate(
                target: ticks, window: window, start: start, size: size, endTicks: endTicks,
                maxProbes: sparing ? max(0, MatroskaClusterLocator.maxProbesOnSparingOrigin - probes)
                    : MatroskaClusterLocator.maxProbes) { offset, count in
                    readForClusterSearchLocked(ctx, pb: pb, offset: offset, count: count)
            }
            probes += result.probes
            bytesRead += result.bytesRead
            return result.cluster
        }

        matroskaIndexHasHoles = true
        var landed = target
        var ok = false
        switch landing {
        case .nearby:
            let cluster = locate(target)
            landed = cluster.ticks
            clearLatchedReadStateLocked(ctx)
            ok = Self.seekToMatroskaEntry(ctx, stream: stream, cluster)
        case .keyframe:
            // Only video goes far without a keyframe. An audio block always is one, and a subtitle track has no
            // more to find further back than its reader asked for.
            let isVideo = stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO
            let readUntil = began + matroskaKeyframeReadSeconds
            var through = target
            var previous: MatroskaClusterLocator.Cluster?
            // The few probes are for the whole seek, so there is one attempt, with the lead that nearly always holds a
            // keyframe. Its landing may lie further back, and the read from there finds the last one.
            let leads = sparing ? [Self.matroskaKeyframeLeadSeconds[1]] : Self.matroskaKeyframeLeadSeconds
            for (attempt, lead) in leads.enumerated() {
                var cluster = locate(max(start.ticks, target - Int64(lead / scale)))
                // Out of time, a search answers whatever it had, down to the head of the file.
                if let previous, avioProvider?.readDeadlineFired == true { cluster = previous }
                previous = cluster
                landed = cluster.ticks
                clearLatchedReadStateLocked(ctx)
                ok = Self.seekToMatroskaEntry(ctx, stream: stream, cluster)
                guard ok, stream.pointee.discard.rawValue < AVDISCARD_ALL.rawValue else { break }
                let keyframe = lastKeyframeLocked(
                    ctx, streamIndex: anchor, from: cluster.ticks, through: through, until: readUntil)
                clearLatchedReadStateLocked(ctx)
                let outOfTime = DispatchTime.now() >= readUntil || avioProvider?.readDeadlineFired == true
                var landing = keyframe ?? cluster
                var verified = keyframe != nil
                if keyframe == nil, !outOfTime, isVideo, !sparing, attempt == leads.count - 1 {
                    // A GOP longer than the last lead: the nearest keyframe known to be one, at worst the first.
                    landing = Self.indexedKeyframe(stream, atOrBefore: target) ?? start
                    verified = true
                } else if keyframe == nil, outOfTime, isVideo, attempt == 0, !sparing {
                    let further = locate(max(start.ticks, target - Int64(Self.matroskaKeyframeLeadSeconds[1] / scale)))
                    if avioProvider?.readDeadlineFired != true { landing = further }
                    clearLatchedReadStateLocked(ctx)
                }
                landed = landing.ticks
                ok = Self.seekToMatroskaEntry(ctx, stream: stream, landing)
                dropsUntilKeyframe = !verified && isVideo ? (anchor, target) : nil
                if keyframe != nil || !isVideo || cluster == start || outOfTime || isCloseRequested { break }
                // Nothing from here up to the target, so the next attempt stops reading here.
                through = cluster.ticks
            }
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1_000_000
        EngineLog.emit(
            "[Demuxer] AE#1320 no Cues up to \(String(format: "%.3f", Double(target) * scale))s: cluster search landed at "
            + "\(String(format: "%.3f", Double(landed) * scale))s (\(probes) probes, \(bytesRead >> 10) KB, "
            + "\(String(format: "%.0f", ms))ms\(avioProvider?.readDeadlineFired == true ? ", out of time" : ""))",
            category: .demux)
        return ok
    }

    static func isMatroska(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        ctx.pointee.iformat?.pointee.name.map { strstr($0, "matroska") != nil } ?? false
    }

    /// Records how far the index reaches without a gap, before anything reads further on in the file. Every
    /// keyframe read enters the index, so after a jump its last entry no longer says that. Caller holds `accessLock`.
    func latchMatroskaIndexReachLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        guard matroskaIndexedThrough == nil else { return }
        matroskaIndexedThrough = Self.indexedKeyframeExtent(ctx)?.last
    }

    private func matroskaIndexCovers(
        _ ctx: UnsafeMutablePointer<AVFormatContext>, target: Int64, scale: Double, reach: Int64
    ) -> Bool {
        guard let last = matroskaIndexedThrough ?? Self.indexedKeyframeExtent(ctx)?.last else { return false }
        return target <= Int64((last / scale).rounded()) + (matroskaIndexHasHoles ? 0 : reach)
    }

    /// The first keyframe the open indexed, on the video stream where there is one.
    private static func firstMatroskaIndexEntry(
        _ ctx: UnsafeMutablePointer<AVFormatContext>
    ) -> MatroskaClusterLocator.Cluster? {
        let video = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        let order = (video >= 0 ? [Int(video)] : []) + (0..<Int(ctx.pointee.nb_streams)).filter { $0 != Int(video) }
        for i in order {
            guard let stream = ctx.pointee.streams[i], avformat_index_get_entries_count(stream) > 0,
                  let entry = avformat_index_get_entry(stream, 0), entry.pointee.pos > 0,
                  isPlausibleIndexTimestamp(entry.pointee.timestamp, timeBase: stream.pointee.time_base) else { continue }
            return .init(position: entry.pointee.pos, ticks: entry.pointee.timestamp)
        }
        return nil
    }

    /// Puts `entry` into the stream's index and lets libavformat seek to it, which resets its cluster parser.
    /// A byte seek does not: the parser keeps the level it was in and resyncs from the old position.
    /// `matroska_read_seek` scans on when its match is the last entry, so a non-keyframe one goes behind it.
    /// Only a keyframe entry is matched, so a plain cluster is one for the length of the seek and loses the flag
    /// after it: a later seek would take it for a place to decode from. Reading a real keyframe there sets it again.
    private static func seekToMatroskaEntry(
        _ ctx: UnsafeMutablePointer<AVFormatContext>, stream: UnsafeMutablePointer<AVStream>,
        _ entry: MatroskaClusterLocator.Cluster
    ) -> Bool {
        let wasKeyframe = indexedKeyframe(stream, atOrBefore: entry.ticks)?.ticks == entry.ticks
        guard av_add_index_entry(stream, entry.position, entry.ticks, 0, 0, Int32(AVINDEX_KEYFRAME)) >= 0 else { return false }
        defer { if !wasKeyframe { av_add_index_entry(stream, entry.position, entry.ticks, 0, 0, 0) } }
        let count = avformat_index_get_entries_count(stream)
        if let last = avformat_index_get_entry(stream, count - 1), last.pointee.timestamp == entry.ticks {
            av_add_index_entry(stream, entry.position, entry.ticks + 1, 0, 0, 0)
        }
        return avformat_seek_file(ctx, stream.pointee.index, Int64.min, entry.ticks, entry.ticks, 0) >= 0
    }

    private static func indexedKeyframe(
        _ stream: UnsafeMutablePointer<AVStream>, atOrBefore ticks: Int64
    ) -> MatroskaClusterLocator.Cluster? {
        let index = av_index_search_timestamp(stream, ticks, AVSEEK_FLAG_BACKWARD)
        guard index >= 0, let entry = avformat_index_get_entry(stream, index), entry.pointee.timestamp <= ticks else { return nil }
        return .init(position: entry.pointee.pos, ticks: entry.pointee.timestamp)
    }

    private func readForClusterSearchLocked(
        _ ctx: UnsafeMutablePointer<AVFormatContext>, pb: UnsafeMutablePointer<AVIOContext>, offset: Int64, count: Int
    ) -> [UInt8]? {
        guard !isCloseRequested, probeControl?.isStopped != true, avioProvider?.readDeadlineFired != true else { return nil }
        // Not `clearLatchedReadStateLocked`: that also clears an interrupt aimed at this search.
        pb.pointee.eof_reached = 0
        pb.pointee.error = 0
        guard avio_seek(pb, offset, SEEK_SET) == offset else { return nil }
        var chunk = [UInt8](repeating: 0, count: count)
        let got = chunk.withUnsafeMutableBufferPointer { avio_read(pb, $0.baseAddress, Int32(count)) }
        guard avioProvider?.readDeadlineFired != true else { return nil }
        if got == count { return chunk }
        guard got >= 0 || got == FFmpegErr.eof, pb.pointee.error == 0 || pb.pointee.error == FFmpegErr.eof else { return nil }
        return Array(chunk[0..<max(0, Int(got))])
    }

    /// Reads on from a landing until the stream passes `target` and answers its last keyframe in between. Reading
    /// puts every keyframe into the index under the container's own time, which is what a seek has to name (a
    /// VFW track's packets carry a generated PTS, a laced audio block several).
    private func lastKeyframeLocked(
        _ ctx: UnsafeMutablePointer<AVFormatContext>, streamIndex: Int32, from landing: Int64, through target: Int64,
        until: DispatchTime
    ) -> MatroskaClusterLocator.Cluster? {
        guard let stream = ctx.pointee.streams[Int(streamIndex)] else { return nil }
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        guard let packet else { return nil }
        // Another stream far past the target means a sparse one (a subtitle track) has nothing here.
        let limit = Double(target) * Double(stream.pointee.time_base.num) / Double(stream.pointee.time_base.den) + 2
        while !isCloseRequested, probeControl?.isStopped != true, DispatchTime.now() < until, av_read_frame(ctx, packet) >= 0 {
            defer { av_packet_unref(packet) }
            let pts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
            guard pts != Int64.min, let other = ctx.pointee.streams[Int(packet.pointee.stream_index)] else { continue }
            if packet.pointee.stream_index == streamIndex, pts > target { break }
            if Double(pts) * Double(other.pointee.time_base.num) / Double(other.pointee.time_base.den) > limit { break }
        }
        guard let found = Self.indexedKeyframe(stream, atOrBefore: target), found.ticks >= landing else { return nil }
        return found
    }
}
