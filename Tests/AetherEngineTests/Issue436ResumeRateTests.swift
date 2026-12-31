import AVFoundation
import Testing
@testable import AetherEngine

/// AE#436: `AVPlayer.play()` is rate 1.0 by definition, so a resume used to drop the speed the host
/// had set, and a client could not hold it from outside: the engine re-issues play() from the
/// readyToPlay re-assert after an item swap, from interruption and background resume, from the #287
/// premature-end recovery, and AVKit and the remote command centre call it straight on the player.
/// The rate a resume comes back at is `AVPlayer.defaultRate` (the platform's own answer, "the rate at
/// which to start playback when play is called"), so recording it there covers every one of those
/// paths without anyone writing rate inside a resume window. The software hosts already resumed at
/// their remembered rate; what they lacked was a way for the engine to seed it across a rebuild.
@Suite("AE#436: the speed survives the transport's own resume")
@MainActor
struct Issue436ResumeRateTests {

    /// Records what the engine asks a transport to do, without an AVPlayer or a session behind it.
    private final class StubTransport: TransportControllable {
        var played = 0
        var paused = 0
        var rates: [Float] = []
        var resumeRates: [Float] = []
        var volume: Float = 1.0
        var seekLandsPlaying = false
        func play() { played += 1 }
        func pause() { paused += 1 }
        func setRate(_ rate: Float) { rates.append(rate) }
        func setResumeRate(_ rate: Float) { resumeRates.append(rate) }
    }

    // MARK: - The native paths, where the platform holds the memory

    @Test("a speed set on the video host is what a later play() starts at")
    func nativeVideoHostRemembersTheSpeed() {
        let host = NativeAVPlayerHost()
        host.setRate(1.5)
        #expect(host.avPlayer.defaultRate == 1.5)

        // A pause is not a speed: the resume rate must survive it, or the resume is 1.0 again.
        host.pause()
        #expect(host.avPlayer.defaultRate == 1.5)
    }

    @Test("setRate(0) is a pause and does not become the rate a resume returns to")
    func zeroIsNotASpeed() {
        let host = NativeAVPlayerHost()
        host.setRate(1.5)
        host.setRate(0)
        #expect(host.avPlayer.defaultRate == 1.5)
        #expect(!host.transportIntentIsPlaying)

        let audio = AudioAVPlayerHost()
        audio.setRate(1.25)
        audio.setRate(0)
        #expect(audio.avPlayer.defaultRate == 1.25)
    }

    @Test("seeding the resume rate never asserts play")
    func seedingDoesNotStartPlayback() {
        let host = NativeAVPlayerHost()
        host.setResumeRate(2.0)
        #expect(host.avPlayer.defaultRate == 2.0)
        #expect(host.avPlayer.rate == 0)
        #expect(!host.transportIntentIsPlaying)

        let audio = AudioAVPlayerHost()
        audio.setResumeRate(2.0)
        #expect(audio.avPlayer.defaultRate == 2.0)
        #expect(audio.avPlayer.rate == 0)
    }

    @Test("a zero seed is ignored: it would make the next play() a no-op")
    func zeroSeedIsIgnored() {
        let host = NativeAVPlayerHost()
        host.setRate(1.75)
        host.setResumeRate(0)
        #expect(host.avPlayer.defaultRate == 1.75)
    }

    // MARK: - The engine's memory, which carries it across a rebuild

    @Test("the engine remembers the clamped speed, and never remembers a pause as one")
    func engineRemembersTheRequestedSpeed() throws {
        let engine = try AetherEngine()
        engine.setRate(1.5)
        #expect(engine.desiredRate == 1.5)

        // Above the cap the host gets the clamped rate, so that is what a resume owes it too.
        engine.setRate(5.0)
        #expect(engine.desiredRate == engine.maxSupportedRate)

        engine.setRate(0)
        #expect(engine.desiredRate == engine.maxSupportedRate)
    }

    @Test("what is not a speed changes nothing (AE#1511)", .timeLimit(.minutes(3)),
          arguments: [-1, -.infinity, .infinity, .nan] as [Float])
    func notASpeed(_ rate: Float) throws {
        let engine = try AetherEngine()
        engine.setRate(1.5)
        let pauses = engine.userPauseCount
        engine.setRate(rate)
        #expect(engine.desiredRate == 1.5)
        #expect(engine.playbackRate == 1.5)
        #expect(engine.userPauseCount == pauses)
    }

    @Test("a rebuilt host is seeded, not played, and re-clamped to its own ceiling")
    func rebuiltHostIsSeeded() throws {
        let engine = try AetherEngine()
        let stub = StubTransport()

        engine.desiredRate = 3.0
        engine.applyDesiredRate(to: stub)
        // 3.0 is the audio-only ceiling; an idle engine reports the video one, and the seed follows it.
        #expect(stub.resumeRates == [engine.maxSupportedRate])
        #expect(stub.played == 0 && stub.rates.isEmpty,
                "seeding a rebuilt host must not assert play or re-rate it")

        // A new item seeds 1.0 rather than seeding nothing: both AVPlayer hosts are reused across
        // loads and carry their resume rate on the player, so "no speed set" has to be written.
        engine.desiredRate = nil
        engine.applyDesiredRate(to: stub)
        #expect(stub.resumeRates.last == 1.0)
    }

    @Test("a reused host does not carry the previous item's speed into the next one")
    func reusedHostIsResetForANewItem() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        host.setRate(1.5)
        #expect(host.avPlayer.defaultRate == 1.5)

        // What `load` does for a source that is not the one the speed was set on.
        engine.desiredRate = nil
        engine.applyDesiredRate(to: host)
        #expect(host.avPlayer.defaultRate == 1.0)
    }

    // MARK: - #730: a speed set while paused

    @Test("a speed set while paused is kept for the resume and does not start playback")
    func speedWhilePausedStaysPaused() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        engine.state = .paused

        engine.setRate(1.5)
        #expect(!host.transportIntentIsPlaying, "a speed change must not be a play press")
        #expect(host.avPlayer.rate == 0)
        #expect(host.avPlayer.defaultRate == 1.5, "the next play() has to start at the new speed")
        #expect(engine.desiredRate == 1.5)
        #expect(engine.state == .paused)

        // Zero while paused is still a pause, and must not overwrite the speed just set.
        engine.setRate(0)
        #expect(host.avPlayer.defaultRate == 1.5)
    }

    // MARK: - AE#1187: a speed set on a paused mount that is still loading

    @Test("AE#1187: a speed set on a paused mount before readiness does not start playback")
    func speedOnPausedMountBeforeReadinessStaysPaused() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        var options = LoadOptions()
        options.autoplay = false
        engine.setLoadedOptionsForTesting(options)
        // Where `load(autoplay: false)` can return: the item is not ready yet, so readiness has not
        // settled the session `.paused`.
        engine.state = .loading

        engine.setRate(1)
        #expect(!host.transportIntentIsPlaying, "a speed change must not be a play press")
        #expect(host.avPlayer.rate == 0)
        #expect(host.avPlayer.defaultRate == 1)
        #expect(engine.desiredRate == 1)
        #expect(engine.state == .loading)
    }

    @Test("AE#1187: a speed set while an autostarting load is still loading reaches the transport")
    func speedOnAutostartingLoadReRates() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        engine.setLoadedOptionsForTesting(LoadOptions())
        // The load returned and its terminal play() ran; AVPlayer has not rendered yet, so the
        // timeControlStatus sink holds `.loading`.
        host.play()
        engine.state = .loading

        engine.setRate(1.5)
        #expect(host.transportIntentIsPlaying)
        #expect(host.avPlayer.rate == 1.5)
        #expect(host.avPlayer.defaultRate == 1.5)
    }

    @Test("AE#1187: a speed set while a rebuild of a paused session is loading does not start it")
    func speedDuringPausedRebuildStaysPaused() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        // Mounted playing, paused since, and now in an audio switch: that rebuild raises `.loading`
        // without touching the mount flag, and parks the transport it comes back in.
        engine.setLoadedOptionsForTesting(LoadOptions())
        engine.sessionPreservingReloadInFlight = true
        engine.transportIntentUnderReconstruction = false
        engine.state = .loading

        engine.setRate(1.5)
        #expect(!host.transportIntentIsPlaying, "a speed change must not be a play press")
        #expect(host.avPlayer.rate == 0)
        #expect(host.avPlayer.defaultRate == 1.5)
    }

    @Test("AE#1187: a speed set while a rebuild of a playing session is loading reaches the transport")
    func speedDuringPlayingRebuildOfPausedMountReRates() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        // Mounted paused, playing since: the mount flag still says paused, the rebuild says playing.
        var options = LoadOptions()
        options.autoplay = false
        engine.setLoadedOptionsForTesting(options)
        engine.sessionPreservingReloadInFlight = true
        engine.transportIntentUnderReconstruction = true
        engine.state = .loading

        engine.setRate(1.25)
        #expect(host.transportIntentIsPlaying)
        #expect(host.avPlayer.defaultRate == 1.25)
    }

    @Test("AE#1187: a speed set while a playing paused mount waits after a seek reaches the transport")
    func speedWhileNativeWaitsAfterSeekReRates() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        var options = LoadOptions()
        options.autoplay = false
        engine.setLoadedOptionsForTesting(options)
        // What the paused mount's load parked, and nothing clears: stale once the viewer pressed play.
        engine.transportIntentUnderReconstruction = false
        host.play()
        // A seek on the playing session: AVPlayer waits to roll and the sink writes `.loading`.
        engine.state = .loading

        engine.setRate(1.5)
        #expect(host.transportIntentIsPlaying)
        #expect(host.avPlayer.rate == 1.5, "the speed must reach the running item, not wait for a play()")
    }

    @Test("AE#1187: what owns the transport during `.loading` decides")
    func rateWaitsForPlayTable() {
        func waits(_ state: PlaybackState, rebuild: Bool? = nil, fresh: Bool = false,
                   native: Bool? = nil, mount: Bool = true) -> Bool {
            AetherEngine.rateWaitsForPlay(state: state, rebuildResumesPlaying: rebuild,
                                          freshLoadInFlight: fresh, nativeTransportIntent: native,
                                          mountAutostarts: mount)
        }
        #expect(waits(.paused))
        #expect(!waits(.playing))
        #expect(!waits(.seeking))
        // A rebuild answers from the transport it comes back in, whatever the host or the mount says.
        #expect(waits(.loading, rebuild: false, native: true, mount: true))
        #expect(!waits(.loading, rebuild: true, native: false, mount: false))
        // A fresh load owns the transport until its exit, which plays at the seeded rate.
        #expect(waits(.loading, fresh: true, native: true, mount: true))
        // Nothing in flight: the native host's intent, else the mount flag.
        #expect(waits(.loading, native: false, mount: true))
        #expect(!waits(.loading, native: true, mount: false))
        #expect(waits(.loading, mount: false))
        #expect(!waits(.loading, mount: true))
    }

    @Test("AE#1190: `.seeking` answers from the transport the seek lands in")
    func rateWaitsDuringSeekTable() {
        func waits(seek: Bool?) -> Bool {
            AetherEngine.rateWaitsForPlay(state: .seeking, rebuildResumesPlaying: nil,
                                          freshLoadInFlight: false, nativeTransportIntent: nil,
                                          mountAutostarts: true, seekTransportIntent: seek)
        }
        #expect(waits(seek: false))
        #expect(!waits(seek: true))
        // No host states an intent (the audio AVPlayer host): the speed goes through as before.
        #expect(!waits(seek: nil))
    }

    @Test("AE#1190: a speed set during a paused scrub does not start the item")
    func speedDuringPausedSeekStaysPaused() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        engine.setLoadedOptionsForTesting(LoadOptions())
        host.pause()
        // The seek raises `.seeking` and lands in the host's intent; a replayed seek held by a paused
        // load takes the same state.
        engine.state = .seeking

        engine.setRate(1.5)
        #expect(!host.transportIntentIsPlaying, "a speed change must not be a play press")
        #expect(host.avPlayer.rate == 0)
        #expect(host.avPlayer.defaultRate == 1.5)
    }

    @Test("AE#1190: a speed set during a scrub of a playing item reaches the transport")
    func speedDuringPlayingSeekReRates() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        engine.setLoadedOptionsForTesting(LoadOptions())
        host.play()
        engine.state = .seeking

        engine.setRate(1.25)
        #expect(host.transportIntentIsPlaying)
        #expect(host.avPlayer.defaultRate == 1.25)
    }

    @Test("AE#1190: the software host's seek intent decides, not its parked loop flag")
    func softwareSeekAnswersFromTheStash() throws {
        let engine = try AetherEngine()
        let host = SoftwarePlaybackHost()
        engine.softwareHost = host
        engine.state = .seeking
        // Never played: the stash says paused, so the speed only seeds the resume.
        #expect(!host.seekLandsPlaying)
        engine.setRate(1.5)
        #expect(host.rate == 0, "a paused seek must not take the speed as a play press")
        #expect(host.resumeRateForTesting == 1.5, "the speed is what the next play() starts at")
    }

    @Test("AE#1190: the audio host's paused seek seeds the speed and stays paused")
    func audioHostSeekAnswersFromTheStash() throws {
        let engine = try AetherEngine()
        let host = AudioPlaybackHost()
        engine.audioHost = host
        engine.state = .seeking
        #expect(!host.seekLandsPlaying)
        engine.setRate(1.5)
        #expect(host.rate == 0)
        #expect(host.resumeRateForTesting == 1.5)
    }

    @Test("AE#1190: a paused audio AVPlayer seek seeds the speed without publishing it as playing")
    func audioAVPlayerSeekStaysPaused() throws {
        let engine = try AetherEngine()
        let host = AudioAVPlayerHost()
        engine.audioAVPlayerHost = host
        engine.audioAVPlayerActive = true
        engine.state = .seeking
        #expect(!host.seekLandsPlaying)
        engine.setRate(1.5)
        #expect(host.rate == 0)
        #expect(host.avPlayer.rate == 0)
        #expect(host.avPlayer.defaultRate == 1.5)
    }

    @Test("AE#1190: a pause during an autoplay load that returned before readiness holds the speed")
    func speedAfterPauseDuringAutoplayMountStaysPaused() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        // Autoplay mount: the load played the host and returned while AVPlayer was not ready yet,
        // which leaves `.loading` with nothing in flight (AE#1187's native loopback path).
        engine.setLoadedOptionsForTesting(LoadOptions())
        host.play()
        engine.state = .loading
        engine.pause()

        engine.setRate(1.5)
        #expect(!host.transportIntentIsPlaying)
        #expect(host.avPlayer.rate == 0)
        #expect(host.avPlayer.defaultRate == 1.5)
    }

    @Test("a speed set while playing still re-rates the transport")
    func speedWhilePlayingReRates() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        engine.state = .playing

        engine.setRate(1.25)
        #expect(host.transportIntentIsPlaying)
        #expect(host.avPlayer.defaultRate == 1.25)
    }

    // MARK: - What the memory belongs to

    @Test("a speed belongs to the item it was set on")
    func rateBelongsToTheItem() {
        let playing = URL(string: "https://origin.example/movie.mkv")!
        let other = URL(string: "https://origin.example/next-episode.mkv")!

        // The rebuilds a session makes on its own reopen the same source: reload at position,
        // audio-track switch, AirPlay LAN swap, background return.
        #expect(AetherEngine.rateSurvivesLoad(of: .url(playing), loadedURL: playing))
        // A different item starts at 1.0, so a host whose speed control resets per item cannot end up
        // showing 1.0 over a session still running at 1.5.
        #expect(!AetherEngine.rateSurvivesLoad(of: .url(other), loadedURL: playing))
        // Nothing loaded is a fresh session either way.
        #expect(!AetherEngine.rateSurvivesLoad(of: .url(playing), loadedURL: nil))
    }
}
