import Testing
import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// Sodalite#267: without an `edts` CoreMedia reads an AAC track as primed by 2112 samples and plays it
/// that much early (44 ms for AAC-LC at 48 kHz, 88 ms for HE-AAC, which it counts at the 24 kHz core
/// rate). When the source states its priming, the producer's timestamps already carry it, so the init
/// has to say "trim nothing". A source that states none keeps CoreMedia's guess, as the file itself would.
@Suite("Sodalite#267: AAC init carries an explicit no-priming edit list", .timeLimit(.minutes(3)))
struct AACPrimingEditListTests {

    // MARK: - Harness (the AE#222 rig: real fixtures through the real muxer)

    private final class Rig {
        let videoDemuxer = Demuxer()
        let audioDemuxer = Demuxer()
        let sessionDir: URL
        var initBytes: Data?
        var muxer: MP4SegmentMuxer?

        init() throws {
            sessionDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("s267-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        }

        deinit {
            muxer = nil
            videoDemuxer.close()
            audioDemuxer.close()
            try? FileManager.default.removeItem(at: sessionDir)
        }

        /// Muxes every video packet of the fixture with `audioFixture` as the audio track and cuts once,
        /// which is when the init is emitted.
        func initSegment(audioFixture: String, statesPriming: Bool = true) throws -> Data? {
            try videoDemuxer.open(reader: DataIOReader(data: Self.data(AtmosDetectionProbeIntegrationTests.videoOnlyBase64)),
                                  formatHint: "mp4")
            try audioDemuxer.open(reader: DataIOReader(data: Self.data(audioFixture)), formatHint: "mp4")
            guard let vStream = videoDemuxer.stream(at: videoDemuxer.videoStreamIndex),
                  let aStream = audioDemuxer.stream(at: audioDemuxer.audioStreamIndex) else { return nil }
            let m = try MP4SegmentMuxer(
                initialSegmentIndex: 0,
                sessionDir: sessionDir,
                video: MP4SegmentMuxer.VideoConfig(codecpar: UnsafePointer(vStream.pointee.codecpar),
                                                   timeBase: vStream.pointee.time_base,
                                                   codecTagOverride: nil),
                audio: MP4SegmentMuxer.AudioConfig(codecpar: UnsafePointer(aStream.pointee.codecpar),
                                                   timeBase: aStream.pointee.time_base,
                                                   statesAACPriming: statesPriming),
                audioMoovPrimeFrame: firstAudioFrame(),
                onInitCaptured: { [self] bytes in self.initBytes = bytes }
            )
            muxer = m
            let sourceTb = vStream.pointee.time_base
            while let pkt = try videoDemuxer.readPacket() {
                var p: UnsafeMutablePointer<AVPacket>? = pkt
                defer { trackedPacketFree(&p) }
                guard pkt.pointee.stream_index == videoDemuxer.videoStreamIndex else { continue }
                pkt.pointee.stream_index = m.videoOutputStreamIndex
                av_packet_rescale_ts(pkt, sourceTb, m.muxerVideoTimeBase)
                _ = m.writePacket(pkt)
            }
            _ = m.cutFragmentForNextSegment(1)
            return initBytes
        }

        /// E-AC-3 needs a parsed frame for its sample entry; AAC ignores the prime path entirely.
        private func firstAudioFrame() -> [UInt8]? {
            let idx = audioDemuxer.audioStreamIndex
            while let pkt = try? audioDemuxer.readPacket() {
                var p: UnsafeMutablePointer<AVPacket>? = pkt
                defer { trackedPacketFree(&p) }
                if pkt.pointee.stream_index == idx, pkt.pointee.size > 0, let data = pkt.pointee.data {
                    return [UInt8](UnsafeBufferPointer(start: data, count: Int(pkt.pointee.size)))
                }
            }
            return nil
        }

        static func data(_ base64: String) -> Data {
            Data(base64Encoded: base64, options: .ignoreUnknownCharacters) ?? Data()
        }
    }

    // MARK: - Box reading

    private struct Track { let handler: String; let editEntries: [(duration: UInt32, mediaTime: Int32, rate: UInt32)]? }

    /// Each `trak` of the init with its handler type and, if present, its `elst` entries (version 0).
    private static func tracks(in data: Data) -> [Track] {
        let b = [UInt8](data)
        func u32(_ o: Int) -> UInt32 {
            (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
        }
        func children(_ start: Int, _ end: Int) -> [(type: String, payload: Int, end: Int)] {
            var out: [(String, Int, Int)] = []
            var o = start
            while o + 8 <= end {
                let size = Int(u32(o))
                guard size >= 8, o + size <= end else { break }
                out.append((String(bytes: b[o + 4..<o + 8], encoding: .ascii) ?? "", o + 8, o + size))
                o += size
            }
            return out
        }
        guard let moov = children(0, b.count).first(where: { $0.type == "moov" }) else { return [] }
        return children(moov.payload, moov.end).filter { $0.type == "trak" }.map { trak in
            let kids = children(trak.payload, trak.end)
            let mdia = kids.first { $0.type == "mdia" }
            let hdlr = mdia.flatMap { m in children(m.payload, m.end).first { $0.type == "hdlr" } }
            let handler = hdlr.map { String(bytes: b[$0.payload + 8..<$0.payload + 12], encoding: .ascii) ?? "" } ?? ""
            let elst = kids.first { $0.type == "edts" }
                .flatMap { e in children(e.payload, e.end).first { $0.type == "elst" } }
            let entries = elst.map { e -> [(UInt32, Int32, UInt32)] in
                let count = Int(u32(e.payload + 4))
                return (0..<count).map { i in
                    let o = e.payload + 8 + i * 12
                    return (u32(o), Int32(bitPattern: u32(o + 4)), u32(o + 8))
                }
            }
            return Track(handler: handler, editEntries: entries)
        }
    }

    // MARK: - Through the real muxer

    @Test("an AAC track whose source states its priming gets one elst entry: whole track, media time 0, rate 1")
    func aacTrackIsMarkedUnprimed() throws {
        let rig = try Rig()
        let initBytes = try #require(try rig.initSegment(audioFixture: AtmosDetectionProbeIntegrationTests.aacBase64))
        let sound = try #require(Self.tracks(in: initBytes).first { $0.handler == "soun" })
        let entries = try #require(sound.editEntries, "the AAC track must carry an edts")
        #expect(entries.count == 1)
        #expect(entries.first?.duration == 0)
        #expect(entries.first?.mediaTime == 0)
        #expect(entries.first?.rate == 0x0001_0000)
    }

    @Test("an AAC track whose source states no priming keeps no edit list")
    func unstatedPrimingUntouched() throws {
        let rig = try Rig()
        let initBytes = try #require(try rig.initSegment(audioFixture: AtmosDetectionProbeIntegrationTests.aacBase64,
                                                         statesPriming: false))
        let sound = try #require(Self.tracks(in: initBytes).first { $0.handler == "soun" })
        #expect(sound.editEntries == nil)
    }

    @Test("the video track keeps no edit list next to an AAC track")
    func videoTrackUntouched() throws {
        let rig = try Rig()
        let initBytes = try #require(try rig.initSegment(audioFixture: AtmosDetectionProbeIntegrationTests.aacBase64))
        let video = try #require(Self.tracks(in: initBytes).first { $0.handler == "vide" })
        #expect(video.editEntries == nil)
    }

    @Test("an E-AC-3 track stays as movenc wrote it, whatever the flag says")
    func eac3TrackUntouched() throws {
        let rig = try Rig()
        let initBytes = try #require(try rig.initSegment(audioFixture: AtmosDetectionProbeIntegrationTests.eac3PlainBase64))
        let sound = try #require(Self.tracks(in: initBytes).first { $0.handler == "soun" })
        #expect(sound.editEntries == nil)
    }

    @Test("the edited init still opens, with the AAC stream intact")
    func editedInitStillDemuxes() throws {
        let rig = try Rig()
        let initBytes = try #require(try rig.initSegment(audioFixture: AtmosDetectionProbeIntegrationTests.aacBase64))
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: initBytes), formatHint: "mp4")
        let audio = try #require(demuxer.stream(at: demuxer.audioStreamIndex))
        #expect(audio.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_AAC)
    }

    // MARK: - Does the source state its priming

    private static let perSample48k = AVRational(num: 1, den: 48_000)

    /// The numbers FFmpeg 8.1 reports for the fixtures measured in Sodalite#267.
    @Test("an MP4 audio edit list shows as a duration shorter than the coded frames")
    func mp4EditListDetected() {
        // HE-AAC v1 from afconvert: 472 frames of 2048, edit list trims 4224 priming + padding.
        #expect(AACPrimingEditList.statesPriming(initialPadding: 0, containerFormatName: "mov,mp4,m4a,3gp,3g2,mj2",
                                                 frames: 472, frameSize: 2048, sampleRate: 48_000,
                                                 duration: 960_384, timeBase: Self.perSample48k))
        // AAC-LC from afconvert: 2112 priming.
        #expect(AACPrimingEditList.statesPriming(initialPadding: 0, containerFormatName: "mov,mp4,m4a,3gp,3g2,mj2",
                                                 frames: 940, frameSize: 1024, sampleRate: 48_000,
                                                 duration: 960_000, timeBase: Self.perSample48k))
    }

    @Test("an MP4 whose audio has no edit list states nothing")
    func mp4WithoutEditList() {
        #expect(!AACPrimingEditList.statesPriming(initialPadding: 0, containerFormatName: "mov,mp4,m4a,3gp,3g2,mj2",
                                                  frames: 940, frameSize: 1024, sampleRate: 48_000,
                                                  duration: 962_560, timeBase: Self.perSample48k))
    }

    @Test("a duration in another time base is compared in that time base")
    func otherTimeBase() {
        // 940 frames of 1024 at 44.1 kHz is 21.827 s; the edit list leaves 21.780 s, in milliseconds.
        #expect(AACPrimingEditList.statesPriming(initialPadding: 0, containerFormatName: "mov,mp4,m4a,3gp,3g2,mj2",
                                                 frames: 940, frameSize: 1024, sampleRate: 44_100,
                                                 duration: 21_780, timeBase: AVRational(num: 1, den: 1000)))
        #expect(!AACPrimingEditList.statesPriming(initialPadding: 0, containerFormatName: "mov,mp4,m4a,3gp,3g2,mj2",
                                                  frames: 940, frameSize: 1024, sampleRate: 44_100,
                                                  duration: 21_827, timeBase: AVRational(num: 1, den: 1000)))
    }

    @Test("initial_padding states it in any container, and MPEG-TS without it states nothing")
    func initialPaddingAndTransportStream() {
        #expect(AACPrimingEditList.statesPriming(initialPadding: 4224, containerFormatName: "matroska,webm",
                                                 frames: 0, frameSize: 2048, sampleRate: 48_000,
                                                 duration: 0, timeBase: AVRational(num: 1, den: 1000)))
        #expect(!AACPrimingEditList.statesPriming(initialPadding: 0, containerFormatName: "mpegts",
                                                  frames: 940, frameSize: 1024, sampleRate: 48_000,
                                                  duration: 900_000, timeBase: AVRational(num: 1, den: 90_000)))
    }

    // MARK: - The splice itself

    @Test("a sound track that already has an edts is left alone")
    func existingEditListLeftAlone() throws {
        let rig = try Rig()
        let initBytes = try #require(try rig.initSegment(audioFixture: AtmosDetectionProbeIntegrationTests.aacBase64))
        #expect(AACPrimingEditList.installing(in: initBytes) == nil)
    }

    @Test("an init without a sound track is not edited")
    func noSoundTrack() {
        let tkhd: [UInt8] = [0, 0, 0, 8] + Array("tkhd".utf8)
        let hdlr: [UInt8] = [0, 0, 0, 20] + Array("hdlr".utf8) + [0, 0, 0, 0, 0, 0, 0, 0] + Array("vide".utf8)
        let mdia: [UInt8] = [0, 0, 0, UInt8(8 + hdlr.count)] + Array("mdia".utf8) + hdlr
        let trak: [UInt8] = [0, 0, 0, UInt8(8 + tkhd.count + mdia.count)] + Array("trak".utf8) + tkhd + mdia
        let moov: [UInt8] = [0, 0, 0, UInt8(8 + trak.count)] + Array("moov".utf8) + trak
        #expect(AACPrimingEditList.installing(in: Data(moov)) == nil)
    }
}
