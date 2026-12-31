import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A software live session without a ring switches its audio in place: the direct read loop keeps the
/// recent past of every audio track, and a pick starts the new track just past the clock.
@Suite("Live audio switch without a ring")
struct LiveAudioSwitchWithoutRingTests {

    private func packet(pts: Int64) -> UnsafeMutablePointer<AVPacket> {
        let packet = av_packet_alloc()!
        _ = av_new_packet(packet, 4)
        packet.pointee.pts = pts
        return packet
    }

    @Test("the backlog keeps the last seconds of a track and hands over what lies past the clock",
          .timeLimit(.minutes(3)))
    func backlogKeepsTheRecentPast() {
        let backlog = LiveSoundBacklog()
        for step in 0..<200 {
            var original: UnsafeMutablePointer<AVPacket>? = packet(pts: Int64(step))
            backlog.keep(original!, stream: 2, seconds: Double(step) * 0.1)
            av_packet_free(&original)
        }
        let window = LiveSoundBacklog.windowSeconds
        #expect(window > max(AudioLookaheadPolicy.targetLeadSeconds, SoftwarePlaybackHost.starvedVideoAudioCeilingSeconds),
                "it reaches back past the audio the loop read ahead")
        #expect(backlog.count <= Int(window / 0.1) + 1, "older packets are let go")
        #expect(backlog.packets(of: 3, from: 0).isEmpty, "a track never kept hands over nothing")

        let taken = backlog.packets(of: 2, from: 19.0)
        #expect(taken.map { $0.pointee.pts } == Array(190..<200).map(Int64.init), "from the asked time on, oldest first")
        for item in taken {
            var owned: UnsafeMutablePointer<AVPacket>? = item
            av_packet_free(&owned)
        }
        let again = backlog.packets(of: 2, from: 19.0)
        #expect(again.map { $0.pointee.pts } == Array(190..<200).map(Int64.init),
                "still there for a viewer who switches away and straight back")
        for item in again {
            var owned: UnsafeMutablePointer<AVPacket>? = item
            av_packet_free(&owned)
        }
    }

    @Test("a packet without a usable time is not kept", .timeLimit(.minutes(3)))
    func untimedPacketIsNotKept() {
        let backlog = LiveSoundBacklog()
        var original: UnsafeMutablePointer<AVPacket>? = packet(pts: 1)
        backlog.keep(original!, stream: 2, seconds: .nan)
        av_packet_free(&original)
        #expect(backlog.count == 0)
    }

    @Test("a kept packet is moved onto the folded timeline, so a switch does not queue it a seam away from the clock",
          .timeLimit(.minutes(3)))
    func keptPacketsAreFolded() throws {
        let backlog = LiveSoundBacklog()
        var original: UnsafeMutablePointer<AVPacket>? = packet(pts: 90_000 * 357)
        original?.pointee.dts = 90_000 * 357
        backlog.keep(original!, stream: 2, seconds: 10, offsetTicks: 90_000 * 347)
        #expect(original!.pointee.pts == Int64(90_000 * 357), "the caller's packet stays as it was")
        av_packet_free(&original)
        var taken = backlog.packets(of: 2, from: 9).first
        #expect(try #require(taken).pointee.pts == 90_000 * 10)
        #expect(try #require(taken).pointee.dts == 90_000 * 10)
        av_packet_free(&taken)
    }

    @Test("one packet stamped far ahead does not keep every later one", .timeLimit(.minutes(3)))
    func packetStampedAheadDoesNotHoldTheWindow() {
        let backlog = LiveSoundBacklog()
        for step in 0..<1000 {
            var original: UnsafeMutablePointer<AVPacket>? = packet(pts: Int64(step))
            backlog.keep(original!, stream: 2, seconds: step == 100 ? 5000 : Double(step) * 0.1)
            av_packet_free(&original)
        }
        #expect(backlog.count <= Int(LiveSoundBacklog.windowSeconds / 0.1) + 1)
    }

    @Test("a kept track that crosses a jump before the playing one stays continuous", arguments: [600.0, -600.0, 7.0], [0.0, 0.5])
    func keptTrackCrossesASeamFirst(jump: Double, playingLag: Double) {
        var playing = LiveTimelineFold(foldsShortForwardJumps: true), kept = LiveAlternateFolds(streams: [2])
        var last = 0.0, largestStep = 0.0
        for index in 0..<400 {
            let time = Double(index) * 0.032
            let raw = 1000 + time + (time >= 6 ? jump : 0)
            let offset = kept.offsetSeconds(for: 2, rawSeconds: raw, playing: playing)
            if index > 0 { largestStep = max(largestStep, abs(raw - offset - last)) }
            last = raw - offset
            // The picture and the playing track reach the jump later in the file.
            let behind = time - playingLag
            let behindRaw = 1000 + behind + (behind >= 6 ? jump : 0)
            playing.observe(.video, rawSeconds: behindRaw)
            kept.observeVideo(rawSeconds: behindRaw)
            playing.observe(.audio, rawSeconds: behindRaw)
        }
        #expect(largestStep < 0.2)
        let end = 1000 + 399 * 0.032 + jump
        #expect(kept.offsetSeconds(for: 2, rawSeconds: end + 0.032, playing: playing)
                == playing.offsetSeconds(for: .audio))
    }

    @MainActor
    @Test("a session that is not live switches nothing in place, so the caller rebuilds", .timeLimit(.minutes(3)))
    func onlyALiveSessionSwitchesInPlace() async throws {
        let host = SoftwarePlaybackHost()
        #expect(!host.switchesLiveAudioInPlace)
        #expect(!host.canSwitchLiveAudioInPlace(to: 1))
        if case .unavailable = await host.switchLiveAudioInPlace(to: 1) {} else {
            Issue.record("an idle host must refuse the in-place switch")
        }
        let engine = AetherEngine()
        #expect(!engine.switchesAudioInPlace, "nothing loaded")
    }

    @MainActor
    @Test("a pick away and straight back while paused still plays", .timeLimit(.minutes(3)))
    func pickAwayAndBackWhilePaused() async throws {
        let engine = AetherEngine()
        let delivered = ProbeTestBox(0)
        defer { engine.stop() }
        engine.softwareHostLoadedForTesting = { host in
            host.observeDeliveredAudioForTesting { delivered.update { $0 += 1 } }
        }
        try await engine.load(
            source: .custom(ProbeRecordingReader(data: try #require(TwoAudioTrackFixture.data)), formatHint: "matroska"),
            options: LoadOptions(isLive: true, autoplay: false, preferredDecodePath: .software))
        let host = try #require(engine.softwareHost)
        let first = try #require(engine.activeAudioTrackIndex)
        let second = try #require(engine.audioTracks.map(\.id).first { $0 != first })
        engine.play()
        try await waitFor { delivered.value >= 20 || engine.errorInfo != nil }
        engine.pause()

        // Both picks land before the read loop runs again.
        engine.selectAudioTrack(index: second)
        try await waitFor { engine.activeAudioTrackIndex == second || engine.errorInfo != nil }
        engine.selectAudioTrack(index: first)
        try await waitFor { engine.activeAudioTrackIndex == first || engine.errorInfo != nil }
        let beforePlay = delivered.value
        engine.play()
        try await waitFor(upTo: .seconds(20)) { delivered.value >= beforePlay + 8 || engine.errorInfo != nil }

        #expect(engine.errorInfo == nil)
        #expect(engine.softwareHost === host, "the session was not rebuilt")
        #expect(delivered.value >= beforePlay + 8)
    }

    /// The source holds about 48 packets per track. The loop hands over some 4 s of the first track before the
    /// pick, so the total passes one track's worth only when the second starts from its kept packets.
    ///
    /// That needs a pick in the first half of the 6 s: later, too little of the second track is left to get
    /// there, and the test waited for packets that do not exist (AE#1325). Such a round is played again.
    @MainActor
    @Test("a pick during playback switches the running session and starts the track at the clock", .timeLimit(.minutes(3)))
    func pickSwitchesTheRunningSession() async throws {
        while try await !pickInTime() {}
    }

    /// False when a busy machine let the clock run too far before the switch was in.
    @MainActor
    private func pickInTime() async throws -> Bool {
        let engine = AetherEngine()
        let delivered = ProbeTestBox(0)
        defer { engine.stop() }
        engine.softwareHostLoadedForTesting = { host in
            host.observeDeliveredAudioForTesting { delivered.update { $0 += 1 } }
        }
        try await engine.load(
            source: .custom(ProbeRecordingReader(data: try #require(TwoAudioTrackFixture.data)), formatHint: "matroska"),
            options: LoadOptions(isLive: true, autoplay: false, preferredDecodePath: .software))
        let host = try #require(engine.softwareHost)
        #expect(engine.switchesAudioInPlace)
        let first = try #require(engine.activeAudioTrackIndex)
        let second = try #require(engine.audioTracks.map(\.id).first { $0 != first })
        engine.play()
        try await waitFor { delivered.value >= 20 || engine.errorInfo != nil }

        engine.selectAudioTrack(index: second)
        try await waitFor { engine.activeAudioTrackIndex == second || engine.errorInfo != nil }
        // The running clock: the published time is only as fresh as the main actor's last turn.
        guard try engine.errorInfo != nil || #require(host.rendererSourceClock?.seconds) < 3 else { return false }
        try await waitFor { delivered.value >= 62 || engine.errorInfo != nil }

        #expect(engine.errorInfo == nil)
        #expect(engine.activeAudioTrackIndex == second)
        #expect(engine.softwareHost === host, "the session was not rebuilt")
        #expect(delivered.value >= 62)
        return true
    }
}

@Suite("Live audio pick before the clock starts")
struct LiveAudioPickBeforeTheClockTests {

    @MainActor
    @Test("an idle host neither switches once the clock starts nor waits for a clock", .timeLimit(.minutes(3)))
    func idleHostDoesNotWait() async {
        let host = SoftwarePlaybackHost()
        #expect(!host.canSwitchLiveAudioInPlaceOnceTheClockStarts(to: 1))
        #expect(await host.clockStarts(within: 0.05) == false)
    }

    @MainActor
    @Test("a cancelled wait for the clock ends at once", .timeLimit(.minutes(3)))
    func cancelledWaitEnds() async {
        let host = SoftwarePlaybackHost()
        let wait = Task { @MainActor in await host.clockStarts(within: 60) }
        wait.cancel()
        #expect(await wait.value == false)
    }
}
