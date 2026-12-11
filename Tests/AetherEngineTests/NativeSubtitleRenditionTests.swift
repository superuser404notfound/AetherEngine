import Testing
import Foundation
@testable import AetherEngine

/// Same-language subtitle renditions need unique NAMEs and synonym-aware option matching.
/// Device repro (Cars, [ger forced, ger, eng]): duplicate NAME="Deutsch" made AVFoundation
/// collapse three declared renditions into two legible options (groupOpts=2), and the option
/// matcher compared the matroska tag "ger" against AVFoundation's normalized "de" with hasPrefix,
/// found nothing, and the positional fallback selected the ENGLISH option for the second German
/// track. PiP rendered English subtitles for a German selection.
@MainActor
struct NativeSubtitleRenditionTests {

    private func entry(_ lang: String?, forced: Bool = false) -> AetherEngine.NativeSubtitleTrackEntry {
        AetherEngine.NativeSubtitleTrackEntry(sourceStreamIndex: 0, language: lang, isForced: forced)
    }

    @Test("same-language renditions get unique numbered names")
    func uniqueNames() {
        let infos = AetherEngine.nativeSubtitleRenditionInfos(
            for: [entry("ger", forced: true), entry("ger"), entry("eng")])
        #expect(infos.count == 3)
        #expect(infos[0].name != infos[1].name)
        #expect(infos[1].name == "\(infos[0].name) 2")
        #expect(infos[0].isForced)
        #expect(!infos[1].isForced)
        #expect(infos[2].name != infos[0].name)
    }

    @Test("nil language falls back to a positional name")
    func nilLanguageName() {
        let infos = AetherEngine.nativeSubtitleRenditionInfos(for: [entry(nil), entry(nil)])
        #expect(infos[0].name == "Subtitle 1")
        #expect(infos[1].name == "Subtitle 2")
    }

    @Test("option index resolves matroska tags against normalized AVFoundation tags by rank")
    func optionIndexSynonyms() {
        // Options as AVFoundation exposes them after HLS normalization: [de, de, en].
        let tags: [String?] = ["de", "de", "en"]
        #expect(AetherEngine.nativeOptionIndex(forLanguage: "ger", rank: 0, optionLanguageTags: tags) == 0)
        #expect(AetherEngine.nativeOptionIndex(forLanguage: "ger", rank: 1, optionLanguageTags: tags) == 1)
        #expect(AetherEngine.nativeOptionIndex(forLanguage: "eng", rank: 0, optionLanguageTags: tags) == 2)
    }

    @Test("region subtags are ignored when matching")
    func optionIndexRegionSubtag() {
        #expect(AetherEngine.nativeOptionIndex(forLanguage: "ger", rank: 0,
                                               optionLanguageTags: ["de-DE"]) == 0)
    }

    @Test("no cross-language fallback: unmatched rank or language selects nothing")
    func noCrossLanguageFallback() {
        let tags: [String?] = ["de", "en"]
        // Rank 1 German does not exist among the options: nil, NOT the English option.
        #expect(AetherEngine.nativeOptionIndex(forLanguage: "ger", rank: 1, optionLanguageTags: tags) == nil)
        #expect(AetherEngine.nativeOptionIndex(forLanguage: "jpn", rank: 0, optionLanguageTags: tags) == nil)
        #expect(AetherEngine.nativeOptionIndex(forLanguage: nil, rank: 0, optionLanguageTags: tags) == nil)
    }

    // MARK: - AE#1050: names from the track title

    private func titled(_ lang: String?, _ title: String?, sdh: Bool = false) -> AetherEngine.NativeSubtitleTrackEntry {
        AetherEngine.NativeSubtitleTrackEntry(sourceStreamIndex: 0, language: lang, title: title, isHearingImpaired: sdh)
    }

    private func languageName(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }

    @Test("AE#1050: two same-language tracks are told apart by their titles")
    func titlesSeparateSameLanguage() {
        let infos = AetherEngine.nativeSubtitleRenditionInfos(
            for: [titled("eng", "SDH", sdh: true), titled("eng", "CC")])
        let en = languageName("eng")
        // AVFoundation appends "SDH" itself to an option with the SDH characteristic.
        #expect(infos[0].name == en)
        #expect(infos[1].name == "\(en) (CC)")
        #expect(infos[0].isHearingImpaired)
        #expect(!infos[1].isHearingImpaired)
    }

    @Test("AE#1050: a title that names the language stands alone, one that is the code is dropped")
    func titleNamingTheLanguage() {
        let en = languageName("eng")
        #expect(AetherEngine.nativeSubtitleRenditionBaseName(language: "eng", title: "\(en) SDH") == "\(en) SDH")
        #expect(AetherEngine.nativeSubtitleRenditionBaseName(language: "eng", title: "eng") == en)
        #expect(AetherEngine.nativeSubtitleRenditionBaseName(language: "eng", title: "  ") == en)
        #expect(AetherEngine.nativeSubtitleRenditionBaseName(language: nil, title: "Signs") == "Signs")
        #expect(AetherEngine.nativeSubtitleRenditionBaseName(language: nil, title: nil) == nil)
    }

    @Test("AE#1050: an SDH track drops SDH from its title, AVFoundation adds it back")
    func sdhTitleStripped() {
        let en = languageName("eng")
        #expect(AetherEngine.nativeSubtitleRenditionBaseName(language: "eng", title: "SDH", isHearingImpaired: true) == en)
        #expect(AetherEngine.nativeSubtitleRenditionBaseName(language: "eng", title: "\(en) [SDH]", isHearingImpaired: true) == en)
        #expect(AetherEngine.nativeSubtitleRenditionBaseName(language: "eng", title: "Forced SDH", isHearingImpaired: true)
                == "\(en) (Forced)")
        // Without the disposition there is no characteristic, so the title keeps its SDH.
        #expect(AetherEngine.nativeSubtitleRenditionBaseName(language: "eng", title: "SDH") == "\(en) (SDH)")
    }

    @Test("AE#1050: a quote or line break in a title cannot break the master tag")
    func titleIsSanitized() {
        let name = AetherEngine.nativeSubtitleRenditionBaseName(language: nil, title: "Say \"hi\"\nnow") ?? ""
        #expect(!name.contains("\""))
        #expect(!name.contains("\n"))
    }

    @Test("AE#1050: identical titles still get the numbered suffix")
    func identicalTitlesStayUnique() {
        let infos = AetherEngine.nativeSubtitleRenditionInfos(for: [titled("eng", "Full"), titled("eng", "Full")])
        #expect(infos[1].name == "\(infos[0].name) 2")
    }

    // MARK: - AE#1252: names as AVKit shows them

    @Test("AE#1252: a plain and an SDH track of one language are not numbered")
    func sdhPairIsNotNumbered() {
        let en = languageName("eng")
        let infos = AetherEngine.nativeSubtitleRenditionInfos(
            for: [titled("eng", "Forced"), titled("eng", nil), titled("eng", "SDH", sdh: true)])
        #expect(infos.map(\.displayName) == ["\(en) (Forced)", en, "\(en) SDH"])
        // NAMEs stay unique, or AVFoundation collapses the two options into one (macOS 27).
        #expect(Set(infos.map(\.name)).count == 3)
        #expect(infos[2].name == en + NativeSubtitleRenditionInfo.invisibleSeparator)
    }

    @Test("AE#1252: two plain tracks of one language still get a visible number")
    func plainPairKeepsNumber() {
        let en = languageName("eng")
        let infos = AetherEngine.nativeSubtitleRenditionInfos(
            for: [titled("eng", nil), titled("eng", "SDH", sdh: true), titled("eng", nil), titled("eng", "SDH", sdh: true)])
        #expect(infos.map(\.displayName) == [en, "\(en) SDH", "\(en) 2", "\(en) 2 SDH"])
        #expect(Set(infos.map(\.name)).count == 4)
    }

    @Test("AE#1252: a title that names a script or region refines LANGUAGE")
    func languageTagFromTitle() {
        func tag(_ language: String?, _ title: String?) -> String? {
            AetherEngine.nativeSubtitleRenditionLanguageTag(language: language, title: title)
        }
        #expect(tag("chi", "Chinese (Simplified)") == "zh-Hans")
        #expect(tag("zho", "繁體中文") == "zh-Hant")
        #expect(tag("chi", "粵語") == "zh-yue")
        #expect(tag("spa", "Spanish (Latin America)") == "es-419")
        #expect(tag("spa", "Castilian") == "es-ES")
        #expect(tag("por", "Brazilian") == "pt-BR")
        #expect(tag("por", "European Portuguese") == "pt-PT")
        #expect(tag("fre", "Canadian French") == "fr-CA")
        // The file's tag already says it, the title says nothing, or the language does not fit.
        #expect(tag("zh-Hant", "Simplified") == nil)
        #expect(tag("chi", "Chinese") == nil)
        #expect(tag("eng", "Canadian") == nil)
        #expect(tag(nil, "Simplified") == nil)
    }

    @Test("AE#1252: a refined LANGUAGE still maps the menu pick to its track")
    func refinedTagKeepsMapping() {
        let entries = [titled("chi", "Simplified"), titled("chi", "Traditional"), titled("chi", "粵語")]
        let infos = AetherEngine.nativeSubtitleRenditionInfos(for: entries)
        #expect(infos.map(\.masterLanguage) == ["zh-Hans", "zh-Hant", "zh-yue"])
        // The published language stays the file's own.
        #expect(infos.allSatisfy { $0.language == "chi" })
        // Option tags as AVFoundation reads the declared LANGUAGEs back (measured).
        let optionTags: [String?] = ["zh-Hans", "zh-Hant", "zh-yue"]
        for rank in 0..<3 {
            #expect(AetherEngine.nativeOptionIndex(forLanguage: "chi", rank: rank, optionLanguageTags: optionTags) == rank)
        }
    }

    @Test("AE#1252: the master writes the refined LANGUAGE and the unique NAME")
    func masterCarriesRefinedTagAndUniqueName() {
        let infos = AetherEngine.nativeSubtitleRenditionInfos(
            for: [titled("chi", "Simplified"), titled("eng", nil), titled("eng", "SDH", sdh: true)])
        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
        defer { cache.close() }
        let segments = [HLSVideoEngine.Segment(startPts: 0, endPts: 4000, startSeconds: 0, durationSeconds: 4)]
        let provider = VideoSegmentProvider(
            cache: cache, segments: segments, codecsString: "hvc1.2.4.L150.B0", supplementalCodecs: nil,
            resolution: (1920, 1080), videoRange: .sdr, frameRate: 24, hdcpLevel: nil,
            sourceBitrate: 8_000_000,
            nativeSubtitleStores: infos.map { _ in NativeSubtitleCueStore() },
            nativeSubtitleLanguages: infos.map(\.language),
            nativeSubtitleRenditionInfos: infos,
            nativeSubtitleWholeProgram: false)
        let master = HLSLocalServer.buildMasterPlaylistText(provider: provider)
        let subtitleTags = master.split(separator: "\n").filter { $0.contains("TYPE=SUBTITLES") }
        #expect(subtitleTags.count == 3)
        #expect(subtitleTags[0].contains("LANGUAGE=\"zh-Hans\""))
        #expect(subtitleTags[1].contains("LANGUAGE=\"eng\""))
        let en = languageName("eng")
        #expect(subtitleTags[1].contains("NAME=\"\(en)\""))
        #expect(subtitleTags[2].contains("NAME=\"\(en)\u{200B}\""))
        #expect(subtitleTags[2].contains("CHARACTERISTICS="))
    }

    // MARK: - Phase D: bitmap OCR renditions

    @Test("bitmap tracks become needsOCR entries; text tracks and live sessions are excluded")
    func bitmapOCREntries() {
        let tracks = [
            TrackInfo(id: 2, name: "English", codec: "subrip", language: "en", isDefault: false),
            TrackInfo(id: 3, name: "German (PGS)", codec: "pgssub", language: "de", isDefault: false, isForced: true),
            TrackInfo(id: 900_001, name: "External PGS", codec: "pgssub", language: "en", isDefault: false, isExternal: true),
        ]
        let entries = AetherEngine.bitmapOCRSubtitleEntries(from: tracks, isLive: false)
        #expect(entries.count == 2)
        #expect(entries[0].sourceStreamIndex == 3)
        #expect(entries[0].externalID == nil)
        #expect(entries[0].needsOCR)
        #expect(entries[0].isForced)
        #expect(entries[1].sourceStreamIndex == nil)
        #expect(entries[1].externalID == 900_001)
        #expect(AetherEngine.bitmapOCRSubtitleEntries(from: tracks, isLive: true).isEmpty)
    }

    @Test("combined rendition names keep text names stable and suffix same-language bitmap entries")
    func combinedRenditionNames() {
        let text = AetherEngine.NativeSubtitleTrackEntry(sourceStreamIndex: 2, language: "de")
        let bitmap = AetherEngine.NativeSubtitleTrackEntry(sourceStreamIndex: 3, language: "de", needsOCR: true)
        let infos = AetherEngine.nativeSubtitleRenditionInfos(for: [text, bitmap])
        #expect(infos[0].name != infos[1].name)
        #expect(infos[1].name.hasPrefix(infos[0].name))
    }

    // MARK: - AE#1141: a caption request names its track

    private func session(_ rows: [(lang: String?, stream: Int?, external: Int?)])
        -> (tracks: [NativeSubtitleTrack], table: [AetherEngine.NativeSubtitleTrackEntry]) {
        let tracks = rows.enumerated().map { NativeSubtitleTrack(ordinal: $0, language: $1.lang, displayName: "") }
        let table = rows.map {
            AetherEngine.NativeSubtitleTrackEntry(sourceStreamIndex: $0.stream, externalID: $0.external, language: $0.lang)
        }
        return (tracks, table)
    }

    @Test("two tracks in one language: the second option names the second track")
    func sameLanguagePairResolvesByRank() {
        // A forced English ahead of a full one, tags normalized as AVFoundation reads them back.
        let s = session([("eng", 3, nil), ("eng", 4, nil), ("ger", 5, nil)])
        let tags: [String?] = ["en", "en", "de"]
        #expect(AetherEngine.nativeSubtitleTrackID(forOptionAt: 0, optionLanguageTags: tags, tracks: s.tracks, table: s.table) == 3)
        #expect(AetherEngine.nativeSubtitleTrackID(forOptionAt: 1, optionLanguageTags: tags, tracks: s.tracks, table: s.table) == 4)
        #expect(AetherEngine.nativeSubtitleTrackID(forOptionAt: 2, optionLanguageTags: tags, tracks: s.tracks, table: s.table) == 5)
    }

    @Test("the inverse agrees with the select path when options come in another order")
    func inverseMatchesForwardMapping() {
        let s = session([("ger", 2, nil), ("eng", 3, nil), ("ger", nil, 900_001)])
        let tags: [String?] = ["en", "de-DE", "de"]
        for ordinal in s.tracks.indices {
            let rank = NativeSubtitleTrack.sameLanguageRank(of: ordinal, in: s.tracks)
            let option = AetherEngine.nativeOptionIndex(forLanguage: s.tracks[ordinal].language, rank: rank,
                                                        optionLanguageTags: tags)!
            let expected = s.table[ordinal].externalID ?? s.table[ordinal].sourceStreamIndex
            #expect(AetherEngine.nativeSubtitleTrackID(forOptionAt: option, optionLanguageTags: tags,
                                                       tracks: s.tracks, table: s.table) == expected)
        }
    }

    @Test("an external track answers with its synthetic id")
    func externalTrackID() {
        let s = session([("eng", nil, 900_002)])
        #expect(AetherEngine.nativeSubtitleTrackID(forOptionAt: 0, optionLanguageTags: ["en"],
                                                   tracks: s.tracks, table: s.table) == 900_002)
    }

    @Test("an untagged track maps by position, like its select")
    func untaggedTrackIsPositional() {
        let s = session([(nil, 7, nil), ("eng", 8, nil)])
        let tags: [String?] = [nil, "en"]
        #expect(AetherEngine.nativeSubtitleTrackID(forOptionAt: 0, optionLanguageTags: tags, tracks: s.tracks, table: s.table) == 7)
        #expect(AetherEngine.nativeSubtitleTrackID(forOptionAt: 1, optionLanguageTags: tags, tracks: s.tracks, table: s.table) == 8)
    }

    @Test("an option no track backs names no track")
    func unbackedOptionIsNil() {
        let s = session([("eng", 3, nil)])
        let tags: [String?] = ["en", "fr"]
        #expect(AetherEngine.nativeSubtitleTrackID(forOptionAt: 1, optionLanguageTags: tags, tracks: s.tracks, table: s.table) == nil)
        #expect(AetherEngine.nativeSubtitleTrackID(forOptionAt: 0, optionLanguageTags: tags, tracks: [], table: []) == nil)
    }
}
