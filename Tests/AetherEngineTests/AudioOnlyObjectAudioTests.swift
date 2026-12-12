import Testing
import Foundation
import CoreMedia
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// AE#781: a TrueHD Atmos or DTS:X track without a picture renders into the same bed as one under a
/// picture. The audio-only host takes its producer from the software host's factory, the track
/// preference counts the audio-only path as one that renders, and a music session's loudness
/// correction runs on the rendered bed.
@Suite("AE#781 object audio on the audio-only path", .offCooperativePoolOneLane, .timeLimit(.minutes(10)))
struct AudioOnlyObjectAudioTests {

    @Test("AE#781 the track preference prefers an object track on an audio-only VOD session, never live")
    func preferenceCoversAudioOnly() {
        guard ObjectAudioRendering.isAvailable else { return }
        var options = LoadOptions(audioOnly: true)
        options.objectAudioRendering = .render(.l714)
        #expect(AetherEngine.prefersObjectAudio(options))
        options.isLive = true
        #expect(!AetherEngine.prefersObjectAudio(options))
        options.isLive = false
        options.objectAudioRendering = .off
        #expect(!AetherEngine.prefersObjectAudio(options))
    }

    @Test("AE#781 a PCM track stays on the PCM decode under any rendering option, with the gain on the decoder")
    @MainActor
    func pcmTrackKeepsDecoderAndGain() async throws {
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: SoftwareAtmosRouteTests.silentWAV()))
        defer { demuxer.close() }
        for rendering in [ObjectAudioRendering.off, .apac(.l714), .lpcm(.l512)] {
            let made = try await SoftwareAudioProducerFactory(
                objectAudioRendering: rendering, rendersDTSXObjectAudio: true, audioShaping: AudioShaping(),
                audioBridgeMode: .surroundCompat, normalizationGainDB: -6, dualLayerRoute: false,
                logPrefix: "[AudioHost]", isStopped: { false }, atmosPrimerWait: {}
            ).make(demuxer: demuxer, streamIndex: 0, isLive: false)
            defer { made.producer.close() }
            #expect(made.route == .pcm)
            #expect(made.producer is AudioDecoder)
            #expect(made.producer.appliesNormalization)
            #expect(made.producer.normalizationGainDB == -6)
        }
    }

    @Test("AE#781 an E-AC-3 producer says it cannot apply a gain, so the report can say so")
    func passthroughDoesNotClaimNormalization() {
        final class Passthrough: SoftwareAudioProducing, @unchecked Sendable {
            func decode(packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] { [] }
            func flush() {}
            func close() {}
        }
        var producer: any SoftwareAudioProducing = Passthrough()
        producer.normalizationGainDB = -6
        #expect(!producer.appliesNormalization)
        #expect(producer.normalizationGainDB == nil)
        #expect(producer.normalizationStatistics == nil)
    }

    #if TrueHDObjectAudio || DTSXObjectAudio
    @Test("AE#781 a gain on the bridge scales the rendered bed, counts its frames across a seek and keeps its tail")
    func bridgeAppliesGainOnTheBed() throws {
        guard #available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *) else { return }
        func peak(gainDB: Double?) throws -> (peak: Int32, bytes: Int, stats: NormalizationGainProcessor.Statistics?) {
            let bridge = try SpatialAudioBridge(
                srcTimeBase: AVRational(num: 1, den: 1000), layout: .l512,
                decoder: SpatialAudioBridgeTests.SyntheticDecoder(skipAfterReset: 0), format: .lpcm)
            defer { bridge.close() }
            bridge.normalizationGainDB = gainDB
            var top: Int32 = 0
            var total = 0
            func scan(_ packets: [UnsafeMutablePointer<AVPacket>]) {
                for fp in packets {
                    let bytes = UnsafeBufferPointer(start: fp.pointee.data, count: Int(fp.pointee.size))
                    total += bytes.count
                    var i = 0
                    while i + 2 < bytes.count {
                        var v = Int32(bytes[i]) | Int32(bytes[i + 1]) << 8 | Int32(bytes[i + 2]) << 16
                        if v & 0x80_0000 != 0 { v -= 0x100_0000 }
                        top = max(top, abs(v))
                        i += 3
                    }
                    var p: UnsafeMutablePointer<AVPacket>? = fp
                    trackedPacketFree(&p)
                }
            }
            func feed(from ms: Int64) throws {
                for i in 0..<100 {
                    let pkt = av_packet_alloc()!
                    defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
                    _ = av_new_packet(pkt, 24)
                    pkt.pointee.pts = ms + Int64(i) * 20
                    pkt.pointee.dts = pkt.pointee.pts
                    scan(try bridge.feed(packet: pkt))
                }
            }
            try feed(from: 0)
            bridge.startSegment()
            try feed(from: 10_000)
            scan(bridge.flush())
            return (top, total, bridge.normalizationStatistics)
        }
        let plain = try peak(gainDB: nil)
        let cut = try peak(gainDB: -6)
        #expect(plain.stats == nil)
        #expect(plain.peak > 0)
        let ratio = Double(cut.peak) / Double(plain.peak)
        #expect(abs(ratio - 0.501) < 0.02, "a -6 dB gain left the bed at \(ratio) of its level")
        // The limiter's 5 ms delay line is pushed out at the end, not cut: the track is that much longer.
        let lookahead = Int((48_000 * NormalizationGainProcessor.lookaheadMilliseconds / 1000).rounded())
        #expect(cut.bytes == plain.bytes + lookahead * SpatialSpeakerLayout.l512.channelCount * 3)
        // Both runs, the one before the seek carried over.
        let stats = try #require(cut.stats)
        #expect(stats.frames > 96_000)
    }
    #endif
}
