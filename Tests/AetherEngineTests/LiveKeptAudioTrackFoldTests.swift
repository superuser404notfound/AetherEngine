import Testing
@testable import AetherEngine

/// The audio tracks a live session keeps but does not play (`LiveAlternateFolds`), across the clock steps of a
/// live MPEG-TS source. A kept packet timed a whole step away becomes the newest time in the DVR ring and
/// evicts everything real, so every packet has to stay next to the picture.
@Suite("Live kept audio tracks across a clock step", .timeLimit(.minutes(3)))
struct LiveKeptAudioTrackFoldTests {
    /// 2^33 ticks of 90 kHz: what libavformat adds when a live MPEG-TS clock starts again near zero.
    private static let wrapSeconds = 8_589_934_592.0 / 90_000

    /// Feeds 10 s of a program whose clock runs up to 1344.4 s, then 20 s of one whose clock starts at 1.4 s
    /// and reads one wrap higher, then 10 s after libavformat has stopped adding the wrap. In read order the
    /// kept track is `keptLead` seconds ahead of the picture (negative: behind it). Returns the largest
    /// distance between a kept packet and the newest picture on the session timeline.
    private static func play(keptLead: Double, keptEndsEarly: Double = 0.9, playedSoundAfterRestart: Bool = true,
                             playing: inout LiveTimelineFold, kept: inout LiveAlternateFolds) -> Double {
        // Program time 0...40: the old program ends at 10, the wrap is taken back at 30.
        func raw(_ time: Double) -> Double {
            time < 10 ? 1_334.4 + time : 1.4 + (time - 10) + (time < 30 ? wrapSeconds : 0)
        }
        var farthest = 0.0, newestPicture = Double.nan
        var time = 0.0
        while time < 40 {
            let keptTime = time + keptLead
            let keptIsSilent = keptTime < 0 || (keptTime >= 10 - keptEndsEarly && keptTime < 10)
            if !keptIsSilent {
                let seconds = raw(keptTime)
                let folded = seconds - kept.offsetSeconds(for: 2, rawSeconds: seconds, playing: playing)
                if !newestPicture.isNaN { farthest = max(farthest, abs(folded - newestPicture)) }
            }
            kept.observeVideo(rawSeconds: raw(time))
            playing.observe(.video, rawSeconds: raw(time))
            newestPicture = raw(time) - playing.offsetSeconds(for: .video)
            if time < 10 - 0.9 || (time >= 10 && playedSoundAfterRestart) { playing.observe(.audio, rawSeconds: raw(time)) }
            time += 0.02
        }
        return farthest
    }

    @Test("a kept track stays next to the picture whichever side of it crosses a clock step first",
          arguments: [-0.6, -0.2, 0.2, 0.6], [0.9, 1.07])
    func keptTrackStaysNextToThePicture(keptLead: Double, keptEndsEarly: Double) {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true), kept = LiveAlternateFolds(streams: [2])
        let farthest = Self.play(keptLead: keptLead, keptEndsEarly: keptEndsEarly, playing: &playing, kept: &kept)
        #expect(farthest < 2.5)
        // Past both steps the kept track is on the picture's offset to the tick.
        #expect(kept.offsetSeconds(for: 2, rawSeconds: 31.6, playing: playing) == playing.offsetSeconds(for: .video))
    }

    @Test("a track that first appears behind the restart, one wrap below the picture, is next to it from its first packet on")
    func lateTrackIsOnThePicturesClock() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true), kept = LiveAlternateFolds(streams: [])
        var farthest = 0.0
        for index in 0..<1500 {
            let time = Double(index) * 0.02
            // The old program until 10 s, the new one lifted by one wrap until 20 s, then without it.
            let source = time < 10 ? 1_334.4 + time : 1.4 + (time - 10)
            let picture = source + (time >= 10 && time < 20 ? Self.wrapSeconds : 0)
            playing.observe(.video, rawSeconds: picture)
            kept.observeVideo(rawSeconds: picture)
            if time < 9 { playing.observe(.audio, rawSeconds: source) }
            guard time >= 10.1 else { continue }
            let sound = source - kept.offsetSeconds(for: 3, rawSeconds: source, playing: playing)
            farthest = max(farthest, abs(sound - (picture - playing.offsetSeconds(for: .video))))
        }
        #expect(farthest < 0.1)
    }

    @Test("a switch to a track on the far side of a clock step opens no jump", arguments: [0.0, 94_099.84])
    func switchAcrossAClockStep(lift: Double) {
        // The playing track ended at 1344.4 s. The picture went on, lifted by one wrap; the kept track did
        // not have to be (`lift` 0: it first appeared behind the restart).
        var playing = LiveTimelineFold(foldsShortForwardJumps: true), kept = LiveAlternateFolds(streams: [])
        for index in 0..<500 {
            playing.observe(.video, rawSeconds: 1_334.4 + Double(index) * 0.02)
            playing.observe(.audio, rawSeconds: 1_334.4 + Double(index) * 0.02)
        }
        let wrap = lift == 0 ? 0 : Self.wrapSeconds
        var before = 0.0
        for index in 0..<200 {
            let time = 1.4 + Double(index) * 0.02
            playing.observe(.video, rawSeconds: time + Self.wrapSeconds)
            before = kept.offsetSeconds(for: 3, rawSeconds: time + wrap, playing: playing)
        }
        kept.swap(playing: 3, outgoing: 1, fold: &playing)
        #expect(playing.observe(.audio, rawSeconds: 5.4 + wrap) == nil)
        #expect(playing.offsetSeconds(for: .audio) == before)
    }

    @Test("a kept track follows the picture when the playing track is absent after the restart")
    func keptTrackFollowsThePictureWithoutThePlayingTrack() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true), kept = LiveAlternateFolds(streams: [2])
        let farthest = Self.play(keptLead: -0.2, playedSoundAfterRestart: false, playing: &playing, kept: &kept)
        #expect(farthest < 2.5)
        // The playing track never crossed, so its offset is still the old program's.
        #expect(playing.offsetSeconds(for: .audio) == 0)
        #expect(kept.offsetSeconds(for: 2, rawSeconds: 31.6, playing: playing) == playing.offsetSeconds(for: .video))
    }

    @Test("a kept track that a reconnect steps back alone returns to the picture's offset")
    func keptTrackReplayedAlone() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true), kept = LiveAlternateFolds(streams: [2])
        var time = 5_000.0
        while time < 5_030 {
            playing.observe(.video, rawSeconds: time)
            kept.observeVideo(rawSeconds: time)
            playing.observe(.audio, rawSeconds: time)
            _ = kept.offsetSeconds(for: 2, rawSeconds: time, playing: playing)
            time += 0.02
        }
        // The new connection sends 20 s again. The replay guard removes the repeated picture and playing
        // sound, the kept track's packets come through.
        var replayed = 5_010.0
        while replayed < 5_030 {
            _ = kept.offsetSeconds(for: 2, rawSeconds: replayed, playing: playing)
            replayed += 0.02
        }
        while time < 5_032 {
            playing.observe(.video, rawSeconds: time)
            kept.observeVideo(rawSeconds: time)
            playing.observe(.audio, rawSeconds: time)
            #expect(kept.offsetSeconds(for: 2, rawSeconds: time, playing: playing) == 0)
            time += 0.02
        }
    }
}
