import Testing
import Foundation
import AetherLibavcodec
import AetherLibavformat
@testable import AetherEngine

/// AE#1301: an audio stream libavformat could not name reached the track list as "Track 1 (none)".
/// The fixture is a Matroska file with two audio tracks, and its second one is flagged default, so
/// `av_find_best_stream` would also have made the unplayable one the active track.
@Suite("Unidentified audio streams (AE#1301)")
struct Issue1301UnidentifiedAudioTests {

    @Test("an audio stream with no codec id is unidentified, everything else is not", .timeLimit(.minutes(3)))
    func predicate() {
        #expect(Demuxer.isUnidentifiedAudio(codecID: AV_CODEC_ID_NONE, codecType: AVMEDIA_TYPE_AUDIO))
        #expect(!Demuxer.isUnidentifiedAudio(codecID: AV_CODEC_ID_AAC, codecType: AVMEDIA_TYPE_AUDIO))
        // The side reader opens subtitles without a probe, so NONE there means "not resolved yet".
        #expect(!Demuxer.isUnidentifiedAudio(codecID: AV_CODEC_ID_NONE, codecType: AVMEDIA_TYPE_SUBTITLE))
    }

    @Test("the unidentified track stays out of the list and is never picked", .timeLimit(.minutes(3)))
    func trackListAndPick() throws {
        let demuxer = Demuxer()
        try demuxer.open(reader: ProbeReachReader(data: UnidentifiedAudioFixture.data()), formatHint: "matroska")
        defer { demuxer.close() }

        // The premise: the second stream really is an unnamed audio stream with parameters.
        let unnamed = try #require(demuxer.stream(at: 1)?.pointee.codecpar)
        #expect(unnamed.pointee.codec_type == AVMEDIA_TYPE_AUDIO)
        #expect(unnamed.pointee.codec_id == AV_CODEC_ID_NONE)
        #expect(unnamed.pointee.sample_rate > 0)

        #expect(demuxer.audioTrackInfos().map(\.id) == [0])
        #expect(demuxer.audioTrackInfos().map(\.codec) == ["aac"])
        #expect(demuxer.audioStreamIndex == 0)
        #expect(demuxer.firstAudioStreamIndexByType == 0)

        // A host that saved the hidden track's index cannot ask for it either.
        #expect(demuxer.isSelectableAudioStream(0))
        #expect(!demuxer.isSelectableAudioStream(1))
        #expect(!demuxer.isSelectableAudioStream(2))
        #expect(demuxer.isAudioStream(1))
    }

    /// The substitute pick ranks like `av_find_best_stream`, so an audio-description track does not
    /// win over the main track just because it comes first.
    @Test("the substitute pick ranks accessibility tracks last and the default flag next",
          .timeLimit(.minutes(3)))
    func dispositionRank() {
        let plain = Demuxer.audioDispositionRank(0)
        let main = Demuxer.audioDispositionRank(AV_DISPOSITION_DEFAULT)
        let description = Demuxer.audioDispositionRank(AV_DISPOSITION_VISUAL_IMPAIRED)
        let hearing = Demuxer.audioDispositionRank(AV_DISPOSITION_HEARING_IMPAIRED | AV_DISPOSITION_DEFAULT)
        #expect(main > plain)
        #expect(plain > description)
        #expect(hearing == plain)
    }
}

/// Regenerate with (the patch renames A_AC3 to a CodecID libavformat does not know):
///
///     ffmpeg -f lavfi -i "sine=f=440:r=8000:d=0.3" -f lavfi -i "sine=f=660:r=8000:d=0.3" \
///       -map 0 -map 1 -c:a:0 aac -b:a:0 16k -c:a:1 ac3 -b:a:1 32k -ac 1 \
///       -metadata:s:a:0 language=eng -metadata:s:a:1 language=deu -disposition:a:1 default \
///       -fflags +bitexact -flags:a +bitexact two.mkv
///     python3 -c "d=open('two.mkv','rb').read(); open('out.mkv','wb').write(d.replace(b'A_AC3', b'A_ZZZ'))"
///
/// Stream layout: 0 = aac (eng), 1 = unknown codec (deu, default).
enum UnidentifiedAudioFixture {
    static func data() throws -> Data {
        guard let data = Data(base64Encoded: base64.joined()) else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    private static let base64: [String] = [
        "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",
        "u5uzgQC3iveBAfGCAirwgQm3iveBAvGCAirwgfA=",
    ]
}
