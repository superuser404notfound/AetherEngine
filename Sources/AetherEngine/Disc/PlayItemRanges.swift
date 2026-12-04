import Foundation

/// The bytes of a clip one PlayItem plays, and where that part sits on the clip's own clock (AE#1169).
///
/// A PlayItem plays its clip from `in_time` to `out_time`, and a TV disc puts several episodes in one
/// `.m2ts` with one playlist each. The clip's EP map turns the two times into bytes: the part starts at
/// the last keyframe at or before `in_time` and ends where the first keyframe at or after `out_time`
/// starts, the way libbluray cuts a clip. So a cut part starts up to one GOP before `in_time`, and
/// `startTicks` records that keyframe, not `in_time`.
struct PlayItemCut: Sendable, Equatable {
    /// First byte of the part in the clip file, a multiple of 192 (one source packet).
    let byteStart: Int64
    /// End of the part in the clip file (exclusive); nil plays to the end of the clip.
    let byteEnd: Int64?
    /// What the part presents on the clip's clock (45 kHz): its first keyframe, or `in_time` when the
    /// start was not cut, up to its end keyframe, or `out_time` when the end was not cut.
    let startTicks: UInt64
    let endTicks: UInt64
}

/// A title's play items as they are played: which ones are cut, and the timeline those parts make.
/// For a title nothing is cut from, every field equals what the playlist alone gives.
struct PlayItemPlan: Sendable {
    /// One per play item, nil where the whole clip plays.
    let cuts: [PlayItemCut?]
    /// The fold inputs (`DiscTitle.bdClipSubtractTicks` and `bdClipCumulativeBeforeTicks`) over the
    /// parts as played: a cut part runs from its start keyframe to its end keyframe, so the parts follow
    /// each other without overlap and the fold stays monotonic.
    let subtractTicks: [Int64]
    let cumulativeBeforeTicks: [UInt64]
    /// Each play item's first presented time on its clip's clock, what the seek table maps title time
    /// from. nil when the playlist carried no `in_time`s.
    let startTicks: [UInt64]?

    /// The title as the playlist gives it, with no cut.
    static func uncut(_ title: DiscTitle) -> PlayItemPlan {
        let count = title.bdClipIDs?.count ?? 0
        return PlayItemPlan(cuts: Array(repeating: nil, count: count),
                            subtractTicks: title.bdClipSubtractTicks ?? [],
                            cumulativeBeforeTicks: title.bdClipCumulativeBeforeTicks ?? [],
                            startTicks: title.bdClipInTimes)
    }

    var cutCount: Int { cuts.lazy.filter { $0 != nil }.count }
}

enum PlayItemRanges {
    /// The EP map keeps a keyframe's time at 256-tick precision (`CLPIParser`), so a keyframe exactly at
    /// `out_time` can read up to a step early. It still ends the part instead of the next one.
    static let entryPrecisionTicks: UInt64 = 256

    /// The cut of one play item, or nil when its whole clip plays: no map, a part that starts at the
    /// clip's first keyframe and runs to its end, or numbers that do not fit inside the clip.
    static func cut(entries: [CLPIEntryPoint], inTime: UInt64, outTime: UInt64, clipLength: Int64) -> PlayItemCut? {
        guard !entries.isEmpty, outTime > inTime, clipLength > 0 else { return nil }
        // The last keyframe at or before in_time. Before or at the first keyframe nothing is cut: the
        // bytes ahead of it carry the tables the demuxer opens with, and nothing presentable.
        var start: CLPIEntryPoint?
        if let i = entries.lastIndex(where: { $0.pts45k <= inTime }), i > 0 { start = entries[i] }
        let end = entries.first { $0.pts45k + entryPrecisionTicks >= outTime && $0.pts45k > (start?.pts45k ?? 0) }
        let byteStart = start.map { Int64($0.spn) * 192 } ?? 0
        var byteEnd = end.map { Int64($0.spn) * 192 }
        if let e = byteEnd, e >= clipLength { byteEnd = nil }
        guard byteStart > 0 || byteEnd != nil else { return nil }
        guard byteStart < (byteEnd ?? clipLength) else { return nil }
        return PlayItemCut(byteStart: byteStart, byteEnd: byteEnd,
                           startTicks: start?.pts45k ?? inTime,
                           endTicks: byteEnd == nil ? outTime : (end?.pts45k ?? outTime))
    }

    /// The play plan of a title. `entriesOf` gives a clip's EP map (empty when it has none),
    /// `clipLength` its size in bytes (nil when its stream file is missing). A title without `out_time`s,
    /// or with more distinct clips than a seek table reads, plays whole clips as before.
    static func plan(_ title: DiscTitle, entriesOf: (String) -> [CLPIEntryPoint],
                     clipLength: (String) -> Int64?) -> PlayItemPlan {
        guard let clips = title.bdClipIDs, let ins = title.bdClipInTimes, let outs = title.bdClipOutTimes,
              ins.count == clips.count, outs.count == clips.count, !clips.isEmpty,
              Set(clips).count <= DiscReader.maxSeekTableClips else { return .uncut(title) }
        var cuts: [PlayItemCut?] = clips.indices.map { k in
            guard let length = clipLength(clips[k]) else { return nil }
            return cut(entries: entriesOf(clips[k]), inTime: ins[k], outTime: outs[k], clipLength: length)
        }
        guard cuts.contains(where: { $0 != nil }) else { return .uncut(title) }
        // A clip split over consecutive play items (the next one starts where this one ends) is cut at
        // one byte, the next part's start keyframe. Ending this part at the keyframe after out_time
        // instead would play the GOP between the two keyframes twice.
        for k in clips.indices.dropLast() where clips[k] == clips[k + 1] && ins[k + 1] == outs[k] {
            guard let next = cuts[k + 1], next.byteStart > 0 else { continue }
            let mine = cuts[k] ?? PlayItemCut(byteStart: 0, byteEnd: nil, startTicks: ins[k], endTicks: outs[k])
            guard next.byteStart > mine.byteStart else { continue }
            cuts[k] = PlayItemCut(byteStart: mine.byteStart, byteEnd: next.byteStart,
                                  startTicks: mine.startTicks, endTicks: next.startTicks)
        }
        let starts = clips.indices.map { cuts[$0]?.startTicks ?? ins[$0] }
        let ends = clips.indices.map { cuts[$0]?.endTicks ?? outs[$0] }
        var cumulative: [UInt64] = []
        var running: UInt64 = 0
        for k in clips.indices {
            cumulative.append(running)
            if ends[k] > starts[k] { running += ends[k] - starts[k] }
        }
        let subtract = clips.indices.map { k in
            Int64(bitPattern: starts[k]) - Int64(bitPattern: starts[0]) - Int64(bitPattern: cumulative[k])
        }
        return PlayItemPlan(cuts: cuts, subtractTicks: subtract, cumulativeBeforeTicks: cumulative,
                            startTicks: starts)
    }

    /// The pieces of a clip that cover `cut`'s bytes: whole pieces inside it, the two at its edges
    /// trimmed with `trim(piece, bytesFromItsStart, length)`.
    static func slice<Piece>(_ pieces: [Piece], to cut: PlayItemCut, length: (Piece) -> Int64,
                             trim: (Piece, Int64, Int64) -> Piece) -> [Piece] {
        let total = pieces.reduce(Int64(0)) { $0 + max(0, length($1)) }
        let lower = min(cut.byteStart, total)
        let upper = min(cut.byteEnd ?? total, total)
        guard lower < upper else { return [] }
        var out: [Piece] = []
        var at: Int64 = 0
        for piece in pieces {
            let size = max(0, length(piece))
            defer { at += size }
            let from = max(lower, at)
            let to = min(upper, at + size)
            guard from < to else { continue }
            out.append(from == at && to == at + size ? piece : trim(piece, from - at, to - from))
        }
        return out
    }
}
