import Foundation
import Testing
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// A live MPEG-TS source whose played audio stream stops while another audio stream carries on: after a
/// clock restart the next program can leave a stream out, or carry its sound on another one.
@Suite("Live audio: the played stream ends and another carries on", .timeLimit(.minutes(3)))
struct LiveAudioStreamHandoverTests {
    // MARK: The native pump

    private static func parameters(_ codec: AVCodecID, rate: Int32, channels: Int32, bitRate: Int64) -> AVCodecParameters {
        var value = AVCodecParameters()
        value.codec_id = codec
        value.sample_rate = rate
        value.ch_layout.nb_channels = channels
        value.bit_rate = bitRate
        return value
    }

    @Test("two streams the demuxer reads the same format for can stand in for each other")
    func sameFormatStreams() {
        let bound = Self.parameters(AV_CODEC_ID_AC3, rate: 48_000, channels: 6, bitRate: 384_000)
        let twin = Self.parameters(AV_CODEC_ID_AC3, rate: 48_000, channels: 6, bitRate: 384_000)
        #expect(HLSSegmentProducer.audioStreamsShareFormat(bound, twin, comparingBitRate: true))
        let stereo = Self.parameters(AV_CODEC_ID_AC3, rate: 48_000, channels: 2, bitRate: 384_000)
        #expect(!HLSSegmentProducer.audioStreamsShareFormat(bound, stereo, comparingBitRate: false))
        let aac = Self.parameters(AV_CODEC_ID_AAC, rate: 48_000, channels: 6, bitRate: 384_000)
        #expect(!HLSSegmentProducer.audioStreamsShareFormat(bound, aac, comparingBitRate: false))
    }

    @Test("a stream-copied track also needs the same bit rate, a bridged one does not")
    func bitRateCountsForStreamCopyOnly() {
        let bound = Self.parameters(AV_CODEC_ID_AAC, rate: 48_000, channels: 6, bitRate: 387_566)
        let twin = Self.parameters(AV_CODEC_ID_AAC, rate: 48_000, channels: 6, bitRate: 388_145)
        #expect(HLSSegmentProducer.audioStreamsShareFormat(bound, twin, comparingBitRate: false))
        #expect(!HLSSegmentProducer.audioStreamsShareFormat(bound, twin, comparingBitRate: true))
    }

    @Test("a stream beside the bound one takes over only behind a clock step, after seconds of delivering alone")
    func besideStreamWaitsForTheBoundOne() {
        func decision(silent: Double, packets: Int, secondChoice: Bool = false, behindStep: Bool = true) -> Bool {
            HLSSegmentProducer.audioFollowBesideDecision(boundSilentSeconds: silent, packetsSinceBound: packets,
                                                         isSecondChoice: secondChoice, boundBehindClockStep: behindStep)
        }
        // Both streams come back together after 10 s without sound: the other one's first packet is not a hand-over.
        #expect(!decision(silent: 10.1, packets: 1))
        #expect(!decision(silent: 2.0, packets: 90))
        #expect(decision(silent: 3.1, packets: 140))
        // Without a step the bound stream is only pausing, whatever the other one is.
        #expect(!decision(silent: 30, packets: 900, behindStep: false))
        #expect(!decision(silent: 30, packets: 900, secondChoice: true, behindStep: false))
        // Another language or an audio description lets a better one go first.
        #expect(!decision(silent: 3.5, packets: 160, secondChoice: true))
        #expect(decision(silent: 4.1, packets: 190, secondChoice: true))
    }

    @Test("the track goes back to the chosen stream when it delivers steadily or followed a step the stand-in did not")
    func returnToTheChosenStream() {
        #expect(!HLSSegmentProducer.audioReturnDecision(chosenPackets: 20, packetsSinceBound: 1, boundBehindClockStep: false))
        #expect(!HLSSegmentProducer.audioReturnDecision(chosenPackets: 20, packetsSinceBound: 20, boundBehindClockStep: false))
        #expect(HLSSegmentProducer.audioReturnDecision(chosenPackets: 48, packetsSinceBound: 1, boundBehindClockStep: false))
        #expect(HLSSegmentProducer.audioReturnDecision(chosenPackets: 8, packetsSinceBound: 8, boundBehindClockStep: true))
        #expect(!HLSSegmentProducer.audioReturnDecision(chosenPackets: 7, packetsSinceBound: 7, boundBehindClockStep: true))
    }

    private final class Moves: @unchecked Sendable {
        private let lock = NSLock()
        private var _moves: [Int32] = []
        private var _done = false
        func add(_ stream: Int32) { lock.withLock { _moves.append(stream) } }
        func finish() { lock.withLock { _done = true } }
        var moves: [Int32] { lock.withLock { _moves } }
        var isDone: Bool { lock.withLock { _done } }
    }

    /// Runs the native pump over a source that is played from its second audio stream, and returns where the track
    /// went without a pick.
    private func moves(over source: [UInt8], announced: Bool = false) async throws -> (moves: [Int32], first: Int32, chosen: Int32) {
        let demuxer = Demuxer()
        try demuxer.open(reader: ProbeRecordingReader(data: Data(source)), formatHint: "mpegts", isLive: true)
        defer { demuxer.close() }
        let streams = demuxer.audioTrackInfos().map { Int32($0.id) }.sorted()
        let first = try #require(streams.first), chosen = try #require(streams.last)
        let video = try #require(demuxer.stream(at: demuxer.videoStreamIndex)), sound = try #require(demuxer.stream(at: chosen))
        // A session writes the AudioSpecificConfig of its ADTS track first: AAC-LC, 44.1 kHz, stereo.
        var format = avcodec_parameters_alloc()
        defer { avcodec_parameters_free(&format) }
        let parameters = try #require(format)
        #expect(avcodec_parameters_copy(parameters, sound.pointee.codecpar) >= 0)
        av_free(parameters.pointee.extradata)
        let config = try #require(av_mallocz(2 + Int(AV_INPUT_BUFFER_PADDING_SIZE))).assumingMemoryBound(to: UInt8.self)
        (config[0], config[1]) = (0x12, 0x10)
        parameters.pointee.extradata = config
        parameters.pointee.extradata_size = 2
        let cache = SegmentCache(forwardWindow: 64, backwardWindow: 64)
        defer { cache.close() }
        let producer = HLSSegmentProducer(
            demuxer: demuxer, videoStreamIndex: demuxer.videoStreamIndex,
            video: .init(codecpar: UnsafePointer(video.pointee.codecpar), timeBase: video.pointee.time_base, codecTagOverride: "avc1"),
            audio: .init(codecpar: UnsafePointer(parameters), timeBase: sound.pointee.time_base,
                         sourceStreamIndex: chosen, inputTimeBase: sound.pointee.time_base,
                         sourceTimeBase: sound.pointee.time_base, bridge: nil, stripAacAdts: true),
            cache: cache, targetSegmentDurationSeconds: 1, videoFallbackDurationPts: 3_600, desiredFirstVideoTfdtPts: 0,
            segmentBoundaries: [], isLive: true, bufferAheadSegments: 64)
        let found = Moves()
        producer.sourceAnnouncesDiscontinuities = announced
        producer.onLiveAudioStreamChanged = { stream, _ in found.add(stream) }
        producer.onLiveSegmentFinalized = { _, _, _, _ in }
        producer.onPumpFinished = { _ in found.finish() }
        producer.start()
        try await waitFor { found.isDone }
        return (found.moves, first, chosen)
    }

    @Test("the native track leaves its stream for an ad that has only the other one, and goes back behind it")
    func adWithoutTheChosenStream() async throws {
        let source = try LiveAudioProgramFixture.program(audio: [257, 258], mark: 0x10)
            + LiveAudioProgramFixture.program(audio: [257], mark: 0x30)
            + LiveAudioProgramFixture.program(audio: [257, 258], mark: 0x50)
        let result = try await moves(over: source)
        #expect(result.moves == [result.first, result.chosen])
    }

    @Test("a stream that pauses for 15 s without a clock step keeps the native track")
    func pauseKeepsTheTrack() async throws {
        let source = try LiveAudioProgramFixture.program(audio: [257, 258], mark: 0x10, silent: (258, 8, 23))
        #expect(try await moves(over: source).moves.isEmpty)
    }

    @Test("ads in a row, each without the chosen stream, do not push bridged sound back")
    func bridgedSoundAcrossAds() async throws {
        var programs: [[UInt8]] = []
        for (k, audio) in [[257, 258], [257], [257, 258], [257], [257, 258]].enumerated() {
            // The sound of each program ends a second before its picture, so there is a gap for the bridge to jump over.
            programs.append(try LiveAudioProgramFixture.program(audio: audio, mark: UInt8(k * 2 + 1) << 4, soundUntil: 32.4))
        }
        let late = try await BridgeClockProbe.drift(over: programs)
        #expect(late.allSatisfy { abs($0) < 0.024 }, "\(late)")
    }

    @Test("bridged sound keeps its place when the chosen stream returns in the middle of a program", arguments: [257, 258])
    func bridgedReturnWithoutAStep(late pid: Int) async throws {
        // The two streams are muxed three packets of 0.33 s apart, so the move leaves a hole or an overlap of that length.
        let programs = [
            try LiveAudioProgramFixture.program(audio: [257, 258], mark: 0x10, soundUntil: 32.4),
            try LiveAudioProgramFixture.program(audio: [257, 258], mark: 0x30, silent: (258, 0, 16), soundUntil: 32.4,
                                                lag: (pid, 3)),
        ]
        let late = try await BridgeClockProbe.drift(over: programs)
        #expect(late.allSatisfy { abs($0) < 0.024 }, "\(late)")
    }

    @Test("behind a step back of a few seconds another stream stands in, and in time", arguments: [28, 29, 30])
    func shortStepBack(later: Int) async throws {
        // The first program ends at 33.4 s and the next one starts at 1.4 s plus `later`.
        let ad = try LiveAudioProgramFixture.program(audio: [257], mark: 0x30, later: later)
        let first = try LiveAudioProgramFixture.program(audio: [257, 258], mark: 0x10, soundUntil: 32.4)
        let result = try await moves(over: first + ad)
        #expect(result.moves == [result.first])
        let late = try await BridgeClockProbe.drift(over: [first, ad])
        #expect(late.allSatisfy { abs($0) < 0.024 }, "\(late)")
    }

    @Test("a packet of the old program behind a short step does not count as having followed it")
    func oldSoundBehindAShortStep() {
        #expect(HLSSegmentProducer.nextToThePictureSeconds(behindStepOf: 5) == 2.5)
        #expect(HLSSegmentProducer.nextToThePictureSeconds(behindStepOf: 32) == 10)
        #expect(HLSSegmentProducer.nextToThePictureSeconds(behindStepOf: .infinity) == 10)
    }

    @Test("a pause across the end of libavformat's wrap correction keeps the native track")
    func pauseAcrossTheEndOfTheWrapCorrection() async throws {
        // The session opens at 66.4 s, so libavformat lifts the program behind it, which starts at 1.4 s, by one 33-bit
        // wrap, and takes that back at 6.4 s. The chosen stream follows the restart and pauses from 5 s to 20 s.
        let source = try LiveAudioProgramFixture.program(audio: [257, 258], mark: 0x10, later: 65)
            + LiveAudioProgramFixture.program(audio: [257, 258], mark: 0x30, silent: (258, 5, 20))
        #expect(try await moves(over: source).moves.isEmpty)
    }

    @Test("a producer that replaces another one knows that the chosen stream is behind a clock step")
    func stepIsCarriedOver() {
        let state = LiveChosenAudioState()
        #expect(state.carried == (false, false))
        state.noteDelivered()
        state.noteStep()
        #expect(state.carried == (true, true))
        state.noteStepFollowed()
        #expect(state.carried == (true, false))
    }

    @Test("a stream that stands in is published, and the choice is kept beside it")
    @MainActor
    func standInKeepsTheChoice() throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        func track(_ id: Int) -> TrackInfo {
            TrackInfo(id: id, name: "a\(id)", codec: "aac", language: nil, channels: 2, isDefault: id == 1)
        }
        engine.audioTracks = [track(1), track(2)]
        engine.activeAudioTrackIndex = 2
        engine.noteLiveAudioStreamChanged(to: 5, chosen: 2, tracks: [track(1), track(2), track(5)])
        #expect(engine.activeAudioTrackIndex == 5)
        #expect(engine.audioTracks.map(\.id) == [1, 2, 5])
        #expect(engine.chosenAudioTrackIndex == 2)
        // A rebuild meanwhile opens the choice.
        #expect(engine.consumeReloadSelection().audioTrackIndex == 2)
        engine.noteLiveAudioStreamChanged(to: 2, chosen: 2, tracks: [])
        #expect(engine.activeAudioTrackIndex == 2)
        #expect(engine.liveAudioStandInFor == nil)
    }

    @Test("the pump gives the session back only when the bound stream is gone and sound exists elsewhere")
    func pumpGivesTheSessionBack() {
        func decision(delivered: Bool = true, behindStep: Bool = true, silent: Double, others: Int) -> Bool {
            HLSSegmentProducer.audioLostDecision(boundDelivered: delivered, boundBehindClockStep: behindStep,
                                                 boundSilentSeconds: silent, otherAudioPackets: others)
        }
        #expect(decision(silent: 5.2, others: 60))
        #expect(!decision(silent: 4.0, others: 600))
        #expect(!decision(silent: 30, others: 3))
        #expect(!decision(delivered: false, silent: 30, others: 600))
        // Without a clock step the bound stream is only pausing.
        #expect(!decision(behindStep: false, silent: 30, others: 600))
    }
}
