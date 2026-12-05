import Foundation

/// One entry point of a Blu-ray clip's EP map: a video keyframe's presentation time on the clip's own
/// clock (45 kHz) and the source packet it starts at (192 bytes each in an `.m2ts`).
struct CLPIEntryPoint: Sendable, Equatable {
    let pts45k: UInt64
    let spn: UInt32
}

/// Reads the EP map out of a clip information file (`BDMV/CLIPINF/NNNNN.clpi`).
enum CLPIParser {
    /// The primary video PID. A dual-layer Dolby Vision clip maps its enhancement layer on another PID;
    /// seeking only needs the base layer's keyframes.
    static let primaryVideoPID = 0x1011

    /// The primary video stream's entry points, ascending by time, or empty when the file is not a
    /// readable CLPI (the caller keeps seeking by timestamp then).
    ///
    /// Field layout as in libbluray's `clpi_access_point`: a coarse entry is 8 bytes
    /// (ref_to_EP_fine_id 18 bits, PTS_EP_coarse 14, SPN_EP_coarse 32), a fine entry 4 bytes
    /// (angle change 1 bit, I-end offset 3, PTS_EP_fine 11, SPN_EP_fine 17). The full time (45 kHz) is
    /// `((coarse & ~1) << 18) + (fine << 8)`, the full packet number `(coarse & ~0x1FFFF) + fine`.
    static func entryPoints(_ data: [UInt8]) -> [CLPIEntryPoint] {
        func be16(_ at: Int) -> Int { (Int(data[at]) << 8) | Int(data[at + 1]) }
        func be32(_ at: Int) -> UInt32 {
            (UInt32(data[at]) << 24) | (UInt32(data[at + 1]) << 16) | (UInt32(data[at + 2]) << 8) | UInt32(data[at + 3])
        }
        guard data.count >= 20, Array(data[0..<4]) == Array("HDMV".utf8) else { return [] }
        let cpiOffset = Int(be32(16))
        guard cpiOffset > 0, cpiOffset + 4 <= data.count else { return [] }
        let cpiLength = Int(be32(cpiOffset))
        let cpiEnd = cpiOffset + 4 + cpiLength
        guard cpiLength > 0, cpiEnd <= data.count else { return [] }
        // 12 reserved bits and the 4-bit CPI type; the EP map's own addresses count from after them.
        let epMapPos = cpiOffset + 4 + 2
        guard epMapPos + 2 <= cpiEnd else { return [] }
        let streamCount = Int(data[epMapPos + 1])
        var pos = epMapPos + 2
        var chosen: (pid: Int, coarse: Int, fine: Int, start: Int)?
        for _ in 0..<streamCount {
            guard pos + 12 <= cpiEnd else { return [] }
            // PID 16 bits, then 64 bits of reserved 10, stream type 4, coarse count 16, fine count 18
            // and the upper 16 bits of the stream table's start address, then its lower 16 bits.
            let pid = be16(pos)
            let packed = (UInt64(be32(pos + 2)) << 32) | UInt64(be32(pos + 6))
            let coarseCount = Int((packed >> 34) & 0xFFFF)
            let fineCount = Int((packed >> 16) & 0x3FFFF)
            let start = Int((UInt32(truncatingIfNeeded: packed & 0xFFFF) << 16) | UInt32(be16(pos + 10)))
            if chosen == nil || pid == primaryVideoPID || (chosen!.pid != primaryVideoPID && pid < chosen!.pid) {
                chosen = (pid, coarseCount, fineCount, start)
            }
            pos += 12
        }
        guard let table = chosen, table.coarse > 0, table.fine > 0 else { return [] }
        let streamPos = epMapPos + table.start
        guard streamPos + 4 <= cpiEnd else { return [] }
        let fineStart = Int(be32(streamPos))
        let coarsePos = streamPos + 4
        let finePos = streamPos + fineStart
        guard coarsePos + table.coarse * 8 <= cpiEnd, finePos + table.fine * 4 <= cpiEnd else { return [] }
        var fineEntries: [(pts: UInt64, spn: UInt32)] = []
        fineEntries.reserveCapacity(table.fine)
        for i in 0..<table.fine {
            let raw = be32(finePos + i * 4)
            fineEntries.append((UInt64((raw >> 17) & 0x7FF), raw & 0x1FFFF))
        }
        var out: [CLPIEntryPoint] = []
        out.reserveCapacity(table.fine)
        for i in 0..<table.coarse {
            let hi = be32(coarsePos + i * 8)
            let spnCoarse = be32(coarsePos + i * 8 + 4)
            let fineFrom = Int(hi >> 14)
            let ptsCoarse = UInt64(hi & 0x3FFF)
            let fineTo = i + 1 < table.coarse ? Int(be32(coarsePos + (i + 1) * 8) >> 14) : table.fine
            // Both come from the file; libbluray clamps the same field (audit NET-205).
            let fineUpper = min(fineTo, table.fine)
            guard fineFrom < fineUpper else { continue }
            for j in fineFrom..<fineUpper {
                let pts = ((ptsCoarse & ~1) << 18) + (fineEntries[j].pts << 8)
                let spn = (spnCoarse & ~0x1FFFF) + fineEntries[j].spn
                out.append(CLPIEntryPoint(pts45k: pts, spn: spn))
            }
        }
        return out.sorted { $0.pts45k < $1.pts45k }
    }
}

/// A clip's EP map together with where each of its STC sequences starts (AE#1169). An STC sequence is
/// a run of one continuous clock; a clip whose clock restarts (two episodes muxed one after the other)
/// holds the same times twice, so a time is only a place once its sequence is known.
struct CLPIMap: Sendable, Equatable {
    /// Entry points ascending by time, as `CLPIParser.entryPoints` returns them.
    let entries: [CLPIEntryPoint]
    /// The first source packet of each STC sequence, indexed by `ref_to_STC_id`. Empty when the file
    /// declares none or the section is unreadable.
    let stcStarts: [UInt32]

    static let empty = CLPIMap(entries: [], stcStarts: [])

    init(entries: [CLPIEntryPoint], stcStarts: [UInt32]) {
        self.entries = entries
        self.stcStarts = stcStarts
    }

    init(_ data: [UInt8]) {
        self.init(entries: CLPIParser.entryPoints(data), stcStarts: CLPIParser.stcSequenceStarts(data))
    }

    /// The keyframes of STC sequence `stcID`, ascending by time, and the packets the sequence spans.
    /// With one sequence (or none declared) every entry over the whole clip; with several, only the ones
    /// inside that sequence, and none for an id the clip does not have.
    func sequence(stcID: Int?) -> STCKeyframes {
        guard stcStarts.count > 1 else { return STCKeyframes(entries: entries, firstPacket: 0, endPacket: nil) }
        guard let stcID, stcID >= 0, stcID < stcStarts.count else {
            return STCKeyframes(entries: [], firstPacket: 0, endPacket: nil)
        }
        let lower = stcStarts[stcID]
        let upper = stcID + 1 < stcStarts.count ? stcStarts[stcID + 1] : nil
        let inside = entries.filter { entry in entry.spn >= lower && upper.map { entry.spn < $0 } ?? true }
        return STCKeyframes(entries: inside, firstPacket: lower, endPacket: upper)
    }

    func entries(stcID: Int?) -> [CLPIEntryPoint] { sequence(stcID: stcID).entries }
}

/// One STC sequence of a clip: its keyframes ascending by time, and the packets it spans
/// (`endPacket` nil runs to the clip's end).
struct STCKeyframes: Sendable, Equatable {
    let entries: [CLPIEntryPoint]
    let firstPacket: UInt32
    let endPacket: UInt32?

    static let none = STCKeyframes(entries: [], firstPacket: 0, endPacket: nil)
}

extension CLPIParser {
    /// The first source packet of every STC sequence the clip's SequenceInfo declares, by STC id.
    ///
    /// Layout as libbluray's `clpi_parse_sequence`: SequenceInfo's address at header offset 8; there a
    /// length (4), a reserved byte, the ATC sequence count (1); per ATC sequence its start packet (4), its
    /// STC sequence count (1) and the id of its first STC sequence (1); per STC sequence the PCR PID (2),
    /// its start packet (4) and its presentation start and end (4 each). Blu-ray clips carry one ATC
    /// sequence; the STC ids of a second one would continue the list. Empty on anything unreadable.
    static func stcSequenceStarts(_ data: [UInt8]) -> [UInt32] {
        func be32(_ at: Int) -> Int {
            (Int(data[at]) << 24) | (Int(data[at + 1]) << 16) | (Int(data[at + 2]) << 8) | Int(data[at + 3])
        }
        guard data.count >= 20, Array(data[0..<4]) == Array("HDMV".utf8) else { return [] }
        let start = be32(8)
        guard start > 0, start + 6 <= data.count else { return [] }
        let end = min(data.count, start + 4 + be32(start))
        let atcCount = Int(data[start + 5])
        var pos = start + 6
        var starts: [UInt32] = []
        for _ in 0..<atcCount {
            guard pos + 6 <= end else { return [] }
            let stcCount = Int(data[pos + 4])
            let firstID = Int(data[pos + 5])
            pos += 6
            guard starts.count == firstID else { return [] }
            for _ in 0..<stcCount {
                guard pos + 14 <= end else { return [] }
                starts.append(UInt32(be32(pos + 2)))
                pos += 14
            }
        }
        // A sequence starts after the one before it, or the ranges built from them mean nothing.
        guard zip(starts, starts.dropFirst()).allSatisfy({ $0 < $1 }) else { return [] }
        return starts
    }
}

/// Where each keyframe of the selected Blu-ray title is, by its clips' EP maps.
///
/// A timestamp seek over a multi-clip title is a binary search over bytes by PTS, and the clips of a
/// title often each run their own clock from the same start (both clips of one title from 11.6 s), so
/// the search cannot tell the clips apart and lands in whichever it meets. The clip's own map does not
/// need to: the folded title time names the clip, the clip's `in_time` turns it back into that clip's
/// clock, and the entry gives the byte, so the seek is one byte reposition.
struct DiscSeekTable: Sendable {
    struct Clip: Sendable {
        /// The clip's first byte in the concatenated title stream.
        let concatByteStart: Int64
        /// Title time before the clip, from the playlist's play items (wrap-free).
        let cumulativeBeforeSec: Double
        /// The play item's `in_time`: where on the clip's own clock the title starts using it.
        let inTimeSec: Double
        let entries: [CLPIEntryPoint]
        /// Bytes of the clip file in front of the play item's part (AE#1169): an entry's packet counts from
        /// the clip's first byte, the concatenated stream from the part's.
        var clipByteSkip: Int64 = 0
        /// Where the part ends in the clip file, nil at the clip's end. Keyframes past it are not played.
        var clipByteEnd: Int64? = nil
    }

    let clips: [Clip]

    /// The byte of the last keyframe at or before `seconds` on the demuxer's source axis (clip 0's
    /// observed timestamp base plus the folded title time, AE#105), with the clip it is in and its time on
    /// that clip's clock. `base0Sec` is NaN until the first clip's base has been read; the play item's
    /// `in_time` stands in for it then.
    func keyframe(forSourceSeconds seconds: Double, base0Sec: Double) -> (offset: Int64, clip: Int, keyframeSec: Double)? {
        guard let first = clips.first, seconds.isFinite else { return nil }
        let base = base0Sec.isFinite ? base0Sec : first.inTimeSec
        let titleTime = max(0, seconds - base)
        guard let k = clips.lastIndex(where: { $0.cumulativeBeforeSec <= titleTime + 0.001 }) else { return nil }
        let clip = clips[k]
        guard !clip.entries.isEmpty else { return nil }
        // A huge seek target would overflow UInt64 (audit, cross-slice note NET).
        let ticks = (clip.inTimeSec + (titleTime - clip.cumulativeBeforeSec)) * discTickRate
        let raw45k = ticks.isFinite ? UInt64(min(max(0, ticks), 1e18)) : UInt64(1e18)
        // A cut part holds only the keyframes from its first byte on.
        let firstInPart = clip.clipByteSkip > 0
            ? (clip.entries.firstIndex { Int64($0.spn) * 192 >= clip.clipByteSkip } ?? clip.entries.count)
            : 0
        let last = clip.clipByteEnd.map { end in
            (clip.entries.lastIndex { Int64($0.spn) * 192 < end } ?? -1)
        } ?? clip.entries.count - 1
        guard firstInPart <= last else { return nil }
        var lo = firstInPart
        var hi = last
        var best = firstInPart
        while lo <= hi {
            let mid = (lo + hi) / 2
            if clip.entries[mid].pts45k <= raw45k {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        let entry = clip.entries[best]
        let (offset, overflow) = clip.concatByteStart.addingReportingOverflow(Int64(entry.spn) * 192 - clip.clipByteSkip)
        guard !overflow else { return nil }
        return (offset, k, Double(entry.pts45k) / discTickRate)
    }
}

extension DiscReader {
    /// Distinct clips whose CLPI a seek table reads at most.
    static let maxSeekTableClips = 256

    /// The selected title's seek table, from the CLPI of each clip the title resolved. `resolved` lists
    /// those clips with their play item index and their first byte in the concatenated stream. It follows
    /// the title as `plan` plays it: a cut play item maps title time from its first keyframe and its
    /// packets from its first byte (AE#1169). `entriesOf` answers the keyframes of a clip's STC sequence,
    /// empty when it has none. nil when the playlist carries no `in_time`s or any clip has no readable EP
    /// map, so a title is either sought by its maps throughout or by timestamp throughout.
    static func buildSeekTable(title: DiscTitle, plan: PlayItemPlan,
                               resolved: [(item: Int, clip: String, byteStart: Int64)],
                               entriesOf: (String, Int?) -> STCKeyframes) -> DiscSeekTable? {
        guard let inTimes = plan.startTicks, !resolved.isEmpty else { return nil }
        // One small file per distinct clip. A real title has a handful; a title past this is not worth a
        // request per clip before the first frame, and keeps seeking by timestamp.
        guard Set(resolved.map(\.clip)).count <= maxSeekTableClips else { return nil }
        let cumulativeBefore = plan.cumulativeBeforeTicks
        var clips: [DiscSeekTable.Clip] = []
        for item in resolved {
            guard item.item < inTimes.count else { return nil }
            let stcIDs = title.bdClipSTCIDs ?? []
            let entries = entriesOf(item.clip, item.item < stcIDs.count ? stcIDs[item.item] : nil).entries
            guard !entries.isEmpty else {
                EngineLog.emit("[disc] seek table: clip \(item.clip) has no readable EP map; seeking by timestamp", category: .demux)
                return nil
            }
            let cut = item.item < plan.cuts.count ? plan.cuts[item.item] : nil
            clips.append(.init(concatByteStart: item.byteStart,
                               cumulativeBeforeSec: item.item < cumulativeBefore.count
                                   ? Double(cumulativeBefore[item.item]) / discTickRate : 0,
                               inTimeSec: Double(inTimes[item.item]) / discTickRate,
                               entries: entries, clipByteSkip: cut?.byteStart ?? 0, clipByteEnd: cut?.byteEnd))
        }
        EngineLog.emit("[disc] seek table: \(clips.count) clip(s), entries=\(clips.map(\.entries.count))", category: .demux)
        return DiscSeekTable(clips: clips)
    }
}
