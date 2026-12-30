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

    @Test("kept track seated when clocks opened far apart does not double-count clockShift across a short jump and swap")
    func keptTrackSeatedFarApartSurvivesShortJumpAndSwap() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        // Video opens at 2700.0; playing audio at 2335.5; kept audio at 2335.9 (0.4 s ahead of playing).
        playing.observe(.video, rawSeconds: 2700.0)
        kept.observeVideo(rawSeconds: 2700.0)
        playing.observe(.audio, rawSeconds: 2335.5)
        let initialKeptOffset = kept.offsetSeconds(for: 2, rawSeconds: 2335.9, playing: playing)
        #expect(abs(initialKeptOffset - (-364.5)) < 0.001)
        #expect(initialKeptOffset == playing.offsetSeconds(for: .audio))

        // Play steadily for 5 s, then take a +7 s short jump where the kept track crosses before video
        // (so it relies on its own seated offset instead of matching video's pending short jump).
        var lastKeptFolded = 2335.9 - initialKeptOffset
        var worstKeptStep = 0.0
        for index in 1..<500 {
            let t = Double(index) * 0.02
            let jump = t >= 5.0 ? 7.0 : 0.0
            let kJump = t >= 4.8 ? 7.0 : 0.0
            let vRaw = 2700.0 + t + jump
            let aRaw = 2335.5 + t + jump
            let kRaw = 2335.9 + t + kJump
            playing.observe(.video, rawSeconds: vRaw)
            kept.observeVideo(rawSeconds: vRaw)
            playing.observe(.audio, rawSeconds: aRaw)
            let kOffset = kept.offsetSeconds(for: 2, rawSeconds: kRaw, playing: playing)
            let kFolded = kRaw - kOffset
            worstKeptStep = max(worstKeptStep, abs(kFolded - lastKeptFolded))
            lastKeptFolded = kFolded
        }
        #expect(worstKeptStep < 0.1)
        let beforeSwapOffset = kept.offsetSeconds(for: 2, rawSeconds: 2335.9 + 10.0 + 7.0, playing: playing)
        #expect(abs(beforeSwapOffset - playing.offsetSeconds(for: .audio)) < 0.001)

        kept.swap(playing: 2, outgoing: 1, fold: &playing)
        #expect(abs(playing.offsetSeconds(for: .audio) - beforeSwapOffset) < 0.001)
        #expect(playing.observe(.audio, rawSeconds: 2335.9 + 10.02 + 7.0) == nil)
    }

    @Test("kept audio arriving before video and playing audio does not poison the folded timeline")
    func keptTrackBeforeVideoAndPlayingAudioDoesNotPoisonRing() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        // Kept Audio 2 arrives at 97,779.649 before playing has observed any packet.
        _ = kept.offsetSeconds(for: 2, rawSeconds: 97_779.649, playing: playing)

        // Video anchors at 2,700.445; Playing Audio 1 opens at 97,779.649.
        kept.observeVideo(rawSeconds: 2_700.445)
        playing.observe(.video, rawSeconds: 2_700.445)
        playing.observe(.audio, rawSeconds: 97_779.649)

        // Next Kept Audio 2 packet must fold onto ~2,700.465, NOT 97,779.669.
        let offset = kept.offsetSeconds(for: 2, rawSeconds: 97_779.669, playing: playing)
        let folded = 97_779.669 - offset
        #expect(abs(folded - 2_700.465) < 0.1)
    }

    @Test("kept audio arriving when playing has only seen 1 packet per stream does not poison the folded timeline")
    func keptTrackFirstPacketWithSinglePacketPlayingFoldDoesNotPoisonRing() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        playing.observe(.audio, rawSeconds: 2_700.445)
        kept.observeVideo(rawSeconds: 97_779.649)
        playing.observe(.video, rawSeconds: 97_779.649)

        // Kept Audio 2 arrives at 2,700.465 while playing.audio.interval == 0 and playing.video.interval == 0.
        let offset = kept.offsetSeconds(for: 2, rawSeconds: 2_700.465, playing: playing)
        let folded = 2_700.465 - offset
        #expect(abs(folded - 2_700.465) < 0.1)
    }

    @Test("audio-first then video then kept audio preserves coordinate frame across short jump and swap")
    func audioFirstThenVideoThenKeptAudioSwapStaysConsistent() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        // Playing Audio 1 opens first at 2,335.50; Video opens at 2,700.00 (clockShift = +364.50).
        playing.observe(.audio, rawSeconds: 2_335.50)
        kept.observeVideo(rawSeconds: 2_700.00)
        playing.observe(.video, rawSeconds: 2_700.00)
        let k0Offset = kept.offsetSeconds(for: 2, rawSeconds: 2_335.54, playing: playing)
        #expect(abs((2_335.54 - k0Offset) - 2_335.54) < 0.1)

        // Play steadily to 5 s, then take a +5 s short jump in all streams.
        for index in 1..<350 {
            let t = Double(index) * 0.02
            let jump = t >= 5.0 ? 5.0 : 0.0
            let aRaw = 2_335.50 + t + jump
            let vRaw = 2_700.00 + t + jump
            let kRaw = 2_335.54 + t + jump
            playing.observe(.audio, rawSeconds: aRaw)
            kept.observeVideo(rawSeconds: vRaw)
            playing.observe(.video, rawSeconds: vRaw)
            let kOffset = kept.offsetSeconds(for: 2, rawSeconds: kRaw, playing: playing)
            #expect(abs((kRaw - kOffset) - (2_335.54 + t)) < 0.1)
        }

        kept.swap(playing: 2, outgoing: 1, fold: &playing)

        // After swap, a second shared +4 s short jump must stay folded and in sync (proving internal offsets
        // and previousRaw share video's coordinate frame instead of being 364.46 s apart).
        var lastVideoFolded = 0.0
        var lastAudioFolded = 0.0
        for index in 350..<600 {
            let t = Double(index) * 0.02
            let jump = t >= 9.0 ? 9.0 : 5.0
            let vRaw = 2_700.00 + t + jump
            let aRaw = 2_335.54 + t + jump
            playing.observe(.video, rawSeconds: vRaw)
            playing.observe(.audio, rawSeconds: aRaw)
            lastVideoFolded = vRaw - playing.offsetSeconds(for: .video)
            lastAudioFolded = aRaw - playing.offsetSeconds(for: .audio)
        }
        #expect(abs(lastVideoFolded - (2_335.50 + 599 * 0.02)) < 0.1)
        #expect(abs(lastAudioFolded - (2_335.54 + 599 * 0.02)) < 0.1)
        #expect(abs(lastVideoFolded - lastAudioFolded) < 0.2)

        // startAudioAgain must also be allowed (audio.offset == video.offset) and keep audio aligned.
        playing.startAudioAgain()
        let nextAudioRaw = 2_335.54 + 12.02 + 9.0
        playing.observe(.audio, rawSeconds: nextAudioRaw)
        #expect(abs((nextAudioRaw - playing.offsetSeconds(for: .audio)) - (2_335.54 + 12.02)) < 0.1)
    }

    @Test("normal stream where audio crosses a clock restart before video does not turn the jump into clockShift")
    func normalClockRestartAudioFirstDoesNotCorruptClockShift() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        // All tracks open together on one clock at 1334.4 (clockShift == 0).
        for index in 0..<50 {
            let raw = 1_334.4 + Double(index) * 0.02
            kept.observeVideo(rawSeconds: raw)
            playing.observe(.video, rawSeconds: raw)
            playing.observe(.audio, rawSeconds: raw)
            _ = kept.offsetSeconds(for: 2, rawSeconds: raw, playing: playing)
        }
        // Program clock restarts to 1.4 s; Playing Audio 1 (1.40) and Kept Audio 2 (1.42) cross before Video (1.44).
        playing.observe(.audio, rawSeconds: 1.40)
        _ = kept.offsetSeconds(for: 2, rawSeconds: 1.42, playing: playing)
        // Aligned raw time for Kept Audio 2 must remain 1.44 (clockShift == 0), NOT 1334.44.
        #expect(abs(kept.alignedRawSeconds(for: 2, rawSeconds: 1.44) - 1.44) < 0.001)

        // Video crosses too; then swap and verify clockShift is 0 and offsets match.
        kept.observeVideo(rawSeconds: 1.44)
        playing.observe(.video, rawSeconds: 1.44)
        kept.swap(playing: 2, outgoing: 1, fold: &playing)
        #expect(abs(playing.alignedRawSeconds(for: .audio, rawSeconds: 1.46) - 1.46) < 0.001)
        #expect(abs(playing.offsetSeconds(for: .audio) - playing.offsetSeconds(for: .video)) < 0.1)
    }

    @Test("kept audio arriving after playing audio but before video does not poison the alternate fold")
    func keptTrackAfterPlayingAudioBeforeVideoStaysClean() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        // Playing Audio 1 at 2,700.445; Kept Audio 2 arrives at 97,779.649 before Video has arrived.
        playing.observe(.audio, rawSeconds: 2_700.445)
        let earlyOffset = kept.offsetSeconds(for: 2, rawSeconds: 97_779.649, playing: playing)
        #expect(abs((97_779.649 - earlyOffset) - 2_700.445) < 0.1)

        // Video arrives at 97,779.649; Kept Audio 2 arrives next at 97,779.669.
        kept.observeVideo(rawSeconds: 97_779.649)
        playing.observe(.video, rawSeconds: 97_779.649)
        let offset = kept.offsetSeconds(for: 2, rawSeconds: 97_779.669, playing: playing)
        #expect(abs((97_779.669 - offset) - 2_700.465) < 0.1)
        #expect(abs(kept.alignedRawSeconds(for: 2, rawSeconds: 97_779.669) - 2_700.465) < 0.1)
    }

    @Test("audio-only multi-track live session aligns kept audio against playing audio without video")
    func audioOnlyMultiTrackKeepsAlternateAligned() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        for index in 0..<200 {
            let t = Double(index) * 0.02
            let jump = t >= 2.0 ? 100.0 : 0.0
            let pRaw = 2_700.445 + t + jump
            let kRaw = 97_779.649 + t + jump
            playing.observe(.audio, rawSeconds: pRaw)
            let kOffset = kept.offsetSeconds(for: 2, rawSeconds: kRaw, playing: playing)
            #expect(abs((kRaw - kOffset) - (2_700.445 + t)) < 0.1)
        }
        kept.swap(playing: 2, outgoing: 1, fold: &playing)
        let nextRaw = 97_779.649 + 4.0 + 100.0
        #expect(abs((nextRaw - playing.offsetSeconds(for: .audio)) - (2_700.445 + 4.0)) < 0.1)
    }

    @Test("late track reseats when video drops a 33-bit wrap with identical totalOffset")
    func lateTrackReseatsWhenVideoDropsWrapWithIdenticalTotalOffset() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [])

        // Old program until 10 s; new program 10..20 s has video lifted by one wrap, late audio 3 unwrapped.
        for index in 0..<1000 {
            let t = Double(index) * 0.02
            let source = t < 10 ? 1_334.4 + t : 1.4 + (t - 10)
            let picture = source + (t >= 10 ? Self.wrapSeconds : 0)
            playing.observe(.video, rawSeconds: picture)
            kept.observeVideo(rawSeconds: picture)
            if t < 9 { playing.observe(.audio, rawSeconds: source) }
            if t >= 10.1 { _ = kept.offsetSeconds(for: 3, rawSeconds: source, playing: playing) }
        }
        // At 20 s, libavformat stops adding the wrap on video: totalOffset stays -1343.0 while
        // (offset, clockShift) shifts from (wrap - 1343.0, -wrap) to (-1343.0, 0).
        let afterDrop = 11.42
        playing.observe(.video, rawSeconds: afterDrop)
        kept.observeVideo(rawSeconds: afterDrop)
        let offset = kept.offsetSeconds(for: 3, rawSeconds: afterDrop, playing: playing)
        #expect(abs(offset - (-1_343.0)) < 0.1)
        #expect(abs(kept.alignedRawSeconds(for: 3, rawSeconds: afterDrop) - afterDrop) < 0.001)

        kept.swap(playing: 3, outgoing: 1, fold: &playing)
        #expect(abs(playing.alignedRawSeconds(for: .audio, rawSeconds: afterDrop + 0.02) - (afterDrop + 0.02)) < 0.001)
        #expect(abs(playing.offsetSeconds(for: .audio) - playing.offsetSeconds(for: .video)) < 0.1)
    }

    @Test("late kept audio arriving after a mid-stream jump on far-apart clocks inherits video's frame")
    func lateKeptTrackAfterJumpOnFarApartClocks() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [])

        // Audio opens first at 2,335.50; Video at 2,700.00 (video.clockShift = +364.50).
        for index in 0..<250 {
            let t = Double(index) * 0.02
            let jump = t >= 3.0 ? 5.0 : 0.0
            playing.observe(.audio, rawSeconds: 2_335.50 + t + jump)
            kept.observeVideo(rawSeconds: 2_700.00 + t + jump)
            playing.observe(.video, rawSeconds: 2_700.00 + t + jump)
        }
        // Late Stream 3 first appears AFTER the +5 s jump.
        let lateRaw = 2_335.54 + 5.0 + 5.0
        let lateOffset = kept.offsetSeconds(for: 3, rawSeconds: lateRaw, playing: playing)
        #expect(abs((lateRaw - lateOffset) - (2_335.54 + 5.0)) < 0.1)
        #expect(abs(kept.alignedRawSeconds(for: 3, rawSeconds: lateRaw) - lateRaw) < 0.1)

        // Swap before the next video packet and verify both streams stay continuous across a second jump.
        kept.swap(playing: 3, outgoing: 1, fold: &playing)
        for index in 251..<350 {
            let t = Double(index) * 0.02
            let jump = t >= 6.0 ? 9.0 : 5.0
            let vRaw = 2_700.00 + t + jump
            let aRaw = 2_335.54 + t + jump
            playing.observe(.video, rawSeconds: vRaw)
            playing.observe(.audio, rawSeconds: aRaw)
        }
        let vFolded = (2_700.00 + 349 * 0.02 + 9.0) - playing.offsetSeconds(for: .video)
        let aFolded = (2_335.54 + 349 * 0.02 + 9.0) - playing.offsetSeconds(for: .audio)
        #expect(abs(vFolded - (2_335.50 + 349 * 0.02)) < 0.1)
        #expect(abs(aFolded - (2_335.54 + 349 * 0.02)) < 0.1)
    }

    @Test("kept track seated after playing-audio-first splice onto a shared raw clock stays aligned across swap and a later short jump")
    func keptTrackAfterAudioFirstSpliceOntoSharedClockSurvivesSwapAndShortJump() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        // 1. Video opens at 2700 s; playing and kept audio open at 2335.5 s (audio.clockShift = -364.5).
        for index in 0..<500 {
            let t = Double(index) * 0.02
            let vRaw = 2_700.0 + t
            let aRaw = 2_335.5 + t
            kept.observeVideo(rawSeconds: vRaw)
            playing.observe(.video, rawSeconds: vRaw)
            playing.observe(.audio, rawSeconds: aRaw)
            _ = kept.offsetSeconds(for: 2, rawSeconds: aRaw, playing: playing)
        }

        // 2. After 10 s all streams splice onto one shared raw clock at 100 s, read in the order:
        //    playing audio, picture, kept audio.
        for index in 0..<250 {
            let raw = 100.0 + Double(index) * 0.02
            playing.observe(.audio, rawSeconds: raw)
            kept.observeVideo(rawSeconds: raw)
            playing.observe(.video, rawSeconds: raw)
            let kOffset = kept.offsetSeconds(for: 2, rawSeconds: raw, playing: playing)
            #expect(abs(kOffset - playing.offsetSeconds(for: .video)) < 0.1)
        }

        // 3. Swap to kept track 2; audio must remain in video's coordinate frame (no double-shifted clockShift).
        kept.swap(playing: 2, outgoing: 1, fold: &playing)
        #expect(abs(playing.alignedRawSeconds(for: .audio, rawSeconds: 105.0)
                    - playing.alignedRawSeconds(for: .video, rawSeconds: 105.0)) < 0.001)

        // 4. A subsequent shared +7 s short jump must fold cleanly in both streams without take-back or drift.
        var lastVideoFolded = 104.98 - playing.offsetSeconds(for: .video)
        var lastAudioFolded = 104.98 - playing.offsetSeconds(for: .audio)
        var worstVideoStep = 0.0
        var worstAudioStep = 0.0
        for index in 250..<750 {
            let jump = index >= 500 ? 7.0 : 0.0
            let raw = 100.0 + Double(index) * 0.02 + jump
            playing.observe(.video, rawSeconds: raw)
            playing.observe(.audio, rawSeconds: raw)
            let vFolded = raw - playing.offsetSeconds(for: .video)
            let aFolded = raw - playing.offsetSeconds(for: .audio)
            worstVideoStep = max(worstVideoStep, abs(vFolded - lastVideoFolded))
            worstAudioStep = max(worstAudioStep, abs(aFolded - lastAudioFolded))
            lastVideoFolded = vFolded
            lastAudioFolded = aFolded
        }
        #expect(worstVideoStep < 0.1)
        #expect(worstAudioStep < 0.1)
        #expect(abs(lastVideoFolded - lastAudioFolded) < 0.1)
        #expect(abs(playing.offsetSeconds(for: .audio) - playing.offsetSeconds(for: .video)) < 0.1)
    }

    @Test("kept track across an audio-first splice stays aligned when video opens a provisional short jump before swap")
    func keptTrackSurvivesSpliceWhenVideoHasProvisionalShortJumpBeforeSwap() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        for index in 0..<500 {
            let t = Double(index) * 0.02
            let vRaw = 2_700.0 + t
            let aRaw = 2_335.5 + t
            kept.observeVideo(rawSeconds: vRaw)
            playing.observe(.video, rawSeconds: vRaw)
            playing.observe(.audio, rawSeconds: aRaw)
            _ = kept.offsetSeconds(for: 2, rawSeconds: aRaw, playing: playing)
        }

        // Splice onto 100 s with playing audio before video; video then takes a provisional +3 s short jump
        // before kept audio's first post-splice packet arrives.
        playing.observe(.audio, rawSeconds: 100.0)
        kept.observeVideo(rawSeconds: 100.0)
        playing.observe(.video, rawSeconds: 100.0)

        kept.observeVideo(rawSeconds: 103.04)
        playing.observe(.video, rawSeconds: 103.04)
        playing.observe(.audio, rawSeconds: 100.02)

        _ = kept.offsetSeconds(for: 2, rawSeconds: 100.0, playing: playing)
        kept.swap(playing: 2, outgoing: 1, fold: &playing)

        // clockShift must remain -364.5 on both streams, not double to -729.0.
        #expect(abs(playing.alignedRawSeconds(for: .audio, rawSeconds: 100.04)
                    - playing.alignedRawSeconds(for: .video, rawSeconds: 100.04)) < 0.001)

        // Play through the video loss take-back, then verify a shared +7 s short jump folds cleanly.
        for index in 2..<250 {
            let t = Double(index) * 0.02
            playing.observe(.video, rawSeconds: 103.0 + t)
            playing.observe(.audio, rawSeconds: 100.0 + t)
        }
        var lastVideoFolded = 107.98 - playing.offsetSeconds(for: .video)
        var lastAudioFolded = 104.98 - playing.offsetSeconds(for: .audio)
        var worstVideoStep = 0.0
        var worstAudioStep = 0.0
        for index in 250..<750 {
            let jump = index >= 500 ? 7.0 : 0.0
            let t = Double(index) * 0.02
            let vRaw = 103.0 + t + jump
            let aRaw = 100.0 + t + jump
            playing.observe(.video, rawSeconds: vRaw)
            playing.observe(.audio, rawSeconds: aRaw)
            let vFolded = vRaw - playing.offsetSeconds(for: .video)
            let aFolded = aRaw - playing.offsetSeconds(for: .audio)
            worstVideoStep = max(worstVideoStep, abs(vFolded - lastVideoFolded))
            worstAudioStep = max(worstAudioStep, abs(aFolded - lastAudioFolded))
            lastVideoFolded = vFolded
            lastAudioFolded = aFolded
        }
        #expect(worstVideoStep < 0.1)
        #expect(worstAudioStep < 0.1)
        #expect(abs(playing.offsetSeconds(for: .audio) - playing.offsetSeconds(for: .video)) < 0.1)
    }

    @Test("kept track lagging past sharedClockSeconds across an audio-first splice stays aligned after swap")
    func keptTrackLaggingPastSharedClockWindowAcrossAudioFirstSpliceSurvivesSwap() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        for index in 0..<500 {
            let t = Double(index) * 0.02
            let vRaw = 2_700.0 + t
            let aRaw = 2_335.5 + t
            kept.observeVideo(rawSeconds: vRaw)
            playing.observe(.video, rawSeconds: vRaw)
            playing.observe(.audio, rawSeconds: aRaw)
            _ = kept.offsetSeconds(for: 2, rawSeconds: aRaw, playing: playing)
        }

        // Playing audio and video splice onto 100 s and advance 4 s (>= sharedClockSeconds) before kept audio crosses.
        for index in 0..<200 {
            let raw = 100.0 + Double(index) * 0.02
            playing.observe(.audio, rawSeconds: raw)
            kept.observeVideo(rawSeconds: raw)
            playing.observe(.video, rawSeconds: raw)
        }

        // Kept audio crosses at 100.0 (4 s behind video and playing audio), then swap occurs.
        _ = kept.offsetSeconds(for: 2, rawSeconds: 100.0, playing: playing)
        kept.swap(playing: 2, outgoing: 1, fold: &playing)

        #expect(abs(playing.alignedRawSeconds(for: .audio, rawSeconds: 104.0)
                    - playing.alignedRawSeconds(for: .video, rawSeconds: 104.0)) < 0.001)

        var lastVideoFolded = 103.98 - playing.offsetSeconds(for: .video)
        var lastAudioFolded = 100.0 - playing.offsetSeconds(for: .audio)
        var worstVideoStep = 0.0
        var worstAudioStep = 0.0
        for index in 200..<700 {
            let jump = index >= 450 ? 7.0 : 0.0
            let vRaw = 100.0 + Double(index) * 0.02 + jump
            let aRaw = 100.0 + Double(index - 199) * 0.02 + jump
            playing.observe(.video, rawSeconds: vRaw)
            playing.observe(.audio, rawSeconds: aRaw)
            let vFolded = vRaw - playing.offsetSeconds(for: .video)
            let aFolded = aRaw - playing.offsetSeconds(for: .audio)
            worstVideoStep = max(worstVideoStep, abs(vFolded - lastVideoFolded))
            worstAudioStep = max(worstAudioStep, abs(aFolded - lastAudioFolded))
            lastVideoFolded = vFolded
            lastAudioFolded = aFolded
        }
        #expect(worstVideoStep < 0.1)
        #expect(worstAudioStep < 0.1)
        #expect(abs(playing.offsetSeconds(for: .audio) - playing.offsetSeconds(for: .video)) < 0.1)
    }

    @Test("swapping right after an audio-first splice before kept audio crosses does not double clockShift")
    func swapRightAfterAudioFirstSpliceBeforeKeptAudioCrossesPreservesClockShift() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        for index in 0..<500 {
            let t = Double(index) * 0.02
            let vRaw = 2_700.0 + t
            let aRaw = 2_335.5 + t
            kept.observeVideo(rawSeconds: vRaw)
            playing.observe(.video, rawSeconds: vRaw)
            playing.observe(.audio, rawSeconds: aRaw)
            _ = kept.offsetSeconds(for: 2, rawSeconds: aRaw, playing: playing)
        }

        // Playing audio and video splice onto 100 s; swap before kept audio sees any post-splice packet.
        playing.observe(.audio, rawSeconds: 100.0)
        kept.observeVideo(rawSeconds: 100.0)
        playing.observe(.video, rawSeconds: 100.0)
        kept.swap(playing: 2, outgoing: 1, fold: &playing)

        // Pre-splice audio clockShift must stay -364.5 (aligned 2710.0), not double to -729.0 (aligned 3074.5).
        #expect(abs(playing.alignedRawSeconds(for: .audio, rawSeconds: 2_345.50) - 2_710.0) < 0.001)
        #expect(abs(playing.alignedRawSeconds(for: .audio, rawSeconds: 100.0)
                    - playing.alignedRawSeconds(for: .video, rawSeconds: 100.0)) < 0.001)

        // One trailing pre-splice packet stays continuous, then crossing to 100 s and a later +7 s jump stay aligned.
        playing.observe(.audio, rawSeconds: 2_345.50)
        #expect(abs((2_345.50 - playing.offsetSeconds(for: .audio)) - 2_710.0) < 0.1)

        var lastVideoFolded = 100.0 - playing.offsetSeconds(for: .video)
        var lastAudioFolded = 2_345.50 - playing.offsetSeconds(for: .audio)
        var worstVideoStep = 0.0
        var worstAudioStep = 0.0
        for index in 1..<500 {
            let jump = index >= 250 ? 7.0 : 0.0
            let raw = 100.0 + Double(index) * 0.02 + jump
            playing.observe(.video, rawSeconds: raw)
            playing.observe(.audio, rawSeconds: raw)
            let vFolded = raw - playing.offsetSeconds(for: .video)
            let aFolded = raw - playing.offsetSeconds(for: .audio)
            worstVideoStep = max(worstVideoStep, abs(vFolded - lastVideoFolded))
            worstAudioStep = max(worstAudioStep, abs(aFolded - lastAudioFolded))
            lastVideoFolded = vFolded
            lastAudioFolded = aFolded
        }
        #expect(worstVideoStep < 0.1)
        #expect(worstAudioStep < 0.1)
        #expect(abs(lastVideoFolded - lastAudioFolded) < 0.1)
        #expect(abs(playing.offsetSeconds(for: .audio) - playing.offsetSeconds(for: .video)) < 0.1)
    }

    @Test("kept audio that crosses a splice first moves with kept video on swap so both streams share one frame",
          arguments: [false, true])
    func keptAudioCrossingSpliceFirstMovesWithVideoOnSwap(playingAudioCrossed: Bool) {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        // Video opens at 2700 s; playing audio (1) and kept audio (2) open at 2335.5 s (clockShift = -364.5).
        for index in 0..<500 {
            let t = Double(index) * 0.02
            let vRaw = 2_700.0 + t
            let aRaw = 2_335.5 + t
            kept.observeVideo(rawSeconds: vRaw)
            playing.observe(.video, rawSeconds: vRaw)
            playing.observe(.audio, rawSeconds: aRaw)
            _ = kept.offsetSeconds(for: 2, rawSeconds: aRaw, playing: playing)
        }

        // Splice onto shared raw clock 100 s with kept audio crossing BEFORE video, so kept video adopts
        // kept audio's clockShift (-364.5) while playing video keeps clockShift (0.0).
        _ = kept.offsetSeconds(for: 2, rawSeconds: 100.0, playing: playing)
        kept.observeVideo(rawSeconds: 100.0)
        playing.observe(.video, rawSeconds: 100.0)
        if playingAudioCrossed {
            playing.observe(.audio, rawSeconds: 100.0)
        }

        // Swap immediately before kept audio sees another packet.
        kept.swap(playing: 2, outgoing: 1, fold: &playing)

        // Both streams must share the same frame (clockShift = 0.0, identical offsets).
        #expect(playing.currentSeat(for: .audio) == playing.currentSeat(for: .video))
        #expect(abs(playing.alignedRawSeconds(for: .audio, rawSeconds: 100.02)
                    - playing.alignedRawSeconds(for: .video, rawSeconds: 100.02)) < 0.001)

        // A subsequent shared +7 s short jump must fold cleanly in both streams without drift.
        var lastVideoFolded = 100.0 - playing.offsetSeconds(for: .video)
        var lastAudioFolded = 100.0 - playing.offsetSeconds(for: .audio)
        var worstVideoStep = 0.0
        var worstAudioStep = 0.0
        for index in 1..<500 {
            let jump = index >= 250 ? 7.0 : 0.0
            let raw = 100.0 + Double(index) * 0.02 + jump
            playing.observe(.video, rawSeconds: raw)
            playing.observe(.audio, rawSeconds: raw)
            let vFolded = raw - playing.offsetSeconds(for: .video)
            let aFolded = raw - playing.offsetSeconds(for: .audio)
            worstVideoStep = max(worstVideoStep, abs(vFolded - lastVideoFolded))
            worstAudioStep = max(worstAudioStep, abs(aFolded - lastAudioFolded))
            lastVideoFolded = vFolded
            lastAudioFolded = aFolded
        }
        #expect(worstVideoStep < 0.1)
        #expect(worstAudioStep < 0.1)
        #expect(abs(lastVideoFolded - lastAudioFolded) < 0.1)
        #expect(abs(playing.offsetSeconds(for: .audio) - playing.offsetSeconds(for: .video)) < 0.1)
    }

    @Test("audio-first open where kept audio crosses a splice first moves with kept video on swap")
    func audioFirstOpenKeptAudioCrossingSpliceFirstMovesWithVideoOnSwap() {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true)
        var kept = LiveAlternateFolds(streams: [2])

        // Playing audio opens first at 2335.5 s; video opens at 2700 s (video.clockShift = +364.5); kept audio at 2335.5 s.
        for index in 0..<500 {
            let t = Double(index) * 0.02
            let aRaw = 2_335.5 + t
            let vRaw = 2_700.0 + t
            playing.observe(.audio, rawSeconds: aRaw)
            kept.observeVideo(rawSeconds: vRaw)
            playing.observe(.video, rawSeconds: vRaw)
            _ = kept.offsetSeconds(for: 2, rawSeconds: aRaw, playing: playing)
        }

        // Kept audio crosses onto shared raw clock 100 s before video; video crosses before playing audio.
        _ = kept.offsetSeconds(for: 2, rawSeconds: 100.0, playing: playing)
        kept.observeVideo(rawSeconds: 100.0)
        playing.observe(.video, rawSeconds: 100.0)
        playing.observe(.audio, rawSeconds: 100.0)

        kept.swap(playing: 2, outgoing: 1, fold: &playing)

        #expect(playing.currentSeat(for: .audio) == playing.currentSeat(for: .video))
        #expect(abs(playing.alignedRawSeconds(for: .audio, rawSeconds: 100.02)
                    - playing.alignedRawSeconds(for: .video, rawSeconds: 100.02)) < 0.001)

        var lastVideoFolded = 100.0 - playing.offsetSeconds(for: .video)
        var lastAudioFolded = 100.0 - playing.offsetSeconds(for: .audio)
        var worstVideoStep = 0.0
        var worstAudioStep = 0.0
        for index in 1..<500 {
            let jump = index >= 250 ? 7.0 : 0.0
            let raw = 100.0 + Double(index) * 0.02 + jump
            playing.observe(.video, rawSeconds: raw)
            playing.observe(.audio, rawSeconds: raw)
            let vFolded = raw - playing.offsetSeconds(for: .video)
            let aFolded = raw - playing.offsetSeconds(for: .audio)
            worstVideoStep = max(worstVideoStep, abs(vFolded - lastVideoFolded))
            worstAudioStep = max(worstAudioStep, abs(aFolded - lastAudioFolded))
            lastVideoFolded = vFolded
            lastAudioFolded = aFolded
        }
        #expect(worstVideoStep < 0.1)
        #expect(worstAudioStep < 0.1)
        #expect(abs(lastVideoFolded - lastAudioFolded) < 0.1)
        #expect(abs(playing.offsetSeconds(for: .audio) - playing.offsetSeconds(for: .video)) < 0.1)
    }
}
