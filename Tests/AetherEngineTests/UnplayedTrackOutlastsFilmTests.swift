import AetherLibavutil
import Foundation
import Testing
@testable import AetherEngine

private func fixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures").appendingPathComponent(name)
}

/// The plan used to run to the end of the longer track, and playback hung at the film's last frame.
@Suite("An unplayed track that outlasts the film", .serialized, .timeLimit(.minutes(3)))
struct UnplayedTrackOutlastsFilmTests {
    private static let ms = AVRational(num: 1, den: 1000)
    /// A 2960 s film whose last keyframe is at 2957 s, in a container that runs to 3490 s.
    private static let index = (0...295).map { Int64($0) * 10_000 } + [2_957_000]

    private static func played(
        video: Double? = 2960, audio: Double? = 2960.005, audioStart: Double = 0, playsAudio: Bool = true,
        container: Double = 3490, keyframes: [Int64] = index
    ) -> Double? {
        HLSVideoEngine.playedTracksDuration(
            video: video.map { .init(start: 0, seconds: $0) },
            audio: audio.map { .init(start: audioStart, seconds: $0) }, playsAudio: playsAudio, containerSeconds: container,
            keyframes: keyframes, videoTimeBase: ms)
    }

    @Test("the plan ends with the played tracks")
    func endsWithPlayedTracks() {
        #expect(Self.played() == 2960.005)
        #expect(Self.played(audio: nil, playsAudio: false) == 2960)
    }

    @Test("the container's duration stays when the file does not prove a shorter one")
    func keepsContainerDuration() {
        // The long track is the one being played.
        #expect(Self.played(audio: 3490) == nil)
        // The played audio starts late, so its length is not where it ends.
        #expect(Self.played(audioStart: 30) == nil)
        #expect(Self.played(audioStart: 0.1) == 2960.005)
        // A track without a stated length.
        #expect(Self.played(video: nil) == nil)
        #expect(Self.played(audio: nil) == nil)
        // An index that stops early, or runs past the stated length.
        #expect(Self.played(keyframes: Array(Self.index.prefix(100))) == nil)
        #expect(Self.played(video: 1400, audio: 1400) == nil)
        #expect(Self.played(video: 1400, audio: 2960.005) == nil)
        // No index, or one that already reaches the end.
        #expect(Self.played(container: 2962) == nil)
        #expect(Self.played(video: 3300, audio: 3300, container: 3300) == nil)
        #expect(Self.played(keyframes: []) == nil)
    }

    @Test("a Matroska DURATION tag")
    func durationTag() {
        #expect(Demuxer.durationTagSeconds("00:49:20.500000000") == 2960.5)
        #expect(Demuxer.durationTagSeconds("58:15") == nil)
        #expect(Demuxer.durationTagSeconds("00:99:00.0") == nil)
        #expect(Demuxer.durationTagSeconds("00:00:nan") == nil)
        #expect(Demuxer.durationTagSeconds("00:00:00.000000000") == nil)
        #expect(Demuxer.durationTagSeconds("-1:00:00.0") == nil)
    }

    @Test("a session's plan stops with the film, and with the long track when that one is picked",
          .enabled(if: FileManager.default.fileExists(atPath: fixtureURL("unplayed-audio-tail.mkv").path),
                   "run Scripts/fetch-fixtures.sh to generate the clips"),
          arguments: ["unplayed-audio-tail.mkv", "unplayed-audio-tail.mp4"])
    func sessionPlan(file: String) throws {
        func planEnd(audio: Int32?) throws -> Double {
            let engine = HLSVideoEngine(url: fixtureURL(file), dvModeAvailable: false, audioSourceStreamIndexOverride: audio)
            _ = try engine.start()
            defer { engine.stop() }
            let last = try #require(engine.segmentPlan.last)
            return last.startSeconds + last.durationSeconds
        }
        #expect(abs(try planEnd(audio: nil) - 6) < 0.2)
        #expect(abs(try planEnd(audio: 1) - 6) < 0.2)
        #expect(abs(try planEnd(audio: 2) - 70) < 0.2)
    }

    @Test("played audio that starts late keeps its tail",
          .enabled(if: FileManager.default.fileExists(atPath: fixtureURL("late-audio-tail.mp4").path),
                   "run Scripts/fetch-fixtures.sh to generate the clips"))
    func lateAudioKeepsItsTail() throws {
        let engine = HLSVideoEngine(url: fixtureURL("late-audio-tail.mp4"), dvModeAvailable: false)
        _ = try engine.start()
        defer { engine.stop() }
        let last = try #require(engine.segmentPlan.last)
        #expect(abs(last.startSeconds + last.durationSeconds - 90) < 0.5)
    }

    /// ffmpeg writes 46 s into the tag of a 6 s track that starts at 40 s.
    @Test("a late start comes off the end timestamp ffmpeg writes",
          .enabled(if: FileManager.default.fileExists(atPath: fixtureURL("unplayed-audio-tail-late.mkv").path),
                   "run Scripts/fetch-fixtures.sh to generate the clips"))
    func lateFFmpegFile() throws {
        let demuxer = Demuxer()
        try demuxer.open(url: fixtureURL("unplayed-audio-tail-late.mkv"))
        #expect(demuxer.statedTrackLength(streamIndex: demuxer.videoStreamIndex) == .init(start: 40, seconds: 6))
        demuxer.close()

        let engine = HLSVideoEngine(url: fixtureURL("unplayed-audio-tail-late.mkv"), dvModeAvailable: false)
        _ = try engine.start()
        defer { engine.stop() }
        let last = try #require(engine.segmentPlan.last)
        #expect(abs(last.startSeconds + last.durationSeconds - 6) < 0.2)
    }

    /// A file ffmpeg wrote and mkvmerge remuxed can still name ffmpeg, while the tag holds mkvmerge's length.
    @Test("nothing comes off a track with mkvmerge's statistics",
          .enabled(if: FileManager.default.fileExists(atPath: fixtureURL("unplayed-audio-tail-stats.mkv").path),
                   "run Scripts/fetch-fixtures.sh to generate the clips"))
    func lateMkvmergeRemux() throws {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: fixtureURL("unplayed-audio-tail-stats.mkv"))
        #expect(demuxer.statedTrackLength(streamIndex: demuxer.videoStreamIndex) == nil)
    }

    /// Only the first fragments are read when the plan is made, and the index and track lengths agree on those.
    @Test("a fragmented file on a forward-only source keeps the declared duration",
          .enabled(if: FileManager.default.fileExists(atPath: fixtureURL("fragmented-long.mp4").path),
                   "run Scripts/fetch-fixtures.sh to generate the clips"))
    func forwardOnlyFragmentsKeepTheDuration() throws {
        let body = try Data(contentsOf: fixtureURL("fragmented-long.mp4"))
        let server = try #require(ScriptedOriginServer { _ in
            .init(status: 200, declaredLength: nil, close: true, body: body)
        })
        defer { server.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/fragmented-long.mp4"))
        let engine = HLSVideoEngine(url: url, dvModeAvailable: false, sequentialOrigin: true, declaredDurationSeconds: 100)
        _ = try engine.start()
        defer { engine.stop() }
        let last = try #require(engine.segmentPlan.last)
        #expect(abs(last.startSeconds + last.durationSeconds - 100) < 0.5)
    }
}
