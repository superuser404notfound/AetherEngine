import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A software live session whose played audio stream stops while another audio stream carries on: after a
/// clock restart the next program can leave a stream out, or carry its sound on another one.
@Suite("Software live audio: the played stream ends and another carries on", .timeLimit(.minutes(3)))
struct SoftwareLiveAudioHandoverTests {
    private func track(_ id: Int, _ codec: String, _ language: String?, _ channels: Int) -> TrackInfo {
        TrackInfo(id: id, name: "a\(id)", codec: codec, language: language, channels: channels, isDefault: id == 1)
    }

    /// Fills a presence with 25 pictures a second from 100 s on, on a source clock that reads 5000 s there and starts
    /// again at 10 s behind each of `steps`. Stream 1 is the chosen one, stream 2 carries on. Each has two packets with
    /// a picture where its closure says so.
    private func presence(until end: Double, steps: [Double] = [], chosen: (Double) -> Bool,
                          other: (Double) -> Bool = { _ in true }) -> LiveAudioPresence {
        let presence = LiveAudioPresence()
        var clock = 4_900.0
        for i in 0..<Int((end - 100) * 25) {
            let t = 100 + Double(i) * 0.04
            if steps.contains(where: { abs($0 - t) < 0.02 }) {
                presence.videoClockStepped(by: 10 - (t + clock), atSeconds: t)
                clock = 10 - t
            }
            presence.video(atSeconds: t, raw: t + clock)
            for _ in 0..<2 {
                if chosen(t) { presence.audio(1, raw: t + clock) }
                if other(t) { presence.audio(2, raw: t + clock) }
            }
        }
        return presence
    }

    private func answer(_ presence: LiveAudioPresence, at position: Double, chosen: Int32 = 1) -> LiveAudioPresence.Answer {
        presence.answer(chosen: chosen, at: position) { $0 }
    }

    @Test("an ad without the chosen stream gets the other one, wherever the viewer meets it")
    func adIsKnownAfterItWasRead() {
        // The reader is long past the ad, which runs from 120 s to 150 s.
        let read = presence(until: 200, steps: [120, 150], chosen: { $0 < 119.1 || $0 > 150.1 })
        let standIn = LiveAudioPresence.Answer.standIn(streams: [2], program: 1)
        #expect(answer(read, at: 110) == .chosen)
        // It leaves where the old sound ends, or as much earlier as the session asks for.
        #expect(answer(read, at: 118.5) == .chosen)
        #expect(read.answer(chosen: 1, at: 118.5, lead: 2) { $0 } == standIn)
        #expect(read.answer(chosen: 1, at: 112, lead: 2) { $0 } == .chosen)
        #expect(answer(read, at: 119.5) == standIn)
        #expect(answer(read, at: 135) == standIn)
        #expect(answer(read, at: 149) == standIn)
        #expect(answer(read, at: 160) == .chosen)
        // Seeking back into it, and before it, says the same again.
        #expect(answer(read, at: 135) == standIn)
        #expect(answer(read, at: 105) == .chosen)
        // Another choice has its own answer from the same history.
        #expect(answer(read, at: 135, chosen: 2) == .chosen)
    }

    @Test("the end of the old sound is the time it carries, not where it was read")
    func soundIsReadBehindThePicture() {
        let presence = LiveAudioPresence()
        for i in 0..<100 {
            let t = Double(i) * 0.04
            presence.video(atSeconds: t, raw: 5_000 + t)
            presence.audio(1, raw: 5_000 + t - 0.9)
        }
        presence.videoClockStepped(by: -4_000, atSeconds: 4)
        for i in 0..<200 {
            let t = 4 + Double(i) * 0.04
            presence.video(atSeconds: t, raw: 1_000 + t)
            presence.audio(2, raw: 1_000 + t)
        }
        #expect(answer(presence, at: 3) == .chosen)
        #expect(answer(presence, at: 3.1) == .standIn(streams: [2], program: 1))
    }

    @Test("chosen audio stays present after a real +100 s video clock step when clocks opened 364.5 s apart")
    func chosenAudioStaysPresentAfterRealStepWhenClocksOpenedApart() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        let presence = LiveAudioPresence()
        for i in 0..<250 {
            let t = Double(i) * 0.04
            let step = t >= 5.0 ? 100.0 : 0.0
            let vRaw = 2_700.0 + t + step
            let aRaw = 2_335.5 + t + step
            if let seam = fold.observe(.video, rawSeconds: vRaw),
               seam.stream == .video, !seam.takenBack, !seam.isInitialAlignment,
               abs(seam.deltaSeconds) >= LiveTimelineFold.thresholdSeconds {
                presence.videoClockStepped(by: seam.deltaSeconds, atSeconds: seam.rawSeconds - seam.offsetSeconds)
            }
            fold.observe(.audio, rawSeconds: aRaw)
            let vAligned = fold.alignedRawSeconds(for: .video, rawSeconds: vRaw)
            let aAligned = fold.alignedRawSeconds(for: .audio, rawSeconds: aRaw)
            presence.video(atSeconds: vRaw - fold.offsetSeconds(for: .video), raw: vAligned)
            presence.audio(1, raw: aAligned)
            presence.audio(2, raw: vAligned)
        }
        #expect(answer(presence, at: 2_709.0, chosen: 1) == .chosen)
    }

    @Test("a stream that comes back in the middle of a program takes over there")
    func returnWithoutAStep() {
        let read = presence(until: 180, steps: [120], chosen: { $0 < 120 || $0 > 140 })
        #expect(answer(read, at: 139) == .standIn(streams: [2], program: 1))
        #expect(answer(read, at: 141) == .chosen)
    }

    @Test("a pause without a clock step is no absence, however long it is")
    func pauseIsNoAbsence() {
        #expect(answer(presence(until: 180, chosen: { $0 < 110 }), at: 170) == .chosen)
        // The stream followed the step and went silent later.
        #expect(answer(presence(until: 180, steps: [120], chosen: { $0 < 120 || ($0 > 120.2 && $0 < 123) }), at: 170) == .chosen)
        // It paused before the step and is back a second behind it.
        let across = presence(until: 180, steps: [120], chosen: { $0 < 110 || $0 > 121 })
        #expect(answer(across, at: 119) == .chosen)
        #expect(answer(across, at: 122) == .chosen)
    }

    @Test("sound of the old program that trails the picture across the step does not count as following it",
          arguments: [0.1, 0.5, 0.9, 3.0])
    func trailingSound(behind: Double) {
        let presence = LiveAudioPresence()
        for i in 0..<100 {
            presence.video(atSeconds: Double(i) * 0.04, raw: 5_000 + Double(i) * 0.04)
            for stream: Int32 in [1, 2] { presence.audio(stream, raw: 5_000 + Double(i) * 0.04) }
        }
        presence.videoClockStepped(by: 10 - 5_004, atSeconds: 4)
        for i in 0..<200 {
            presence.video(atSeconds: 4 + Double(i) * 0.04, raw: 10 + Double(i) * 0.04)
            // A whole run of them, so only the clock they carry can tell.
            if i < 60 { presence.audio(1, raw: 5_004 - behind + Double(i) * 0.001) }
            presence.audio(2, raw: 10 + Double(i) * 0.04)
        }
        #expect(answer(presence, at: 8) == .standIn(streams: [2], program: 1))
    }

    @Test("what was just read is not judged yet, and a source without other sound has nothing to move to")
    func notKnown() {
        #expect(answer(presence(until: 122, steps: [120], chosen: { $0 < 120 }), at: 121) == .unknown)
        #expect(answer(presence(until: 180, steps: [120], chosen: { $0 < 120 }, other: { $0 < 120 }), at: 150) == .unknown)
        // A stream that never delivered was never there to be missed.
        #expect(answer(presence(until: 180, steps: [120], chosen: { _ in false }), at: 150) == .chosen)
    }

    @Test("a step by a whole 33-bit wrap is libavformat's own and starts no program")
    func wrapIsNoProgram() {
        let presence = LiveAudioPresence()
        presence.videoClockStepped(by: -Double(1 << 33) / 90_000, atSeconds: 5)
        #expect(answer(presence, at: 9) == .chosen)
        // The same with a short step on top.
        presence.videoClockStepped(by: -Double(1 << 33) / 90_000 + 5, atSeconds: 5)
        #expect(answer(presence, at: 9) == .chosen)
        let stepped = self.presence(until: 180, steps: [120], chosen: { $0 < 120 })
        #expect(answer(stepped, at: 150) == .standIn(streams: [2], program: 1))
    }

    @Test("a chosen stream with few and long packets is present, also when it starts late or its program is short")
    func longPackets() {
        // 32 packets a second, as AC-3 has them.
        func ac3(_ t: Double) -> Bool { Int((t * 25).rounded()) % 25 < 16 }
        let late = presence(until: 160, steps: [120], chosen: { ($0 < 120 || $0 > 122) && ac3($0) })
        #expect(answer(late, at: 130) == .chosen)
        // Read just far enough to have 3 s of picture: it began in time and is not judged absent.
        let growing = presence(until: 123.2, steps: [120], chosen: { ($0 < 120 || $0 > 122.5) && ac3($0) })
        #expect(answer(growing, at: 121) == .unknown)
        let short = presence(until: 160, steps: [120, 120.8], chosen: { ac3($0) })
        #expect(answer(short, at: 120.4) == .chosen)
    }

    @Test("every program has a number of its own, however long the session is")
    func programNumbers() {
        let read = LiveAudioPresence()
        for i in 0..<(600 * 15) {
            let t = Double(i), program = i / 15
            if program > 0, i % 15 == 0 { read.videoClockStepped(by: -1_000, atSeconds: t) }
            let raw = t - Double(program) * 1_000 + 1_000_000
            read.video(atSeconds: t, raw: raw)
            if program == 0 { read.audio(1, raw: raw) }
            read.audio(2, raw: raw)
        }
        #expect(answer(read, at: 599 * 15 + 10) == .standIn(streams: [2], program: 599))
    }

    @Test("the successor is the same language first, then the same format, then the earliest")
    func successor() {
        let active = track(1, "aac", "eng", 6)
        let tracks = [active, track(2, "aac", "spa", 6), track(3, "ac3", "eng", 2), track(4, "aac", "eng", 6)]
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2, 3, 4]) == 4)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2, 3]) == 3)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2]) == 2)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [9]) == nil)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [1]) == nil)
    }

    @Test("an untagged track is not the played language, and an audio description comes after the plain sound")
    func successorKnowsItsTags() {
        let active = track(1, "aac", "eng", 2)
        let described = TrackInfo(id: 2, name: "a2", codec: "aac", language: "eng", channels: 2, isDefault: false,
                                  isVisualImpaired: true)
        let tracks = [active, described, track(3, "aac", nil, 2), track(4, "ac3", "eng", 6)]
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2, 3, 4]) == 4)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2, 3]) == 2)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [3]) == 3)
    }

    @Test("an audio stream the source adds after the open is found once, and nothing else is")
    func lateStreamIsFound() throws {
        let source = try LiveAudioProgramFixture.program(audio: [257], mark: 0x10)
            + LiveAudioProgramFixture.program(audio: [259], mark: 0x30)
        let demuxer = Demuxer()
        try demuxer.open(reader: ProbeRecordingReader(data: Data(source)), formatHint: "mpegts", isLive: true)
        defer { demuxer.close() }
        let played = demuxer.audioStreamIndex, video = demuxer.videoStreamIndex
        var kept = SoftwarePlaybackHost.alternateAudioStreams(of: demuxer, reference: played)
        #expect(kept.isEmpty)
        var found: [Int32] = [], times: [Int64] = []
        var filled = LateAudioTimestamps()
        while let packet = try demuxer.readPacket() {
            let stream = packet.pointee.stream_index
            if let timeBase = SoftwarePlaybackHost.lateAudioTimeBase(of: stream, played: played, videoStreamIndex: video,
                                                                     kept: kept, demuxer: demuxer) {
                #expect(abs(timeBase - 1.0 / 90_000) < 1e-9)
                kept[stream] = timeBase
                found.append(stream)
                filled.add(stream, timeBaseSeconds: timeBase)
            }
            filled.fill(packet)
            if stream == found.first { times.append(packet.pointee.pts) }
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&owned)
        }
        #expect(found.count == 1)
        #expect(demuxer.audioTrackInfos().contains { Int32($0.id) == found.first })
        // Every frame has a time, one after the other: 1024 samples at 44.1 kHz are 2090 ticks.
        #expect(times.count > 1_000)
        #expect(zip(times, times.dropFirst()).allSatisfy { abs($1 - $0 - 2_090) <= 5 })
    }

    @Test("a fresh session is asked for once per program, and never sooner than the spacing allows")
    @MainActor
    func requestsAreSpaced() throws {
        let engine = AetherEngine()
        defer { engine.stop() }
        let host = SoftwarePlaybackHost()
        host.liveReplayContext.chosenAudioStream = 1
        var requests = 0
        let subscription = engine.liveSourceReset.sink { _ in requests += 1 }
        defer { subscription.cancel() }
        engine.handleLiveAudioAnswer(.standIn(streams: [7], program: 1), host: host)
        #expect(requests == 1)
        engine.handleLiveAudioAnswer(.standIn(streams: [7], program: 1), host: host)
        engine.handleLiveAudioAnswer(.standIn(streams: [7], program: 2), host: host)
        #expect(requests == 1)
        #expect(engine.liveAudioAskedForProgram == 1)
        #expect(engine.liveAudioRefused.program == 2)
        #expect(!engine.liveAudioLossSpacing.mayAsk())
    }

    @Test("a pick under way and a move that just failed hold the engine back, and the host asks again")
    @MainActor
    func movesWait() async throws {
        let engine = AetherEngine()
        defer { engine.stop() }
        let host = SoftwarePlaybackHost()
        engine.softwareHost = host
        host.liveReplayContext.chosenAudioStream = 1
        engine.liveAudioMoveFailedAt = ProcessInfo.processInfo.systemUptime
        engine.handleLiveAudioAnswer(.chosen, host: host)
        #expect(engine.audioSelectionTask == nil)
        engine.liveAudioMoveFailedAt = nil
        engine.handleLiveAudioAnswer(.chosen, host: host)
        // This host has no session, so the move fails, and that is remembered.
        await (try #require(engine.audioSelectionTask)).value
        #expect(engine.liveAudioMoveFailedAt != nil)
        #expect(engine.audioSelectionTask == nil)
        #expect(engine.liveAudioStandInFor == nil)
    }

    @Test("the host asks until the right stream plays, and stops with the session")
    @MainActor
    func hostAsksAgain() async throws {
        var host: SoftwarePlaybackHost? = SoftwarePlaybackHost()
        weak let released = host
        var answers: [LiveAudioPresence.Answer] = []
        host?.onLiveAudioAnswer = { answers.append($0) }
        host?.liveReplayContext.chosenAudioStream = 1
        // A session that has not started is at 0 s. The source left stream 1 out from -10 s on.
        let presence = try #require(host?.liveAudioPresence)
        for i in 0..<500 {
            let t = -20 + Double(i) * 0.04
            if i == 250 { presence.videoClockStepped(by: -4_000, atSeconds: t) }
            let raw = t + (i < 250 ? 5_000 : 1_000)
            presence.video(atSeconds: t, raw: raw)
            for _ in 0..<2 { presence.audio(2, raw: raw) }
            if i < 250 { presence.audio(1, raw: raw) }
        }
        host?.startLiveAudioCheck()
        try await waitFor { answers.count >= 3 }
        #expect(Set(answers.map { "\($0)" }).count == 1)
        #expect(answers.first == .standIn(streams: [2], program: 1))
        host = nil
        try await waitFor { released == nil }
        #expect(released == nil)
    }

    @Test("requests are further apart than the 20 s in which a host refuses the next one")
    func spacingLeavesRoom() {
        #expect(LiveAudioLossSpacing.seconds >= 25)
    }

    @Test("the spacing says how long is left")
    func spacing() {
        let spacing = LiveAudioLossSpacing()
        #expect(spacing.secondsUntilMayAsk(now: 100) == 0)
        spacing.noteAsked(now: 100)
        #expect(spacing.secondsUntilMayAsk(now: 105) == LiveAudioLossSpacing.seconds - 5)
        #expect(!spacing.mayAsk(now: 105))
        #expect(spacing.secondsUntilMayAsk(now: 100 + LiveAudioLossSpacing.seconds) == 0)
        #expect(spacing.mayAsk(now: 100 + LiveAudioLossSpacing.seconds))
    }
}
