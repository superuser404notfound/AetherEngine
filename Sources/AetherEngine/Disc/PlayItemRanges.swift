import Foundation

/// The bytes of a clip one PlayItem plays, and where that part sits on the clip's own clock (AE#1169).
///
/// A PlayItem plays its clip from `in_time` to `out_time`, and a TV disc puts several episodes in one
/// `.m2ts` with one playlist each. The clip's EP map turns the two times into bytes. The bytes can only
/// be cut where a keyframe starts, so the part is rounded inward: it starts at the first keyframe at or
/// after `in_time` and ends where the last keyframe at or before `out_time` starts. A title therefore
/// shows no frame of its neighbour, and may lose up to one GOP (group of pictures, usually under a
/// second) at either end when the time is not on a keyframe. The exceptions are a part shorter than one
/// GOP and an `in_time` inside a clip's last GOP, which round outward so the part plays at all.
struct PlayItemCut: Sendable, Equatable {
    /// First byte of the part in the clip file, a multiple of 192 (one source packet).
    let byteStart: Int64
    /// End of the part in the clip file (exclusive); nil plays to the end of the clip. Equal to
    /// `byteStart` when the part plays nothing (a split whose first half holds no keyframe).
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
    /// parts as played, keyframe to keyframe, so the parts follow each other without overlap.
    let subtractTicks: [Int64]
    let cumulativeBeforeTicks: [UInt64]
    /// Each play item's first presented time on its clip's clock, what the seek table maps title time
    /// from. nil when the playlist carried no `in_time`s.
    let startTicks: [UInt64]?
    /// What the parts play in total, 45 kHz. nil when nothing is cut (the playlist's duration stands).
    let playedTicks: UInt64?

    /// The title as the playlist gives it, with no cut.
    static func uncut(_ title: DiscTitle) -> PlayItemPlan {
        let count = title.bdClipIDs?.count ?? 0
        return PlayItemPlan(cuts: Array(repeating: nil, count: count),
                            subtractTicks: title.bdClipSubtractTicks ?? [],
                            cumulativeBeforeTicks: title.bdClipCumulativeBeforeTicks ?? [],
                            startTicks: title.bdClipInTimes, playedTicks: nil)
    }

    var cutCount: Int { cuts.lazy.filter { $0 != nil }.count }

    /// `title` with the duration and chapter starts of the parts as played. A chapter keeps its place in
    /// the content: one on a play item's clip is moved by however much of the item before it was cut.
    /// Unchanged when nothing is cut.
    func retimed(_ title: DiscTitle) -> DiscTitle {
        guard let playedTicks, let starts = startTicks, let ins = title.bdClipInTimes,
              let mplsBefore = title.bdClipCumulativeBeforeTicks,
              ins.count == starts.count, mplsBefore.count == starts.count,
              cumulativeBeforeTicks.count == starts.count else { return title }
        var seen = Set<UInt64>()
        let chapters = title.chapters.map { chapter -> UInt64 in
            let r = mplsBefore.lastIndex { $0 <= chapter.startTicks } ?? 0
            let onClip = ins[r] + (chapter.startTicks - min(chapter.startTicks, mplsBefore[r]))
            let partEnd = r + 1 < cumulativeBeforeTicks.count ? cumulativeBeforeTicks[r + 1] : playedTicks
            // A mark in a GOP the cut dropped stays at its own part's end, not inside the next part. One
            // within the map's precision of the part's start is on it (a mark at in_time on a keyframe).
            var intoPart = min(onClip > starts[r] ? onClip - starts[r] : 0, partEnd - cumulativeBeforeTicks[r])
            if intoPart < PlayItemRanges.entryPrecisionTicks { intoPart = 0 }
            return min(cumulativeBeforeTicks[r] + intoPart, playedTicks)
        }
        .sorted()
        .filter { $0 < playedTicks && seen.insert($0).inserted }
        .enumerated()
        .map { DiscChapter(id: $0.offset, startTicks: $0.element) }
        return title.retimed(durationTicks: playedTicks, chapters: chapters)
    }
}

enum PlayItemRanges {
    /// The EP map keeps a keyframe's time at 256-tick precision (`CLPIParser`), so a keyframe exactly at
    /// `in_time` or `out_time` can read up to a step early. It still counts as on that time.
    static let entryPrecisionTicks: UInt64 = 256

    /// The cut of one play item over the keyframes of its STC sequence (ascending by time), or nil when
    /// its whole clip plays: no map, a part that already starts at the clip's first keyframe and runs to
    /// its end, or numbers that do not fit inside the clip. On a clip with several STC sequences a part
    /// never reaches past its own: where no keyframe bounds it, the sequence's first or end packet does.
    static func cut(_ sequence: STCKeyframes, inTime: UInt64, outTime: UInt64, clipLength: Int64) -> PlayItemCut? {
        let entries = sequence.entries
        guard !entries.isEmpty, outTime > inTime, clipLength > 0 else { return nil }
        let p = entryPrecisionTicks
        // The first keyframe at or after in_time. An in_time inside the last GOP has none after it and
        // starts at that GOP's keyframe. At the first keyframe nothing is cut: the bytes ahead of it carry
        // the tables the demuxer opens with, and nothing presentable.
        let s = entries.firstIndex { $0.pts45k + p > inTime } ?? entries.count - 1
        let start: CLPIEntryPoint? = s > 0 ? entries[s] : nil
        // The last keyframe at or before out_time, after the start. A part shorter than one GOP has none
        // and ends at the keyframe after out_time instead, the one place it rounds outward, so it plays.
        var end: CLPIEntryPoint?
        if let e = entries.firstIndex(where: { $0.pts45k + p > outTime }) {
            let pick = entries[e].pts45k <= outTime ? e : e - 1
            if pick > s { end = entries[pick] } else if e > s { end = entries[e] }
        }
        let byteStart = start.map { Int64($0.spn) * 192 } ?? Int64(sequence.firstPacket) * 192
        var byteEnd = end.map { Int64($0.spn) * 192 } ?? sequence.endPacket.map { Int64($0) * 192 }
        if let e = byteEnd, e >= clipLength { byteEnd = nil }
        guard byteStart > 0 || byteEnd != nil else { return nil }
        guard byteStart < (byteEnd ?? clipLength) else { return nil }
        return PlayItemCut(byteStart: byteStart, byteEnd: byteEnd,
                           startTicks: start?.pts45k ?? inTime,
                           endTicks: end?.pts45k ?? outTime)
    }

    /// The cut over a clip with one STC sequence.
    static func cut(entries: [CLPIEntryPoint], inTime: UInt64, outTime: UInt64, clipLength: Int64) -> PlayItemCut? {
        cut(STCKeyframes(entries: entries, firstPacket: 0, endPacket: nil),
            inTime: inTime, outTime: outTime, clipLength: clipLength)
    }

    /// The play plan of a title. `entriesOf` gives the keyframes of a clip's STC sequence (empty when it
    /// has none), `clipLength` the clip's size in bytes (nil when its stream file is missing). A title
    /// without `out_time`s, or with more distinct clips than a seek table reads, plays whole clips.
    static func plan(_ title: DiscTitle, entriesOf: (String, Int?) -> STCKeyframes,
                     clipLength: (String) -> Int64?) -> PlayItemPlan {
        guard let clips = title.bdClipIDs, let ins = title.bdClipInTimes, let outs = title.bdClipOutTimes,
              ins.count == clips.count, outs.count == clips.count, !clips.isEmpty,
              Set(clips).count <= DiscReader.maxSeekTableClips else { return .uncut(title) }
        let stcs = title.bdClipSTCIDs.flatMap { $0.count == clips.count ? $0 : nil }
        var cuts: [PlayItemCut?] = clips.indices.map { k in
            guard let length = clipLength(clips[k]) else { return nil }
            return cut(entriesOf(clips[k], stcs?[k]), inTime: ins[k], outTime: outs[k], clipLength: length)
        }
        // A clip split over consecutive play items (the next one starts where this one ends, on the same
        // clock) is cut at one byte, the next part's start. Rounding both inward would drop the GOP
        // between them, rounding outward would play it twice.
        for k in clips.indices.dropLast()
        where clips[k] == clips[k + 1] && ins[k + 1] == outs[k] && stcs?[k] == stcs?[k + 1] {
            // Without the clip's map there is no keyframe to share the seam at; both parts play as listed.
            guard clipLength(clips[k]) != nil, !entriesOf(clips[k + 1], stcs?[k + 1]).entries.isEmpty else { continue }
            let nextByte = cuts[k + 1]?.byteStart ?? 0
            let nextTicks = cuts[k + 1]?.startTicks ?? ins[k + 1]
            let mine = cuts[k] ?? PlayItemCut(byteStart: 0, byteEnd: nil, startTicks: ins[k], endTicks: outs[k])
            if nextByte > mine.byteStart {
                cuts[k] = PlayItemCut(byteStart: mine.byteStart, byteEnd: nextByte,
                                      startTicks: mine.startTicks, endTicks: max(nextTicks, mine.startTicks))
            } else {
                // The next part starts at or before this one: this one plays nothing of its own.
                cuts[k] = PlayItemCut(byteStart: mine.byteStart, byteEnd: mine.byteStart,
                                      startTicks: mine.startTicks, endTicks: mine.startTicks)
            }
        }
        guard cuts.contains(where: { $0 != nil }) else { return .uncut(title) }
        let starts = clips.indices.map { cuts[$0]?.startTicks ?? ins[$0] }
        let ends = clips.indices.map { cuts[$0]?.endTicks ?? outs[$0] }
        var cumulative: [UInt64] = []
        var running: UInt64 = 0
        for k in clips.indices {
            cumulative.append(running)
            if ends[k] > starts[k] { running += ends[k] - starts[k] }
        }
        return PlayItemPlan(cuts: cuts,
                            subtractTicks: BDTitleSelector.foldSubtractTicks(starts: starts, cumulativeBefore: cumulative),
                            cumulativeBeforeTicks: cumulative, startTicks: starts, playedTicks: running)
    }

    /// The pieces of a clip that cover `cut`'s bytes: whole pieces inside it, the two at its edges
    /// trimmed with `trim(piece, bytesFromItsStart, length)`. Empty for a part that plays nothing.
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
