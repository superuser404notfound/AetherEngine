import Testing
import AetherLibavcodec
@testable import AetherEngine

/// AE#1303: under `audioBridgeMode == .lossless`, a language pick prefers a lossless track over a lossy
/// one of the same dub, as long as it carries at least as many channels.
@Suite(.timeLimit(.minutes(3)))
struct Issue1303LosslessAudioPickTests {

    private func audio(_ id: Int, _ lang: String?, codec: String, channels: Int = 6, isDefault: Bool = false,
                       commentary: Bool = false, described: Bool = false, isAtmos: Bool = false,
                       dtsProfile: Int32? = nil) -> TrackInfo {
        TrackInfo(id: id, name: "a\(id)", codec: codec, language: lang, channels: channels, isDefault: isDefault,
                  isCommentary: commentary, isVisualImpaired: described, isAtmos: isAtmos,
                  profile: dtsProfile.flatMap { VideoStreamFormat.profileName(codecID: AV_CODEC_ID_DTS, profile: $0) })
    }

    private func pick(_ tracks: [TrackInfo], _ languages: [String] = ["en"], lossless: Bool = true,
                      defaultIndex: Int32 = -1) -> Int32? {
        AetherEngine.selectAudioIndex(tracks: tracks, override: nil, preferredLanguages: languages,
                                      prefersLossless: lossless, defaultIndex: defaultIndex)
    }

    @Test("the issue's remux: AAC 5.1 listed first, TrueHD 5.1 wins under .lossless only")
    func trueHDBeatsEarlierAAC() {
        let tracks = [audio(1, "eng", codec: "aac"), audio(2, "eng", codec: "truehd")]
        #expect(pick(tracks) == 2)
        #expect(pick(tracks, lossless: false) == 1)
    }

    @Test("lossless codecs: DTS-HD MA, FLAC, PCM and ALAC count, DTS core and HRA do not")
    func losslessCodecs() {
        #expect(pick([audio(1, "eng", codec: "ac3"), audio(2, "eng", codec: "dca", dtsProfile: AV_PROFILE_DTS_HD_MA)]) == 2)
        #expect(pick([audio(1, "eng", codec: "ac3"), audio(2, "eng", codec: "flac")]) == 2)
        #expect(pick([audio(1, "eng", codec: "ac3"), audio(2, "eng", codec: "pcm_s24le")]) == 2)
        #expect(pick([audio(1, "eng", codec: "aac"), audio(2, "eng", codec: "alac")]) == 2)
        #expect(pick([audio(1, "eng", codec: "ac3"), audio(2, "eng", codec: "dca", dtsProfile: AV_PROFILE_DTS)]) == 1)
        #expect(pick([audio(1, "eng", codec: "ac3"), audio(2, "eng", codec: "dca", dtsProfile: AV_PROFILE_DTS_HD_HRA)]) == 1)
    }

    @Test("a lossless track with fewer channels does not take the surround away")
    func channelsGuard() {
        let tracks = [audio(1, "eng", codec: "aac", channels: 6), audio(2, "eng", codec: "truehd", channels: 2)]
        #expect(pick(tracks) == 1)
        let wider = [audio(1, "eng", codec: "ac3", channels: 6), audio(2, "eng", codec: "flac", channels: 8)]
        #expect(pick(wider) == 2)
    }

    @Test("E-AC-3 never yields: the probe cannot tell JOC yet, and JOC keeps its heights on the stream copy")
    func eac3Stays() {
        // isAtmos is false here, as the probe delivers it before a frame is decoded.
        let tracks = [audio(1, "eng", codec: "eac3"), audio(2, "eng", codec: "truehd", channels: 8)]
        #expect(pick(tracks) == 1)
    }

    @Test("never across a language or a dub")
    func sameDubOnly() {
        // Each case pairs a lossy track a foreign lossless one could demote with a wider one it never can,
        // so a missing language check would move the pick to the second track.
        // The German TrueHD does not push the English AAC behind the English AC-3.
        let tracks = [audio(1, "eng", codec: "aac"), audio(2, "eng", codec: "ac3", channels: 8),
                      audio(3, "ger", codec: "truehd")]
        #expect(pick(tracks) == 1)
        // es-ES and es-419 are two dubs: a lossless Castilian track says nothing about the Latin American ones.
        let spanish = [audio(1, "es-419", codec: "aac"), audio(2, "es-419", codec: "ac3", channels: 8),
                       audio(3, "es-ES", codec: "truehd")]
        #expect(pick(spanish, ["es-419"]) == 1)
    }

    @Test("a lossless commentary or audio description neither wins nor lifts the film's lossy mix")
    func descriptorsStayBehind() {
        let commentary = [audio(1, "eng", codec: "aac"), audio(2, "eng", codec: "truehd", commentary: true)]
        #expect(pick(commentary) == 1)
        let described = [audio(1, "eng", codec: "aac"), audio(2, "eng", codec: "flac", described: true),
                         audio(3, "eng", codec: "ac3")]
        #expect(pick(described) == 1)
    }

    @Test("with no language preference the container default stays, lossy or not")
    func defaultPathUnchanged() {
        let tracks = [audio(1, "eng", codec: "aac", isDefault: true), audio(2, "eng", codec: "truehd")]
        #expect(pick(tracks, []) == nil)
        #expect(pick(tracks, [], defaultIndex: 1) == nil)
    }
}
