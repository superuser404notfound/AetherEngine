import AetherLibavcodec
import AetherLibavformat
import Foundation
import Testing
@testable import AetherEngine

@Suite("Live demuxer probe budget", .timeLimit(.minutes(3)))
struct LiveDemuxerProbeBudgetTests {

    @Test("playback profile keeps 50 MiB / 60 s and leaves fpsProbeSize unset")
    func playbackProfileRemainsUnchanged() {
        let playback = DemuxerOpenProfile.playback
        #expect(playback.probesize == 50 * 1024 * 1024)
        #expect(playback.maxAnalyzeDuration == 60 * 1_000_000)
        #expect(playback.fpsProbeSize == nil)
        #expect(playback.skipStreamInfo == false)
    }

    @Test("Live video has mid-GOP headroom; audio-only HLS ingest keeps the tighter budget")
    func livePlaybackProfileBoundsAndInvariants() {
        let live = DemuxerOpenProfile.livePlayback
        let liveHLSAudio = DemuxerOpenProfile.liveHLSAudioIngest
        let playback = DemuxerOpenProfile.playback

        // Live video, including HLS, keeps enough ceiling for 10 s GOPs and 6 s late PMTs.
        #expect(live.probesize == 50 * 1024 * 1024)
        #expect(live.maxAnalyzeDuration == 15 * 1_000_000)
        #expect(live.fpsProbeSize == 6)
        #expect(live.skipStreamInfo == false)

        #expect(liveHLSAudio.probesize == 8 * 1024 * 1024)
        #expect(liveHLSAudio.maxAnalyzeDuration == 5 * 1_000_000)
        #expect(liveHLSAudio.fpsProbeSize == 6)
        #expect(liveHLSAudio.skipStreamInfo == false)

        // maxAnalyzeDuration is in microseconds (AV_TIME_BASE = 1_000_000); releaseAfterNanoseconds is in ns.
        #expect(UInt64(live.maxAnalyzeDuration) * 1_000 > TransportStreamHeaderWait.releaseAfterNanoseconds)
        #expect(UInt64(liveHLSAudio.maxAnalyzeDuration) * 1_000 > TransportStreamHeaderWait.releaseAfterNanoseconds)

        // AVIO tuning stays identical to .playback on both live profiles.
        for candidate in [live, liveHLSAudio] {
            #expect(candidate.avioPrefetch == playback.avioPrefetch)
            #expect(candidate.avioChunkSize == playback.avioChunkSize)
            #expect(candidate.avioRequestTimeout == playback.avioRequestTimeout)
            #expect(candidate.avioMaxRetries == playback.avioMaxRetries)
        }
    }

    @Test("playbackOpenProfile selects .playback for VOD, .livePlayback for live, and .liveHLSAudioIngest for audio-only live HLS")
    @MainActor
    func playbackOpenProfileSelectsByLiveAndAudioOnly() throws {
        let engine = try AetherEngine()

        var vodOptions = LoadOptions()
        vodOptions.isLive = false
        let vodProfile = engine.playbackOpenProfile(options: vodOptions)
        #expect(vodProfile.probesize == DemuxerOpenProfile.playback.probesize)
        #expect(vodProfile.maxAnalyzeDuration == DemuxerOpenProfile.playback.maxAnalyzeDuration)
        #expect(vodProfile.fpsProbeSize == nil)

        var liveOptions = LoadOptions()
        liveOptions.isLive = true
        let liveProfile = engine.playbackOpenProfile(options: liveOptions)
        #expect(liveProfile.probesize == DemuxerOpenProfile.livePlayback.probesize)
        #expect(liveProfile.maxAnalyzeDuration == DemuxerOpenProfile.livePlayback.maxAnalyzeDuration)
        #expect(liveProfile.fpsProbeSize == 6)

        // Raw-URL live audioOnly (without HLSLiveIngestReader) keeps .livePlayback (50 MiB / 15 s).
        var rawLiveAudio = LoadOptions()
        rawLiveAudio.isLive = true
        rawLiveAudio.audioOnly = true
        let rawAudioProfile = engine.playbackOpenProfile(options: rawLiveAudio)
        #expect(rawAudioProfile.probesize == DemuxerOpenProfile.livePlayback.probesize)
        #expect(rawAudioProfile.maxAnalyzeDuration == DemuxerOpenProfile.livePlayback.maxAnalyzeDuration)
        #expect(rawAudioProfile.fpsProbeSize == 6)

        // HLSLiveIngestReader live audioOnly selects .liveHLSAudioIngest (8 MiB / 5 s).
        let hlsReader = HLSLiveIngestReader(playlistURL: URL(string: "http://127.0.0.1:9/audio.m3u8")!)
        defer { hlsReader.close() }
        let hlsAudioProfile = engine.playbackOpenProfile(options: rawLiveAudio, reader: hlsReader)
        #expect(hlsAudioProfile.probesize == DemuxerOpenProfile.liveHLSAudioIngest.probesize)
        #expect(hlsAudioProfile.maxAnalyzeDuration == DemuxerOpenProfile.liveHLSAudioIngest.maxAnalyzeDuration)
        #expect(hlsAudioProfile.fpsProbeSize == 6)
    }

    @Test("playbackOpenProfile honors explicit probesize and maxAnalyzeDuration overrides on live and VOD")
    @MainActor
    func playbackOpenProfileHonorsExplicitOverrides() throws {
        let engine = try AetherEngine()

        var vodOptions = LoadOptions()
        vodOptions.isLive = false
        vodOptions.probesize = 8 * 1024 * 1024
        vodOptions.maxAnalyzeDuration = 12 * 1_000_000
        let vodProfile = engine.playbackOpenProfile(options: vodOptions)
        #expect(vodProfile.probesize == 8 * 1024 * 1024)
        #expect(vodProfile.maxAnalyzeDuration == 12 * 1_000_000)
        #expect(vodProfile.fpsProbeSize == nil)

        var liveOptions = LoadOptions()
        liveOptions.isLive = true
        liveOptions.probesize = 2 * 1024 * 1024
        liveOptions.maxAnalyzeDuration = 3 * 1_000_000
        let liveProfile = engine.playbackOpenProfile(options: liveOptions)
        #expect(liveProfile.probesize == 2 * 1024 * 1024)
        #expect(liveProfile.maxAnalyzeDuration == 3 * 1_000_000)
        #expect(liveProfile.fpsProbeSize == 6)
    }

    @Test("HLSVideoEngine keeps the smaller live HLS companion audio budget and honors overrides on both opens")
    func hlsVideoEngineSelectsOpenProfileByLiveSession() {
        let url = URL(string: "https://origin.example/live/stream.ts")!

        let vodSession = HLSVideoEngine(url: url, isLiveSession: false)
        #expect(vodSession.openProfile.probesize == DemuxerOpenProfile.playback.probesize)
        #expect(vodSession.openProfile.maxAnalyzeDuration == DemuxerOpenProfile.playback.maxAnalyzeDuration)
        #expect(vodSession.openProfile.fpsProbeSize == nil)

        let liveSession = HLSVideoEngine(url: url, isLiveSession: true)
        #expect(liveSession.openProfile.probesize == DemuxerOpenProfile.livePlayback.probesize)
        #expect(liveSession.openProfile.maxAnalyzeDuration == DemuxerOpenProfile.livePlayback.maxAnalyzeDuration)
        #expect(liveSession.openProfile.fpsProbeSize == 6)
        #expect(liveSession.companionOpenProfile.probesize == DemuxerOpenProfile.livePlayback.probesize)

        let companion = HLSLiveIngestReader(playlistURL: URL(string: "http://127.0.0.1:9/audio.m3u8")!)
        defer { companion.close() }
        let liveSessionWithCompanion = HLSVideoEngine(
            url: url,
            isLiveSession: true,
            companionAudioReader: companion
        )
        #expect(liveSessionWithCompanion.openProfile.probesize == DemuxerOpenProfile.livePlayback.probesize)
        #expect(liveSessionWithCompanion.companionOpenProfile.probesize == DemuxerOpenProfile.liveHLSAudioIngest.probesize)
        #expect(liveSessionWithCompanion.companionOpenProfile.maxAnalyzeDuration == DemuxerOpenProfile.liveHLSAudioIngest.maxAnalyzeDuration)
        #expect(liveSessionWithCompanion.companionOpenProfile.fpsProbeSize == 6)

        let overriddenLiveSession = HLSVideoEngine(
            url: url,
            isLiveSession: true,
            companionAudioReader: companion,
            probesize: 3 * 1024 * 1024,
            maxAnalyzeDuration: 4 * 1_000_000
        )
        #expect(overriddenLiveSession.openProfile.probesize == 3 * 1024 * 1024)
        #expect(overriddenLiveSession.openProfile.maxAnalyzeDuration == 4 * 1_000_000)
        #expect(overriddenLiveSession.openProfile.fpsProbeSize == 6)
        #expect(overriddenLiveSession.companionOpenProfile.probesize == 3 * 1024 * 1024)
        #expect(overriddenLiveSession.companionOpenProfile.maxAnalyzeDuration == 4 * 1_000_000)
        #expect(overriddenLiveSession.companionOpenProfile.fpsProbeSize == 6)
    }

    @Test("Live HLS ingest resolves video parameters when the first keyframe is more than 5 s after joining")
    @MainActor
    func liveHLSProbeResolvesVideoAfterMidGOPJoin() async throws {
        let ts = try LongGOPTransportStreamFixture.data()
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        // PAT-aligned byte offsets near 2, 6, 10 and 14 s of the fixture. The first two
        // segments have no SPS/PPS or IDR, and the third carries the first IDR after the join.
        origin.serve("/seg0.ts", ts.subdata(in: 18_800..<55_084), contentType: "video/mp2t")
        origin.serve("/seg1.ts", ts.subdata(in: 55_084..<93_248), contentType: "video/mp2t")
        origin.serve("/seg2.ts", ts.subdata(in: 93_248..<129_344), contentType: "video/mp2t")
        let playlist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:4.0,
        seg0.ts
        #EXTINF:4.0,
        seg1.ts
        #EXTINF:4.0,
        seg2.ts
        #EXT-X-ENDLIST

        """
        origin.serve("/live.m3u8", Data(playlist.utf8), contentType: "application/vnd.apple.mpegurl")
        let url = try #require(URL(string: "\(origin.baseURL)/live.m3u8"))
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions()
        options.isLive = true
        options.autoplay = false
        // This fixture is progressive. Avoid depending on native player startup; assert what the
        // engine's routing probe learned, before either playback path examines the stream.
        options.preferredDecodePath = .software
        let probe = try #require(try await engine.load(url: url, options: options))
        #expect(engine.customReader is HLSLiveIngestReader)
        #expect(probe.videoCodecName == "h264")
        #expect(probe.videoWidth == 32)
        #expect(probe.videoHeight == 32)
        #expect(engine.sourceVideoScan == .progressive)
    }

    @Test("Demuxer.open with livePlayback opens TinyTransportStreamFixture cleanly as mpegts", .offCooperativePool)
    func demuxerOpensTinyTransportStreamWithLivePlaybackProfile() throws {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(
            reader: TinyTransportStreamFixture.LiveReader(),
            formatHint: "mpegts",
            profile: .livePlayback,
            isLive: true
        )
        #expect(demuxer.containerFormatName == "mpegts")
        #expect(demuxer.videoStreamIndex >= 0)
    }

    @Test("livePlayback fpsProbeSize=6 preserves detected frame rate and field_order on 25i, 29.97i, and telecined 29.97 MPEG-TS", .offCooperativePool)
    func interlacedAndTelecinedMPEGTSPreserveFrameRateAndFieldOrderAtSixFrameCap() throws {
        let fixtures: [(name: String, data: Data, expectedHz: Double)] = [
            ("25i-mbaff", try Self.decompressZlibBase64(Self.interlaced25iTSBase64), 25.0),
            ("29.97i-mbaff", try Self.decompressZlibBase64(Self.interlaced2997iTSBase64), 30000.0 / 1001.0),
            ("29.97-telecine-mpeg2", try Self.decompressZlibBase64(Self.telecined2997TSBase64), 30000.0 / 1001.0),
        ]

        for fixture in fixtures {
            let fullDem = Demuxer()
            defer { fullDem.close() }
            try fullDem.open(
                reader: TinyTransportStreamFixture.LiveReader(bytes: fixture.data),
                formatHint: "mpegts",
                profile: .playback,
                isLive: true
            )

            let fastDem = Demuxer()
            defer { fastDem.close() }
            try fastDem.open(
                reader: TinyTransportStreamFixture.LiveReader(bytes: fixture.data),
                formatHint: "mpegts",
                profile: .livePlayback,
                isLive: true
            )

            let fullStream = try #require(fullDem.stream(at: fullDem.videoStreamIndex))
            let fastStream = try #require(fastDem.stream(at: fastDem.videoStreamIndex))
            let fullRate = try #require(AetherEngine.detectFrameRate(stream: fullStream))
            let fastRate = try #require(AetherEngine.detectFrameRate(stream: fastStream))

            #expect(abs(fullRate - fixture.expectedHz) < 0.05, "unexpected .playback rate on \(fixture.name): \(fullRate)")
            #expect(abs(fastRate - fullRate) < 0.001, "fpsProbeSize=6 changed detectedRate on \(fixture.name): \(fastRate) vs \(fullRate)")
            #expect(fastStream.pointee.codecpar.pointee.field_order == fullStream.pointee.codecpar.pointee.field_order,
                    "fpsProbeSize=6 changed field_order on \(fixture.name)")
            #expect(fastStream.pointee.codecpar.pointee.field_order != AV_FIELD_PROGRESSIVE,
                    "expected interlaced field_order on \(fixture.name)")
        }
    }

    @Test("companion audio failure falls back to empty-codecpar muxed AAC under fpsProbeSize=6 and keeps live reopen armed", .offCooperativePool)
    func muxedFallbackRepairsUndecodedLiveAACAndPreservesLiveReopen() throws {
        // Strip audio PID packets from the initial probe prefix so 6-frame livePlayback leaves
        // audioStreamIndex == -1 while firstAudioStreamIndexByType >= 0, then feed real AAC packets to the producer.
        let fullTS = try LongGOPTransportStreamFixture.data()
        let strippedHead = Self.stripAudioPIDPacketsInPrefix(fullTS, packetCount: 140)

        let preopened = Demuxer()
        try preopened.open(
            reader: TinyTransportStreamFixture.LiveReader(bytes: strippedHead + fullTS),
            formatHint: "mpegts",
            profile: .livePlayback.withProbeBudget(probesize: 32 * 1024, maxAnalyzeDuration: 1_000_000),
            isLive: true
        )
        #expect(preopened.videoStreamIndex >= 0)
        #expect(preopened.audioStreamIndex == -1)
        #expect(preopened.firstAudioStreamIndexByType >= 0)

        final class FailingCompanionReader: IOReader, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var isClosed = false
            func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 { -1 }
            func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
            func close() { lock.withLock { isClosed = true } }
            func cancel() { close() }
            var discImageProbeEnabled: Bool { false }
        }

        let failingCompanion = FailingCompanionReader()
        let session = HLSVideoEngine(
            url: URL(string: "aether-custom://live")!,
            isLiveSession: true,
            liveStartupSingleSegmentMinimumSeconds: 0.2,
            liveCutTargetSeconds: 0.5,
            preopenedDemuxer: preopened,
            sourceReopenableByURL: false,
            customSourceReopenFactory: {
                (reader: TinyTransportStreamFixture.LiveReader(bytes: fullTS), formatHint: "mpegts")
            },
            companionAudioReader: failingCompanion
        )
        defer { session.stop() }

        _ = try session.start()
        #expect(failingCompanion.isClosed)
        #expect(session.activeLiveReopenTransport == .customFactory)

        // Reopen demuxer under .livePlayback (fpsProbeSize=6) also leaves muxed AAC sample_rate == 0;
        // reopenedTrackLayoutMatches must normalize empty live AAC codecpar instead of aborting on attempt 1.
        let reopened = Demuxer()
        defer { reopened.close() }
        try reopened.open(
            reader: TinyTransportStreamFixture.LiveReader(bytes: strippedHead + fullTS),
            formatHint: "mpegts",
            profile: .livePlayback.withProbeBudget(probesize: 32 * 1024, maxAnalyzeDuration: 1_000_000),
            isLive: true
        )
        #expect(reopened.audioStreamIndex == -1)
        #expect(reopened.firstAudioStreamIndexByType >= 0)
        let currentProd = try #require(session.producer)
        let matched = session.reopenedTrackLayoutMatches(reopened, failedProducer: currentProd)
        #expect(matched)
    }

    @Test("software-routed live HLS with companion audio and empty-codecpar muxed AAC falls back to muxed audio instead of throwing demuxedAudioNotSupported")
    @MainActor
    func softwareLiveHLSWithEmptyCodecparMuxedAACFallsBackCleanly() async throws {
        let fullTS = try LongGOPTransportStreamFixture.data()
        let strippedHead = Self.stripAudioPIDPacketsInPrefix(fullTS, packetCount: 140)
        let segmentBytes = strippedHead + fullTS

        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        let master = Data("""
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,URI="audio.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aud"
        video.m3u8
        """.utf8)
        let videoMedia = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:4.0,
        v1.ts
        """.utf8)
        let audioMedia = Data("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:4.0,
        a1.ts
        """.utf8)
        origin.serve("/master.m3u8", master, contentType: "application/vnd.apple.mpegurl")
        origin.serve("/video.m3u8", videoMedia, contentType: "application/vnd.apple.mpegurl")
        origin.serve("/audio.m3u8", audioMedia, contentType: "application/vnd.apple.mpegurl")
        origin.serve("/v1.ts", segmentBytes, contentType: "video/mp2t")
        origin.serve("/a1.ts", fullTS, contentType: "video/mp2t")

        let engine = try AetherEngine()
        defer { engine.stop() }
        let masterURL = try #require(URL(string: "\(origin.baseURL)/master.m3u8"))
        let reader = HLSLiveIngestReader(playlistURL: masterURL)
        defer { reader.invalidateTransport() }

        var options = LoadOptions()
        options.isLive = true
        options.preferredDecodePath = .software
        options.suppressDisplayCriteria = true
        options.autoplay = false
        options.probesize = 32 * 1024
        options.maxAnalyzeDuration = 1_000_000

        _ = try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
        #expect(engine.playbackBackend == .software)
        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
        #expect(companion.isIngestClosed)
    }

    private static func stripAudioPIDPacketsInPrefix(_ ts: Data, packetCount: Int) -> Data {
        // LongGOPTransportStreamFixture uses PID 0x0100 (256) for video and PID 0x0101 (257) for AAC audio.
        let totalPackets = min(packetCount, ts.count / 188)
        var out = Data(capacity: totalPackets * 188)
        let bytes = [UInt8](ts)
        for i in 0..<totalPackets {
            let base = i * 188
            let pid = (UInt16(bytes[base + 1] & 0x1F) << 8) | UInt16(bytes[base + 2])
            if pid == 0x0101 { continue }
            out.append(contentsOf: bytes[base..<(base + 188)])
        }
        return out
    }

    private static func decompressZlibBase64(_ chunks: [String]) throws -> Data {
        let bytes = try #require(Data(base64Encoded: chunks.joined()))
        return try (bytes.dropFirst(2).dropLast(4) as NSData).decompressed(using: .zlib) as Data
    }

    /// Synthetic 1.2 s 32x32 25i MBAFF TFF H.264 MPEG-TS.
    private static let interlaced25iTSBase64: [String] = [
            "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"
    ]

    /// Synthetic 1.2 s 32x32 29.97i MBAFF TFF H.264 MPEG-TS.
    private static let interlaced2997iTSBase64: [String] = [
            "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"
    ]

    /// Synthetic 1.2 s 32x32 29.97 3:2 telecined TFF MPEG-2 MPEG-TS.
    private static let telecined2997TSBase64: [String] = [
            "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"
    ]
}
