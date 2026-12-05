import Testing
import Foundation
import CoreMedia
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// A fold keeps a wide pair (WL/WR) instead of dropping it. libswresample's downmix has rules for the
/// front-of-centre pair, the sides and the backs, and none for wides, so a layout with wides folded into
/// one without them lost both channels outright: the software decode of an 8-channel
/// `FL FR FC LFE SL SR WL WR` (its 7.1 output has backs, not wides), the E-AC-3 5.1 bridge, and any
/// `AudioShaping` cap.
@Suite("Folds keep the wide pair (AE#1197)", .timeLimit(.minutes(3)))
struct WideSpeakerFoldTests {

    static let withWides = "FL+FR+FC+LFE+SL+SR+WL+WR"
    static let frames = 4_800

    private static func layout(_ name: String) throws -> AVChannelLayout {
        var layout = AVChannelLayout()
        try #require(av_channel_layout_from_string(&layout, name) >= 0, "FFmpeg knows \(name)")
        return layout
    }

    @Test("AE#1197: the shaping matrix sends every wide into the fold", arguments: ["stereo", "5.1", "7.1"])
    func shapingMatrix(target: String) throws {
        var input = try Self.layout(Self.withWides)
        defer { av_channel_layout_uninit(&input) }
        var output = try Self.layout(target)
        defer { av_channel_layout_uninit(&output) }
        let matrix = try #require(AudioShapingMatrix.coefficients(input: &input, output: &output, dialogueGain: 1))
        let n = Int(input.nb_channels)
        for (c, name) in [(6, "WL"), (7, "WR")] {
            let reach = (0..<Int(output.nb_channels)).map { matrix[$0 * n + c] }.reduce(0, +)
            #expect(reach > 0, "\(name) is dropped from \(target)")
        }
    }

    /// The wide lands at the front's power: split -3 dB / -3 dB where front and side reach different
    /// speakers, and at the front's own level where both land on one (stereo, mono). The first version
    /// put it at 1.207 on L in stereo, 1.6 dB over the front.
    @Test("AE#1197: a folded wide is as loud as the front on its side", arguments: ["mono", "stereo", "5.1", "7.1"])
    func wideLevel(target: String) throws {
        var input = try Self.layout(Self.withWides)
        defer { av_channel_layout_uninit(&input) }
        var output = try Self.layout(target)
        defer { av_channel_layout_uninit(&output) }
        let matrix = try #require(AudioShapingMatrix.plainFold(input: &input, output: &output, normalized: false))
        let n = Int(input.nb_channels)
        func power(_ c: Int) -> Double { (0..<Int(output.nb_channels)).reduce(0) { $0 + pow(matrix[$1 * n + c], 2) } }
        for (wide, front) in [(6, 0), (7, 1)] {
            #expect(abs(power(wide) - power(front)) < 1e-9, "\(target): wide \(power(wide)), front \(power(front))")
            // Where front and side share speakers, the wide must not top the front on any of them.
            for o in 0..<Int(output.nb_channels) where target == "mono" || target == "stereo" {
                #expect(matrix[o * n + wide] <= matrix[o * n + front] + 1e-9, "\(target): wide over the front on \(o)")
            }
        }
        if target == "5.1" {
            let half = 0.5.squareRoot()
            #expect(abs(matrix[0 * n + 6] - half) < 1e-9 && abs(matrix[4 * n + 6] - half) < 1e-9, "WL splits FL / SL")
        }
    }

    @Test("AE#1197: a layout without wides folds exactly as libswresample folds it")
    func otherLayoutsUntouched() throws {
        for (source, target) in [("7.1", "5.1"), ("7.1(wide)", "stereo"), ("5.1", "stereo")] {
            var input = try Self.layout(source)
            defer { av_channel_layout_uninit(&input) }
            var output = try Self.layout(target)
            defer { av_channel_layout_uninit(&output) }
            #expect(AudioShapingMatrix.plainFold(input: &input, output: &output, normalized: true) == nil,
                    "\(source) -> \(target)")
        }
    }

    @Test("AE#1197: a normalized plain fold is the plain one scaled to a loudest row of 1", arguments: ["stereo", "5.1"])
    func normalizedPlainFold(target: String) throws {
        var input = try Self.layout(Self.withWides)
        defer { av_channel_layout_uninit(&input) }
        var output = try Self.layout(target)
        defer { av_channel_layout_uninit(&output) }
        let raw = try #require(AudioShapingMatrix.plainFold(input: &input, output: &output, normalized: false))
        let normalized = try #require(AudioShapingMatrix.plainFold(input: &input, output: &output, normalized: true))
        let n = Int(input.nb_channels)
        let rows = (0..<Int(output.nb_channels)).map { o in (0..<n).reduce(0) { $0 + abs(raw[o * n + $1]) } }
        let peak = try #require(rows.max())
        #expect(peak > 1, "the fold must need normalizing for this to test it")
        for (a, b) in zip(normalized, raw) { #expect(abs(a - b / peak) < 1e-12) }
    }

    /// `pcm_s16le` codec parameters in `withWides` with a tone on `channel` only, decoded by the software
    /// decode; returns the output's per-channel peak.
    private func softwareDecodePeaks(toneOn channel: Int) throws -> [Float] {
        let format = try #require(avformat_alloc_context())
        defer { avformat_free_context(format) }
        let stream = try #require(avformat_new_stream(format, nil))
        let cp = stream.pointee.codecpar!
        cp.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        cp.pointee.codec_id = AV_CODEC_ID_PCM_S16LE
        cp.pointee.sample_rate = 48_000
        try #require(av_channel_layout_from_string(&cp.pointee.ch_layout, Self.withWides) >= 0)
        cp.pointee.block_align = 16
        stream.pointee.time_base = AVRational(num: 1, den: 48_000)
        let decoder = AudioDecoder()
        try decoder.open(stream: stream)
        defer { decoder.close() }

        let packet = try #require(av_packet_alloc())
        var owned: UnsafeMutablePointer<AVPacket>? = packet
        defer { av_packet_free(&owned) }
        try #require(av_new_packet(packet, Int32(Self.frames * 16)) >= 0)
        let samples = UnsafeMutableRawPointer(packet.pointee.data!).assumingMemoryBound(to: Int16.self)
        for f in 0..<Self.frames {
            for c in 0..<8 { samples[f * 8 + c] = c == channel ? Int16(10_000 * sin(Double(f) * 0.05)) : 0 }
        }
        packet.pointee.pts = 0
        var buffers = decoder.decode(packet: packet)
        buffers.append(contentsOf: decoder.drain())
        try #require(!buffers.isEmpty)
        var peaks: [Float] = []
        for buffer in buffers {
            let fd = try #require(CMSampleBufferGetFormatDescription(buffer))
            let count = Int(try #require(CMAudioFormatDescriptionGetStreamBasicDescription(fd)).pointee.mChannelsPerFrame)
            if peaks.isEmpty { peaks = [Float](repeating: 0, count: count) }
            let block = try #require(CMSampleBufferGetDataBuffer(buffer))
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            try #require(CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                                     totalLengthOut: &length, dataPointerOut: &pointer) == noErr)
            let floats = UnsafeRawPointer(try #require(pointer)).assumingMemoryBound(to: Float.self)
            for i in 0..<(length / 4) { peaks[i % count] = max(peaks[i % count], abs(floats[i])) }
        }
        return peaks
    }

    @Test("AE#1197: the software decode of FL FR FC LFE SL SR WL WR plays both wides")
    func softwareDecodeKeepsWides() throws {
        for (channel, name) in [(6, "WL"), (7, "WR")] {
            let peaks = try softwareDecodePeaks(toneOn: channel)
            #expect(peaks.contains { $0 > 0.05 }, "\(name) came out silent: \(peaks)")
        }
        // The front left is untouched by the fix: still on its own output channel, at full level.
        let front = try softwareDecodePeaks(toneOn: 0)
        #expect(abs(front[0] - Float(10_000) / 32_768) < 0.01)
    }
}
