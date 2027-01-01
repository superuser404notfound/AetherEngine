import Foundation

// MARK: - Public disc title / chapter model (#67)

/// A selectable title on a disc image (a Blu-ray playlist, or a DVD-Video title). Mirrors the
/// `TrackInfo` conventions so a host renders it the same way as an audio/subtitle track.
public struct TitleInfo: Identifiable, Sendable, Equatable {
    /// 0-based ordinal across the disc's titles, sorted longest first (id 0 is the main feature).
    /// This is the selection key passed to `selectTitle(id:)`.
    public let id: Int
    /// A display label the host may re-label, e.g. "Title 1".
    public let name: String
    public let durationSeconds: Double
    public let chapterCount: Int
    /// Blu-ray: the playlist file this title is, as the disc lists it ("00800.mpls"). Unlike `id`, it
    /// names something on the disc, so a host can store it, recognize the title at a later open, and
    /// pass it back as `load(..., discPlaylist:)`, `selectTitle(playlist:)` or
    /// `DiscDirectoryReader.preferredPlaylist`. Nil for a DVD title.
    public let playlist: String?
    /// DVD: the title set (the `NN` of `VTS_NN_*`) whose VOBs this title plays. Nil for a Blu-ray title.
    public let titleSet: Int?
    /// Blu-ray: the playlist's PlayItems in play order, as the playlist declares them (AE#1172). A
    /// "play all" playlist lists the other titles' clips in a row, and two playlists with the same
    /// clip ids and times are the same title. Empty for a DVD title.
    public let clips: [DiscClipInfo]
    /// Blu-ray: the streams the PlayItems' STN tables declare, merged by PID (AE#1172).
    /// Read from the playlist alone, so it is there for every title without opening a clip. Empty for
    /// a DVD title, and when the playlist declares none.
    public let streams: [DiscStreamInfo]

    public init(id: Int, name: String, durationSeconds: Double, chapterCount: Int,
                playlist: String? = nil, titleSet: Int? = nil,
                clips: [DiscClipInfo] = [], streams: [DiscStreamInfo] = []) {
        self.id = id
        self.name = name
        self.durationSeconds = durationSeconds
        self.chapterCount = chapterCount
        self.playlist = playlist
        self.titleSet = titleSet
        self.clips = clips
        self.streams = streams
    }
}

/// One PlayItem of a Blu-ray playlist: which clip it plays and which part of it (AE#1172).
///
/// The times are the playlist's own numbers, on the clip's clock, in 45 kHz ticks. They are exact, so
/// two playlists play the same part of a clip when `clipID`, `inTicks` and `outTicks` match. Compare
/// those, not whole values: the first item's `connectionCondition` is arbitrary. Playback cuts each part at the
/// clip's keyframes (AE#1169), so what plays can start and end a few frames inside these times.
public struct DiscClipInfo: Sendable, Equatable {
    /// The clip's five-digit name, "00001" for `BDMV/STREAM/00001.m2ts`.
    public let clipID: String
    /// `IN_time`: where the PlayItem starts on the clip's clock, 45 kHz ticks.
    public let inTicks: UInt64
    /// `OUT_time`: where it stops, 45 kHz ticks.
    public let outTicks: UInt64
    /// `ref_to_STC_id`: which run of one continuous clock in the clip the times are on. A clip whose
    /// clock restarts holds the same times twice.
    public let stcID: Int
    /// `connection_condition`: how this PlayItem joins the one before it. 1 is a plain cut, 5 and 6
    /// are seamless (5 with a clean break in the stream, 6 continuing it). Meaningless on the first.
    public let connectionCondition: Int

    public init(clipID: String, inTicks: UInt64, outTicks: UInt64, stcID: Int, connectionCondition: Int) {
        self.clipID = clipID
        self.inTicks = inTicks
        self.outTicks = outTicks
        self.stcID = stcID
        self.connectionCondition = connectionCondition
    }

    /// The part's length in seconds, `OUT_time` minus `IN_time`.
    public var durationSeconds: Double {
        outTicks >= inTicks ? Double(outTicks - inTicks) / discTickRate : 0
    }
}

/// One stream a Blu-ray playlist declares in its STN table (AE#1172).
public struct DiscStreamInfo: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case video
        case audio
        /// A subtitle: PG (bitmap) or a text subtitle, coding types 0x90 and 0x92.
        case subtitle
        /// IG, the disc's interactive menus. Not a track the engine plays.
        case interactiveGraphics
    }

    public let kind: Kind
    /// The elementary stream's PID in the clip's transport stream, 0x1011 for the usual main video.
    public let pid: Int
    /// The STN `stream_coding_type`, 0x1B for H.264 or 0x86 for DTS-HD MA (BD-ROM 3.0, 5.4.4.3.2).
    public let codingType: Int
    /// The libavcodec codec name ("hevc", "truehd", "hdmv_pgs_subtitle"), nil for a coding type with no
    /// libavcodec codec (IG, MVC). `TrackInfo.codec` names the decoder instead, which reads "pgssub" for
    /// PGS and "dca" for DTS. DTS, DTS-HD HR and DTS-HD MA all read "dts" here; `codingType` tells them apart.
    public let codec: String?
    /// The ISO 639-2 code the table declares, nil for video and for an unset or "und" code.
    public let language: String?

    public init(kind: Kind, pid: Int, codingType: Int, codec: String?, language: String?) {
        self.kind = kind
        self.pid = pid
        self.codingType = codingType
        self.codec = codec
        self.language = language
    }
}

/// What a Blu-ray's title list leaves out of `BDMV/PLAYLIST`, and why (AE#1255).
///
/// Every `.mpls` in the directory is either a title in `discTitles` or an entry in `excluded`. A host
/// that stores a disc's titles can then tell a playlist the engine dropped by rule from one it never
/// read, and `isComplete` says whether the scan reached every entry.
public struct DiscPlaylistInventory: Sendable, Equatable {
    /// Playlists that are not titles, sorted by file name. After a scan stop, at most 4,000 of them.
    public let excluded: [ExcludedDiscPlaylist]
    /// Why the scan ended before the last entry, nil when it looked at all of them.
    public let scanStop: ScanStop?

    /// The scan looked at every playlist, so a playlist missing from `discTitles` is missing by rule.
    public var isComplete: Bool { scanStop == nil }

    public enum ScanStop: String, Sendable, Equatable {
        /// More than 4,000 `.mpls` entries.
        case fileLimit
        /// More than 32 MB of playlist data in total.
        case byteLimit
        /// More than 500,000 PlayItems across the playlists kept.
        case playItemLimit
        /// 16 unreadable playlists in a row, which means the source went away.
        case unreadableRun
        /// The PLAYLIST directory itself could be read only in part, so playlists may be missing from
        /// it without a name.
        case directoryIncomplete
        /// A disc folder opened with `preferredPlaylist` reads that one playlist and no other.
        case preferredPlaylistOnly
    }

    public init(excluded: [ExcludedDiscPlaylist], scanStop: ScanStop?) {
        self.excluded = excluded
        self.scanStop = scanStop
    }
}

/// One playlist the title list leaves out (AE#1255).
public struct ExcludedDiscPlaylist: Sendable, Equatable {
    /// The file name as the disc lists it ("00802.mpls").
    public let playlist: String
    public let reason: Reason

    public enum Reason: String, Sendable, Equatable {
        /// Parsed, but shorter than 10 s (menus, warnings, logos).
        case tooShort
        /// Parsed, but one clip repeated over and over makes up most of its PlayItems. Anti-rip discs pad
        /// their playlists with these.
        case repeatedClipDecoy
        /// Its bytes could not be read in full, or it has none.
        case unreadable
        /// Read in full, but not a valid `.mpls`.
        case unparsable
        /// It declares more than 8 MB, far beyond any real playlist, so it is not read.
        case tooLarge
        /// The scan stopped before it kept this one (see `DiscPlaylistInventory.scanStop`). Usually it
        /// was never read. The one playlist that crossed the PlayItem bound was read, and is dropped too.
        case notScanned
    }

    public init(playlist: String, reason: Reason) {
        self.playlist = playlist
        self.reason = reason
    }
}

/// A chapter of the loaded source. Two publishers use this shape and their time axes differ:
/// `discChapters` are title-relative (0-based, offset from the selected title's start) and are seeked
/// through `selectChapter(id:)`, which adds the backend's content-start base. `mediaChapters` are
/// container (Matroska/MP4) chapters whose `startSeconds` are already content timestamps on the
/// `seek(to:)` axis, so a host passes them straight to `seek(to:)`; `selectChapter(id:)` resolves
/// against `discChapters` only and no-ops for them.
public struct ChapterInfo: Identifiable, Sendable, Equatable {
    public let id: Int
    public let name: String
    public let startSeconds: Double
    public let durationSeconds: Double

    public init(id: Int, name: String, startSeconds: Double, durationSeconds: Double) {
        self.id = id
        self.name = name
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
    }
}

// MARK: - Internal disc-layer model

/// Disc-layer title: keeps the binary/extent resolution detail the public `TitleInfo` hides.
/// Durations are in the 45 kHz tick base (Blu-ray MPLS native; DVD PGC time is converted to it).
struct DiscTitle: Sendable, Equatable {
    let id: Int
    let durationTicks: UInt64
    let chapters: [DiscChapter]
    /// Blu-ray: the m2ts clip basenames to concatenate for this title (exactly one of the resolution keys is set).
    let bdClipIDs: [String]?
    /// Blu-ray: per-clip amount to SUBTRACT from a raw source timestamp, 45 kHz ticks, parallel to `bdClipIDs`.
    /// Each m2ts clip carries its own STC, so a multi-clip title's concatenated source jumps at every clip
    /// boundary. Subtracting this per-clip offset folds every clip onto one contiguous presentation timeline
    /// that continues from clip 0 (whose offset is always 0, so the plan/anchor/seeks stay untouched). See
    /// `Demuxer.readPacket` normalization and AE#105.
    let bdClipSubtractTicks: [Int64]?
    /// Blu-ray: per-clip presentation offset (sum of earlier clips' OUT-IN durations), 45 kHz ticks,
    /// parallel to `bdClipIDs`. Small and wrap-free, so the demuxer folds each clip using its observed raw
    /// STC base plus this, instead of the wrap-prone `inTime` in `bdClipSubtractTicks`. See AE#105.
    let bdClipCumulativeBeforeTicks: [UInt64]?
    /// DVD: the title-set number whose VOBs back this title.
    let dvdVTSN: Int?
    /// DVD: the title number within its VTS.
    let dvdTitleNumber: Int?
    /// ISO 639 language codes the disc's own navigation data declares for this title's elementary
    /// streams, keyed by the `AVStream.id` FFmpeg gives them: the MPEG-TS PID on Blu-ray (from the
    /// MPLS STN table) and the MPEG-PS stream / substream id on DVD (from the VTS IFO attribute
    /// tables). Neither disc format puts the language in the stream itself, so a demuxed title reports
    /// every track as undetermined without this; `Demuxer.trackInfo` backfills from it. Empty when the
    /// disc declares none (#527).
    let streamLanguages: [Int: String]
    /// DVD: every subpicture substream id (`0x20` + number) the VTS IFO declares for this title,
    /// language or not, ascending. `Demuxer` creates these streams before the probe, so a subtitle
    /// whose first packet comes late is a track from the start rather than whenever the probe
    /// happens to reach it (#651). Empty when the IFO declares none, nil when it is unreadable: only a
    /// title whose IFO was read gets the short probe, since only then is nothing left to discover.
    let dvdSubpictureStreamIDs: [Int]?
    /// Blu-ray: each play item's `in_time` (45 kHz, on its clip's own clock), parallel to `bdClipIDs`.
    /// A seek by the clips' EP maps turns title time back into clip time with it (`DiscSeekTable`).
    let bdClipInTimes: [UInt64]?
    /// Blu-ray: each play item's `out_time` (45 kHz, on its clip's own clock), parallel to `bdClipIDs`.
    /// With `bdClipInTimes` it limits the bytes a play item plays to its part of the clip (AE#1169).
    let bdClipOutTimes: [UInt64]?
    /// Blu-ray: each play item's `ref_to_STC_id`, parallel to `bdClipIDs` (AE#1169).
    let bdClipSTCIDs: [Int]?
    /// Blu-ray: the `.mpls` file name this title came from, as the disc lists it (#1034).
    let bdPlaylist: String?
    /// Blu-ray: each play item's `connection_condition`, parallel to `bdClipIDs` (AE#1172).
    let bdConnectionConditions: [Int]?
    /// Blu-ray: the first play item's STN table (AE#1172).
    let bdStreams: [MPLSStream]

    init(id: Int, durationTicks: UInt64, chapters: [DiscChapter] = [],
         bdClipIDs: [String]? = nil, bdClipSubtractTicks: [Int64]? = nil,
         bdClipCumulativeBeforeTicks: [UInt64]? = nil,
         dvdVTSN: Int? = nil, dvdTitleNumber: Int? = nil,
         streamLanguages: [Int: String] = [:],
         dvdSubpictureStreamIDs: [Int]? = nil,
         bdClipInTimes: [UInt64]? = nil,
         bdClipOutTimes: [UInt64]? = nil,
         bdClipSTCIDs: [Int]? = nil,
         bdPlaylist: String? = nil,
         bdConnectionConditions: [Int]? = nil,
         bdStreams: [MPLSStream] = []) {
        self.id = id
        self.durationTicks = durationTicks
        self.chapters = chapters
        self.bdClipIDs = bdClipIDs
        self.bdClipSubtractTicks = bdClipSubtractTicks
        self.bdClipCumulativeBeforeTicks = bdClipCumulativeBeforeTicks
        self.dvdVTSN = dvdVTSN
        self.dvdTitleNumber = dvdTitleNumber
        self.streamLanguages = streamLanguages
        self.dvdSubpictureStreamIDs = dvdSubpictureStreamIDs
        self.bdClipInTimes = bdClipInTimes
        self.bdClipOutTimes = bdClipOutTimes
        self.bdClipSTCIDs = bdClipSTCIDs
        self.bdPlaylist = bdPlaylist
        self.bdConnectionConditions = bdConnectionConditions
        self.bdStreams = bdStreams
    }
}

extension DiscTitle {
    /// The same title with another duration and chapter list: a Blu-ray title whose play items are cut
    /// to keyframes plays a little less than its playlist says (AE#1169).
    func retimed(durationTicks: UInt64, chapters: [DiscChapter]) -> DiscTitle {
        DiscTitle(id: id, durationTicks: durationTicks, chapters: chapters, bdClipIDs: bdClipIDs,
                  bdClipSubtractTicks: bdClipSubtractTicks, bdClipCumulativeBeforeTicks: bdClipCumulativeBeforeTicks,
                  dvdVTSN: dvdVTSN, dvdTitleNumber: dvdTitleNumber, streamLanguages: streamLanguages,
                  dvdSubpictureStreamIDs: dvdSubpictureStreamIDs, bdClipInTimes: bdClipInTimes,
                  bdClipOutTimes: bdClipOutTimes, bdClipSTCIDs: bdClipSTCIDs, bdPlaylist: bdPlaylist,
                  bdConnectionConditions: bdConnectionConditions, bdStreams: bdStreams)
    }
}

/// One clip's span inside a `ConcatIOReader` stream, plus how far to pull its timestamps back so the clip
/// continues contiguously from the previous one. Built once at disc recognition for the SELECTED title and
/// applied per packet by `Demuxer` (attributing packets to clips by their byte position). Empty / all-zero
/// for single-clip titles and non-disc sources, where it is a no-op. See AE#105.
struct ClipSpan: Sendable, Equatable {
    /// Byte offset in the concatenated stream where this clip's bytes begin.
    let concatByteStart: Int64
    /// MPLS presentation offset of this clip's start (seconds, title-relative): a sum of earlier clips'
    /// durations, so small and wrap-free. Combined with the OBSERVED raw STC base of clip 0 and clip k at
    /// read time, it yields the fold offset without trusting the wrap-prone `inTime` fields (AE#105).
    let cumulativeBeforeSec: Double
    /// Old MPLS-predicted fold offset (`inTime[k] - inTime[0] - cumulativeBefore[k]`). `inTime` is a 32-bit
    /// 45 kHz field that wraps at ~95443 s, so this is wrong when a clip's STC base crosses the wrap point.
    /// Kept only as the keyframe-index hint (`normalizedTimestamp`) and as a fallback used before the
    /// observed raw base of a clip has been read.
    let predictedShiftSec: Double
}

extension ClipSpan {
    /// Index of the clip span containing byte position `pos` (the last span whose `concatByteStart` <= pos).
    /// `pos < 0` (a packet / index entry that reported no byte position) returns `fallback` clamped into
    /// range, since reads are sequential and the clip only advances. Empty list returns `fallback`.
    static func index(forPos pos: Int64, in spans: [ClipSpan], fallback: Int) -> Int {
        guard !spans.isEmpty else { return fallback }
        if pos < 0 { return min(max(fallback, 0), spans.count - 1) }
        var lo = 0
        var hi = spans.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if spans[mid].concatByteStart <= pos { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo - 1)
    }
}

/// AE#105 fold arithmetic, isolated for testing. A later clip's fold offset pulls its OBSERVED raw STC base
/// back so its content continues right after all earlier clips' presentation duration, anchored to clip 0's
/// observed base. Using the observed (already 33-bit-unwrapped by the demuxer) base instead of the MPLS
/// `inTime` field is what makes it correct when a clip's STC base crosses the 32-bit `inTime` wrap (~95443s).
/// A DVD title's time map: the byte, in the concatenated title VOBs, of the VOBU playing at every
/// `unitSec` of title time. Entry i is at (i + 1) x `unitSec`; the first unit seeks to the title start.
struct DVDTimeMap: Sendable, Equatable {
    let unitSec: Double
    let titleStartByte: Int64
    let byteOffsets: [Int64]

    /// The byte of the VOBU at or before `t` seconds of title time.
    func byteOffset(forTitleSeconds t: Double) -> Int64 {
        // An infinite or absurd seek target would trap the Int conversion.
        guard !t.isNaN, unitSec > 0, !byteOffsets.isEmpty else { return titleStartByte }
        let i = Int(min(max(0, t) / unitSec, 1e15).rounded(.down)) - 1
        guard i >= 0 else { return titleStartByte }
        return byteOffsets[min(i, byteOffsets.count - 1)]
    }
}

enum ClipFold {
    static func offsetSeconds(observedBaseSec: Double, base0Sec: Double, cumulativeBeforeSec: Double) -> Double {
        observedBaseSec - base0Sec - cumulativeBeforeSec
    }
}

/// A fixed-width ISO 639 code read out of disc navigation data, as lowercase ASCII letters. Blu-ray
/// STN tables carry three-byte 639-2 codes and DVD attribute tables two-byte 639-1 ones;
/// `AetherEngine.languageMatches` already treats the two as equivalent, so neither is widened here.
/// Returns nil for padding, an unset field, or the explicit "undetermined" code, none of which say
/// more than the `und` the container already reports (#527).
enum DiscLanguageCode {
    static func parse(_ data: [UInt8], at index: Int, length: Int) -> String? {
        guard index >= 0, length > 0, index + length <= data.count else { return nil }
        var code = ""
        for byte in data[index..<(index + length)] {
            let lower = byte | 0x20
            guard lower >= UInt8(ascii: "a"), lower <= UInt8(ascii: "z") else { return nil }
            code.append(Character(UnicodeScalar(lower)))
        }
        return code == "und" ? nil : code
    }
}

struct DiscChapter: Sendable, Equatable {
    let id: Int
    /// 45 kHz ticks, relative to the title's start.
    let startTicks: UInt64
}

/// What `DiscReader.wrap` returns: the synthetic reader for the SELECTED title, the demuxer format
/// hint, and the full title list so the engine can publish the others for `selectTitle(id:)`.
struct DiscInfo: Sendable {
    let reader: IOReader
    let formatHint: String
    let titles: [DiscTitle]
    let selectedTitleIndex: Int
    /// Per-clip presentation-offset spans for the SELECTED multi-clip Blu-ray title, sorted by
    /// `concatByteStart`. Empty for single-clip / DVD / non-disc sources (Demuxer normalization no-ops).
    let clipTimeline: [ClipSpan]
    /// The selected Blu-ray title's seek table from its clips' EP maps; nil for DVD, or when a clip has
    /// no readable CLPI (seeks then search by timestamp).
    let seekTable: DiscSeekTable?
    /// The selected DVD title's time map (VTS_TMAPT); nil for Blu-ray and for a disc without one.
    let dvdTimeMap: DVDTimeMap?
    /// Blu-ray: the playlists that are not titles, and why (AE#1255). Nil for a DVD.
    let playlistInventory: DiscPlaylistInventory?

    init(reader: IOReader, formatHint: String, titles: [DiscTitle], selectedTitleIndex: Int,
         clipTimeline: [ClipSpan] = [], seekTable: DiscSeekTable? = nil, dvdTimeMap: DVDTimeMap? = nil,
         playlistInventory: DiscPlaylistInventory? = nil) {
        self.playlistInventory = playlistInventory
        self.seekTable = seekTable
        self.dvdTimeMap = dvdTimeMap
        self.reader = reader
        self.formatHint = formatHint
        self.titles = titles
        self.selectedTitleIndex = selectedTitleIndex
        self.clipTimeline = clipTimeline
    }

    var selectedTitle: DiscTitle? {
        titles.indices.contains(selectedTitleIndex) ? titles[selectedTitleIndex] : nil
    }
}

// MARK: - Mapping to the public model

/// 45 kHz is the Blu-ray MPLS / DVD time base used across the disc layer.
let discTickRate: Double = 45000.0

extension DiscTitle {
    func titleInfo() -> TitleInfo {
        TitleInfo(
            id: id,
            name: "Title \(id + 1)",
            durationSeconds: Double(durationTicks) / discTickRate,
            chapterCount: chapters.count,
            playlist: bdPlaylist,
            titleSet: dvdVTSN,
            clips: clipInfos(),
            streams: bdStreams.map(\.streamInfo)
        )
    }

    /// The play items as the playlist declares them. Empty when any parallel list is missing or
    /// short, so no field is ever a stand-in value.
    private func clipInfos() -> [DiscClipInfo] {
        guard let ids = bdClipIDs, let ins = bdClipInTimes, let outs = bdClipOutTimes,
              let stcs = bdClipSTCIDs, let conditions = bdConnectionConditions,
              [ins.count, outs.count, stcs.count, conditions.count].allSatisfy({ $0 == ids.count })
        else { return [] }
        return ids.indices.map { k in
            DiscClipInfo(clipID: ids[k], inTicks: ins[k], outTicks: outs[k],
                         stcID: stcs[k], connectionCondition: conditions[k])
        }
    }
}

extension MPLSStream {
    var streamInfo: DiscStreamInfo {
        let publicKind: DiscStreamInfo.Kind
        switch kind {
        case .video: publicKind = .video
        case .audio: publicKind = .audio
        case .presentationGraphics: publicKind = .subtitle
        case .interactiveGraphics: publicKind = .interactiveGraphics
        }
        return DiscStreamInfo(kind: publicKind, pid: pid, codingType: codingType,
                              codec: Self.codecName(codingType: codingType), language: language)
    }

    /// The libavcodec codec name FFmpeg's MPEG-TS demuxer gives a Blu-ray stream of this coding type.
    /// `TrackInfo.codec` of the same stream can differ, see `DiscStreamInfo.codec`.
    static func codecName(codingType: Int) -> String? {
        switch codingType {
        // FFmpeg's MPEG-TS demuxer opens stream type 0x01 as MPEG-2 video too.
        case 0x01, 0x02: return "mpeg2video"
        case 0x1B: return "h264"
        case 0x24: return "hevc"
        case 0xEA: return "vc1"
        case 0x03, 0x04: return "mp3"
        case 0x80: return "pcm_bluray"
        case 0x81: return "ac3"
        case 0x82, 0x85, 0x86, 0xA2: return "dts"
        case 0x83: return "truehd"
        case 0x84, 0xA1: return "eac3"
        case 0x90: return "hdmv_pgs_subtitle"
        case 0x92: return "hdmv_text_subtitle"
        default: return nil
        }
    }
}

extension Array where Element == DiscTitle {
    /// Chapters of the selected title mapped to the public model, with each chapter's duration
    /// computed from the next chapter's start (the last runs to the title end).
    func chapterInfos(selectedIndex: Int) -> [ChapterInfo] {
        guard indices.contains(selectedIndex) else { return [] }
        let title = self[selectedIndex]
        let titleEnd = Double(title.durationTicks) / discTickRate
        return title.chapters.enumerated().map { i, ch in
            let start = Double(ch.startTicks) / discTickRate
            let end = i + 1 < title.chapters.count
                ? Double(title.chapters[i + 1].startTicks) / discTickRate
                : titleEnd
            return ChapterInfo(id: ch.id, name: "Chapter \(ch.id + 1)",
                               startSeconds: start, durationSeconds: Swift.max(0, end - start))
        }
    }
}
