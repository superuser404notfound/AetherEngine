import AVFoundation
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import AetherEngine

/// AE#1487 (jihongboo): `preferredSubtitleLanguages` did nothing on the remote-HLS bypass, where AVPlayer owns
/// the renditions and picked by the system language or not at all.
@Suite("AE#1487: subtitle languages on remote HLS", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct Issue1487RemoteHLSSubtitleLanguageTests {

    @Test("the wanted language is selected in AVPlayer, and none without a match", arguments: ["fr", "ja"])
    func picksTheLanguage(language: String) async throws {
        let origin = try await Self.makeOrigin()
        defer { origin.stop() }
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions()
        options.nativeRemoteHLS = true
        options.preferredSubtitleLanguages = [language]
        try await engine.load(url: URL(string: "http://127.0.0.1:\(origin.port)/master.m3u8")!, options: options)
        #expect(engine.loadedOptions.nativeRemoteHLS)
        // AVFoundation sometimes lists a caption option of its own next to the two.
        try #require(await waitUntil { engine.subtitleTracks.count >= 2 && engine.isSessionReady })
        let french = engine.subtitleTracks.first { $0.language?.hasPrefix("fr") == true }?.id
        try #require(french != nil)

        if language == "fr" {
            #expect(await waitUntil { engine.activeSubtitleTrackIndex == french })
            let item = try #require(engine.currentAVPlayer?.currentItem)
            let group = try #require(try await item.asset.loadMediaSelectionGroup(for: .legible))
            #expect(await waitUntil {
                item.currentMediaSelection.selectedMediaOption(in: group)?.extendedLanguageTag == "fr"
            })
        } else {
            try await Task.sleep(for: .milliseconds(500))
            #expect(engine.activeSubtitleTrackIndex != french)
        }
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<600 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    // MARK: - A master with one video and two WebVTT renditions

    private static func makeOrigin() async throws -> ScriptedOriginServer {
        let segments = try await videoSegments()
        var files: [String: Data] = [:]
        files["/master.m3u8"] = Data("""
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=YES,URI="en.m3u8"
            #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="French",LANGUAGE="fr",DEFAULT=NO,AUTOSELECT=YES,URI="fr.m3u8"
            #EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=128x72,SUBTITLES="subs"
            video.m3u8

            """.utf8)
        var video = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:2\n#EXT-X-PLAYLIST-TYPE:VOD\n"
            + "#EXT-X-MAP:URI=\"init.mp4\"\n"
        files["/init.mp4"] = segments.initialization
        for (index, media) in segments.media.enumerated() {
            video += "#EXTINF:1.0,\nseg\(index).m4s\n"
            files["/seg\(index).m4s"] = media
        }
        files["/video.m3u8"] = Data((video + "#EXT-X-ENDLIST\n").utf8)
        for language in ["en", "fr"] {
            files["/\(language).m3u8"] = Data(("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:4\n"
                + "#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:4.0,\n\(language).vtt\n#EXT-X-ENDLIST\n").utf8)
            files["/\(language).vtt"] = Data("WEBVTT\n\n00:00.000 --> 00:04.000\n\(language)\n".utf8)
        }
        let served = files
        return try #require(ScriptedOriginServer { request in
            guard let body = served[request.path] else {
                return .init(status: 404, declaredLength: 0)
            }
            return .init(declaredLength: Int64(body.count), body: body)
        })
    }

    private final class SegmentCollector: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var initialization = Data()
        private var media: [Data] = []
        var result: (initialization: Data, media: [Data]) { lock.withLock { (initialization, media) } }

        func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data,
                         segmentType: AVAssetSegmentType) {
            lock.withLock {
                if segmentType == .initialization { initialization = segmentData } else { media.append(segmentData) }
            }
        }
    }

    private static func videoSegments() async throws -> (initialization: Data, media: [Data]) {
        let collector = SegmentCollector()
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        writer.delegate = collector
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 72,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 25,
                                              AVVideoAllowFrameReorderingKey: false],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 128, kCVPixelBufferHeightKey as String: 72,
        ])
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(adaptor.pixelBufferPool)
        for frame in 0..<100 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            adaptor.append(try #require(buffer), withPresentationTime: CMTime(value: Int64(frame), timescale: 25))
        }
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
        return collector.result
    }
}
