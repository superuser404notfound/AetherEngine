import Testing
import Foundation
import AVFoundation
import CoreMedia
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// A linear PCM source wider than 7.1 with named speakers (7.1.4, 9.1.6) plays at full width, as 24-bit PCM
/// in its own speakers, instead of as stereo. A server that renders TrueHD Atmos or DTS:X to a bed serves
/// exactly this, and it must play in a build without the object-audio traits.
@Suite("AE#1199 wide PCM sources keep every channel", .timeLimit(.minutes(3)))
struct WidePCMSourceTests {

    // MARK: - Fixtures

    static let frames = 4_800
    static let framesPerPacket = 1_024

    /// Channel c carries `(c + 1) * 10_000 + frame % 97` in 24 bits, so any reorder, fold or gain shows.
    static func sample(channel: Int, frame: Int) -> Int32 { Int32((channel + 1) * 10_000 + frame % 97) }

    /// The 9.1.6 bed with wides as a custom order unlike CoreAudio's, so the bridge has to reorder it.
    static let shuffled916 = "FL+FR+FC+LFE+BL+BR+SL+SR+WL+WR+TFL+TFR+TSL+TSR+TBL+TBR"

    static func layout(_ name: String) throws -> AVChannelLayout {
        var layout = AVChannelLayout()
        try #require(av_channel_layout_from_string(&layout, name) >= 0, "FFmpeg knows \(name)")
        return layout
    }

    /// `pcm_s24le` codec parameters at 48 kHz in `name`, freed by the caller.
    /// `unnamed` keeps only the count, the way Matroska describes a PCM track.
    static func codecpar(_ name: String, codec: AVCodecID = AV_CODEC_ID_PCM_S24LE,
                         unnamed: Bool = false, rate: Int32 = 48_000) throws -> UnsafeMutablePointer<AVCodecParameters> {
        let cp = try #require(avcodec_parameters_alloc())
        cp.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        cp.pointee.codec_id = codec
        cp.pointee.sample_rate = rate
        try #require(av_channel_layout_from_string(&cp.pointee.ch_layout, name) >= 0, "FFmpeg knows \(name)")
        if unnamed {
            let count = cp.pointee.ch_layout.nb_channels
            av_channel_layout_uninit(&cp.pointee.ch_layout)
            cp.pointee.ch_layout.order = AV_CHANNEL_ORDER_UNSPEC
            cp.pointee.ch_layout.nb_channels = count
        }
        cp.pointee.bits_per_coded_sample = 24
        cp.pointee.block_align = cp.pointee.ch_layout.nb_channels * 3
        return cp
    }

    static func free(_ cp: UnsafeMutablePointer<AVCodecParameters>) {
        var p: UnsafeMutablePointer<AVCodecParameters>? = cp
        avcodec_parameters_free(&p)
    }

    /// Source packets of interleaved S24LE, pts in 1/48000. Freed by the caller.
    static func packets(channels: Int) throws -> [UnsafeMutablePointer<AVPacket>] {
        var out: [UnsafeMutablePointer<AVPacket>] = []
        var frame = 0
        while frame < frames {
            let n = min(framesPerPacket, frames - frame)
            let packet = try #require(av_packet_alloc())
            try #require(av_new_packet(packet, Int32(n * channels * 3)) >= 0)
            let data = try #require(packet.pointee.data)
            var o = 0
            for f in 0..<n {
                for c in 0..<channels {
                    let v = sample(channel: c, frame: frame + f)
                    data[o] = UInt8(truncatingIfNeeded: v)
                    data[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
                    data[o + 2] = UInt8(truncatingIfNeeded: v >> 16)
                    o += 3
                }
            }
            packet.pointee.pts = Int64(frame)
            packet.pointee.dts = Int64(frame)
            packet.pointee.duration = Int64(n)
            out.append(packet)
            frame += n
        }
        return out
    }

    static func freePackets(_ packets: [UnsafeMutablePointer<AVPacket>]) {
        for p in packets { var pp: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&pp) }
    }

    static func channels(_ layout: UnsafePointer<AVChannelLayout>) -> [AVChannel] {
        WidePCMLayout.channelsInOrder(layout)
    }

    /// Bridges `name` and hands over the bridge and its output packets.
    private func bridge(_ name: String, mode: AudioBridgeMode = .lossless, shaping: AudioShaping = AudioShaping(),
                        unnamed: Bool = false, rate: Int32 = 48_000,
                        _ body: (AudioBridge, [UnsafeMutablePointer<AVPacket>]) throws -> Void) throws {
        let cp = try Self.codecpar(name, unnamed: unnamed, rate: rate)
        defer { Self.free(cp) }
        let source = try Self.packets(channels: Int(cp.pointee.ch_layout.nb_channels))
        defer { Self.freePackets(source) }
        let bridge = try AudioBridge(srcCodecpar: cp, srcTimeBase: AVRational(num: 1, den: rate),
                                     mode: mode, shaping: shaping)
        defer { bridge.close() }
        var out: [UnsafeMutablePointer<AVPacket>] = []
        defer { for p in out { var pp: UnsafeMutablePointer<AVPacket>? = p; trackedPacketFree(&pp) } }
        for p in source { out.append(contentsOf: try bridge.feed(packet: p)) }
        out.append(contentsOf: bridge.flush())
        try body(bridge, out)
    }

    // MARK: - Which sources count

    @Test("7.1.4 and 9.1.6 with wides, in any order, are carried as those beds", arguments: [
        ("7.1.4", SpatialSpeakerLayout.l714), ("TBR+TBL+TFR+TFL+SR+SL+BR+BL+LFE+FC+FR+FL", .l714),
        (shuffled916, .l916), ("FL+FR+FC+LFE+SL+SR+BL+BR+WL+WR+TFL+TFR+TSL+TSR+TBL+TBR", .l916),
    ])
    func carried(name: String, bed: SpatialSpeakerLayout) throws {
        var layout = try Self.layout(name)
        defer { av_channel_layout_uninit(&layout) }
        for codec in WidePCMLayout.linearPCMCodecs {
            #expect(WidePCMLayout.verdict(codecID: codec, layout: &layout, mode: .lossless) == .carried(bed), "\(name)")
        }
    }

    @Test("every other named layout above 8 channels is refused", arguments: [
        "9.1.6", "5.1.4", "7.1.2", "9.1.4", "7.2.3", "hexadecagonal", "22.2",
        "FL+FR+FC+LFE+BL+BR+SL+SR+TFL+TFR+TBL+BIL", "FL+FR+FC+LFE+BL+BR+SL+SR+TFL+TFR+TBL+DL",
        "FL+FR+FC+LFE+BL+BR+SL+SR+TFL+TFR+TBL+TBR+TC",
    ])
    func refusedLayouts(name: String) throws {
        var layout = try Self.layout(name)
        defer { av_channel_layout_uninit(&layout) }
        if case .refused = WidePCMLayout.verdict(codecID: AV_CODEC_ID_PCM_S24LE, layout: &layout, mode: .lossless) {} else {
            Issue.record("\(name) was not refused")
        }
    }

    @Test("8 channels or fewer are not this rule's business", arguments: ["stereo", "5.1", "7.1", "7.1(wide)", "5.1.2"])
    func notWide(name: String) throws {
        var layout = try Self.layout(name)
        defer { av_channel_layout_uninit(&layout) }
        #expect(WidePCMLayout.verdict(codecID: AV_CODEC_ID_PCM_S24LE, layout: &layout, mode: .lossless) == .notWide)
    }

    @Test("an unnamed order, a repeated speaker or a codec that is not PCM is refused")
    func refused() throws {
        var unspec = AVChannelLayout()
        unspec.order = AV_CHANNEL_ORDER_UNSPEC
        unspec.nb_channels = 12
        if case .refused(let why) = WidePCMLayout.verdict(codecID: AV_CODEC_ID_PCM_S24LE, layout: &unspec, mode: .lossless) {
            #expect(why.contains("Matroska"))
        } else {
            Issue.record("an unspecified 12-channel order was not refused")
        }

        for name in ["FL+FR+FC+LFE+BL+BR+SL+SR+TFL+TFR+TBL+TBL"] {
            var layout = AVChannelLayout()
            defer { av_channel_layout_uninit(&layout) }
            if av_channel_layout_from_string(&layout, name) < 0 {
                // A repeated channel cannot be spelled as a string; build it by hand.
                try #require(av_channel_layout_custom_init(&layout, 12) >= 0)
                for (i, c) in [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER, AV_CHAN_LOW_FREQUENCY,
                               AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT, AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT,
                               AV_CHAN_TOP_FRONT_LEFT, AV_CHAN_TOP_FRONT_RIGHT, AV_CHAN_TOP_BACK_LEFT,
                               AV_CHAN_TOP_BACK_LEFT].enumerated() { layout.u.map[i].id = c }
            }
            if case .refused = WidePCMLayout.verdict(codecID: AV_CODEC_ID_PCM_S24LE, layout: &layout, mode: .lossless) {} else {
                Issue.record("\(name) was not refused")
            }
        }

        var bed = try Self.layout("7.1.4")
        defer { av_channel_layout_uninit(&bed) }
        for codec in [AV_CODEC_ID_FLAC, AV_CODEC_ID_AAC, AV_CODEC_ID_OPUS, AV_CODEC_ID_PCM_ALAW, AV_CODEC_ID_PCM_BLURAY] {
            if case .refused = WidePCMLayout.verdict(codecID: codec, layout: &bed, mode: .lossless) {} else {
                Issue.record("codec \(codec.rawValue) was not refused")
            }
        }
    }

    @Test("a carried track leaves in its bed's own order, the one the engine's rendered bed is packed in")
    func outputOrder() throws {
        for bed in WidePCMLayout.beds {
            var out = AVChannelLayout()
            defer { av_channel_layout_uninit(&out) }
            WidePCMLayout.outputLayout(for: bed, into: &out)
            #expect(Self.channels(&out) == bed.speakers.map(\.avChannel))
            let packed = try #require(PCMBedPacker.makeCodecpar(layout: bed, sampleRate: 48_000))
            defer { Self.free(packed) }
            #expect(av_channel_layout_compare(&out, &packed.pointee.ch_layout) == 0)
        }
    }

    // MARK: - Bridge mode

    @Test("only lossless carries a bed: under surroundCompat it is refused, with the mode as the reason")
    func surroundCompatRefuses() throws {
        for name in ["7.1.4", Self.shuffled916] {
            var layout = try Self.layout(name)
            defer { av_channel_layout_uninit(&layout) }
            if case .refused(let why) = WidePCMLayout.verdict(codecID: AV_CODEC_ID_PCM_S24LE, layout: &layout,
                                                              mode: .surroundCompat) {
                #expect(why.contains("lossless") && why.contains("surroundCompat"), "\(why)")
            } else {
                Issue.record("\(name) was carried under surroundCompat")
            }
            let cp = try Self.codecpar(name)
            defer { Self.free(cp) }
            #expect(!WidePCMLayout.decodesWide(cp, shaping: AudioShaping(), mode: .surroundCompat))
        }
    }

    @Test("under surroundCompat a 7.1.4 or 9.1.6 bed plays as stereo, as on main, on both paths", arguments: [
        "7.1.4", shuffled916,
    ])
    func surroundCompatPlaysStereo(name: String) throws {
        try bridge(name, mode: .surroundCompat) { bridge, packets in
            #expect(bridge.outputCodecID == AV_CODEC_ID_FLAC)
            #expect(bridge.encoderCodecpar?.pointee.ch_layout.nb_channels == 2)
            #expect(!packets.isEmpty)
        }
        try decode(name, mode: .surroundCompat) { buffers in
            let fd = try #require(buffers.first.flatMap(CMSampleBufferGetFormatDescription))
            #expect(CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee.mChannelsPerFrame == 2)
        }
    }

    // MARK: - Encoder choice

    @Test("a carried bed is PCM up to 16 channels; shaped to 8 or fewer it is not")
    func encoderChoice() {
        #expect(AudioBridge.bridgeEncoder(for: .lossless, sourceChannels: 12, widePCM: true) == AudioBridge.pcmOutputCodecID)
        #expect(AudioBridge.bridgeEncoder(for: .lossless, sourceChannels: 16, widePCM: true) == AudioBridge.pcmOutputCodecID)
        #expect(AudioBridge.bridgeEncoder(for: .lossless, sourceChannels: 8, widePCM: true) == AV_CODEC_ID_FLAC)
        #expect(AudioBridge.maxEncodedChannels(for: AudioBridge.pcmOutputCodecID) == WidePCMLayout.maxChannels)
        #expect(AudioBridge.maxEncodedChannels(for: AV_CODEC_ID_FLAC) == 8)
        #expect(AudioBridge.maxEncodedChannels(for: AV_CODEC_ID_EAC3) == 6)
    }

    // MARK: - The bridge (AVPlayer route)

    @Test("the bridge delivers every channel bit-exact on its own speaker", arguments: [
        "7.1.4", shuffled916,
    ])
    func bridgeKeepsEveryChannel(name: String) throws {
        var source = try Self.layout(name)
        defer { av_channel_layout_uninit(&source) }
        let sourceChannels = Self.channels(&source)
        let count = sourceChannels.count
        try bridge(name) { bridge, packets in
            #expect(bridge.outputCodecID == AudioBridge.pcmOutputCodecID)
            let cp = try #require(bridge.encoderCodecpar)
            #expect(Int(cp.pointee.ch_layout.nb_channels) == count)
            #expect(cp.pointee.bits_per_coded_sample == 24)
            #expect(cp.pointee.block_align == Int32(count * 3))
            #expect(bridge.peakOutputBitRate == Int64(count) * 24 * 48_000)
            let out = Self.channels(&cp.pointee.ch_layout)
            #expect(Set(out.map(\.rawValue)) == Set(sourceChannels.map(\.rawValue)))
            let sourceIndex = out.map { c in sourceChannels.firstIndex(of: c)! }

            var frame = 0
            var mismatches = 0
            for packet in packets {
                let bytes = Int(packet.pointee.size)
                #expect(bytes % (count * 3) == 0)
                let data = try #require(packet.pointee.data)
                for f in 0..<(bytes / (count * 3)) {
                    for slot in 0..<count {
                        let o = (f * count + slot) * 3
                        let v = Int32(data[o]) | Int32(data[o + 1]) << 8 | Int32(Int8(bitPattern: data[o + 2])) << 16
                        if v != Self.sample(channel: sourceIndex[slot], frame: frame + f) { mismatches += 1 }
                    }
                }
                frame += bytes / (count * 3)
            }
            #expect(frame == Self.frames)
            #expect(mismatches == 0)
        }
    }

    /// What AVFoundation reads from the fragmented MP4 movenc writes from the bridge's output, the form
    /// the HLS segments take.
    private func readBack(_ name: String) async throws -> (channels: UInt32, tag: AudioChannelLayoutTag, labels: [AudioChannelLabel]) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("widepcm-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try bridge(name) { bridge, packets in
            let cp = try #require(bridge.encoderCodecpar)
            var output: UnsafeMutablePointer<AVFormatContext>?
            try #require(avformat_alloc_output_context2(&output, nil, "mp4", url.path) >= 0)
            let context = try #require(output)
            defer { avformat_free_context(context) }
            let stream = try #require(avformat_new_stream(context, nil))
            try #require(avcodec_parameters_copy(stream.pointee.codecpar, cp) >= 0)
            stream.pointee.time_base = bridge.encoderTimeBase
            try #require(avio_open(&context.pointee.pb, url.path, AVIO_FLAG_WRITE) >= 0)
            defer { avio_closep(&context.pointee.pb) }
            var options: OpaquePointer?
            av_dict_set(&options, "movflags", "frag_keyframe+empty_moov+default_base_moof", 0)
            defer { av_dict_free(&options) }
            try #require(avformat_write_header(context, &options) >= 0)
            for packet in packets {
                let copy = try #require(av_packet_clone(packet))
                var owned: UnsafeMutablePointer<AVPacket>? = copy
                defer { av_packet_free(&owned) }
                av_packet_rescale_ts(copy, bridge.encoderTimeBase, stream.pointee.time_base)
                copy.pointee.stream_index = 0
                try #require(av_interleaved_write_frame(context, copy) >= 0)
            }
            try #require(av_write_trailer(context) >= 0)
        }
        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first)
        let description = try #require(try await track.load(.formatDescriptions).first)
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)).pointee
        var size = 0
        let layout = try #require(CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: &size))
        let offset = try #require(MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions))
        let first = UnsafeRawPointer(layout).advanced(by: offset).assumingMemoryBound(to: AudioChannelDescription.self)
        let labels = UnsafeBufferPointer(start: first, count: Int(layout.pointee.mNumberChannelDescriptions)).map(\.mChannelLabel)
        #expect(asbd.mFormatID == kAudioFormatLinearPCM)
        #expect(asbd.mBitsPerChannel == 24)
        return (asbd.mChannelsPerFrame, layout.pointee.mChannelLayoutTag, labels)
    }

    @Test("AVFoundation reads 7.1.4 and 9.1.6 back as CoreAudio's Atmos beds")
    func avFoundationReadsTheBeds() async throws {
        let l714 = try await readBack("7.1.4")
        #expect(l714.channels == 12)
        #expect(l714.tag == kAudioChannelLayoutTag_Atmos_7_1_4)
        let l916 = try await readBack(Self.shuffled916)
        #expect(l916.channels == 16)
        #expect(l916.tag == kAudioChannelLayoutTag_Atmos_9_1_6)
    }

    @Test("if the PCM track cannot be built, the FLAC fallback carries 7.1 of the 9.1.6, wides folded in")
    func flacFallback() throws {
        let cp = try Self.codecpar(Self.shuffled916)
        defer { Self.free(cp) }
        let source = try Self.packets(channels: 16)
        defer { Self.freePackets(source) }
        let bridge = try AudioBridge(srcCodecpar: cp, srcTimeBase: AVRational(num: 1, den: 48_000),
                                     mode: .lossless, forcedEncoder: AV_CODEC_ID_FLAC)
        defer { bridge.close() }
        #expect(bridge.outputCodecID == AV_CODEC_ID_FLAC)
        #expect(bridge.encoderCodecpar?.pointee.ch_layout.nb_channels == 8)
        var out: [UnsafeMutablePointer<AVPacket>] = []
        defer { for p in out { var pp: UnsafeMutablePointer<AVPacket>? = p; trackedPacketFree(&pp) } }
        for p in source { out.append(contentsOf: try bridge.feed(packet: p)) }
        out.append(contentsOf: bridge.flush())
        #expect(!out.isEmpty)
        #expect(bridge.feedStats.framesDroppedBeforeFIFO == 0)
    }

    @Test("a refused source plays as stereo, as before: no speaker names, FFmpeg's 9.1.6, 5.1.4, 22.2")
    func refusedPlaysStereo() throws {
        for name in ["9.1.6", "5.1.4"] {
            try bridge(name) { bridge, packets in
                #expect(bridge.encoderCodecpar?.pointee.ch_layout.nb_channels == 2, "\(name)")
                #expect(!packets.isEmpty)
            }
        }
        // What a Matroska A_PCM track of 12 channels opens as: a count and no names.
        try bridge("7.1.4", unnamed: true) { bridge, packets in
            #expect(bridge.encoderCodecpar?.pointee.ch_layout.nb_channels == 2)
            #expect(!packets.isEmpty)
        }
        try bridge("22.2") { bridge, packets in
            #expect(bridge.encoderCodecpar?.pointee.ch_layout.nb_channels == 2)
            #expect(!packets.isEmpty)
        }
    }

    // MARK: - Shaping

    @Test("shaping without a cap keeps the bed at its width; a cap folds it, binaural renders stereo", arguments: [
        "7.1.4", shuffled916,
    ])
    func shaping(name: String) throws {
        var layout = try Self.layout(name)
        defer { av_channel_layout_uninit(&layout) }
        let width = layout.nb_channels
        for shaping in [AudioShaping(compressor: .night), AudioShaping(dialogueGainDB: 6),
                        AudioShaping(loudnessTargetLUFS: -24),
                        AudioShaping(dialogueGainDB: 6, compressor: .night, loudnessTargetLUFS: -24)] {
            try bridge(name, shaping: shaping) { bridge, packets in
                #expect(bridge.outputCodecID == AudioBridge.pcmOutputCodecID, "\(shaping.summary)")
                #expect(bridge.encoderCodecpar?.pointee.ch_layout.nb_channels == width, "\(shaping.summary)")
                #expect(!packets.isEmpty)
            }
        }
        // A cap of 8 is no cap, as before: nothing to shape, so the bed keeps its width; next to night
        // mode it still keeps it.
        try bridge(name, shaping: AudioShaping(maxChannels: 8)) { bridge, _ in
            #expect(bridge.outputCodecID == AudioBridge.pcmOutputCodecID)
        }
        try bridge(name, shaping: AudioShaping(maxChannels: 8, compressor: .night)) { bridge, _ in
            #expect(bridge.outputCodecID == AudioBridge.pcmOutputCodecID)
            #expect(bridge.encoderCodecpar?.pointee.ch_layout.nb_channels == width)
        }
        try bridge(name, shaping: AudioShaping(maxChannels: 6)) { bridge, _ in
            #expect(bridge.outputCodecID == AV_CODEC_ID_FLAC)
            #expect(bridge.encoderCodecpar?.pointee.ch_layout.nb_channels == 6)
        }
        try bridge(name, shaping: AudioShaping(binaural: true)) { bridge, _ in
            #expect(bridge.encoderCodecpar?.pointee.ch_layout.nb_channels == 2)
        }
    }

    @Test("a dialogue lift on a bed raises only the centre, every other channel stays on its speaker", arguments: [
        "7.1.4", shuffled916,
    ])
    func dialogueLiftOnBed(name: String) throws {
        var source = try Self.layout(name)
        defer { av_channel_layout_uninit(&source) }
        let sourceChannels = Self.channels(&source)
        let count = sourceChannels.count
        let shaping = AudioShaping(dialogueGainDB: 6)
        try bridge(name, shaping: shaping) { bridge, packets in
            #expect(bridge.outputCodecID == AudioBridge.pcmOutputCodecID)
            let cp = try #require(bridge.encoderCodecpar)
            let out = Self.channels(&cp.pointee.ch_layout)
            let sourceIndex = out.map { c in sourceChannels.firstIndex(of: c)! }
            // The limiter's lookahead is held back and handed out aligned, so frame f is still source frame f.
            var frame = 0
            var worst = Array(repeating: 0.0, count: count)
            for packet in packets {
                let bytes = Int(packet.pointee.size)
                let data = try #require(packet.pointee.data)
                for f in 0..<(bytes / (count * 3)) {
                    for slot in 0..<count {
                        let o = (f * count + slot) * 3
                        let v = Int32(data[o]) | Int32(data[o + 1]) << 8 | Int32(Int8(bitPattern: data[o + 2])) << 16
                        let gain = out[slot] == AV_CHAN_FRONT_CENTER ? shaping.dialogueGain : 1
                        let expected = Double(Self.sample(channel: sourceIndex[slot], frame: frame + f)) * gain
                        worst[slot] = max(worst[slot], abs(Double(v) - expected) / expected)
                    }
                }
                frame += bytes / (count * 3)
            }
            #expect(frame > 0)
            for slot in 0..<count { #expect(worst[slot] < 0.001, "\(name) slot \(slot): off by \(worst[slot])") }
        }
    }

    @Test("the 7.1 fold for a cap, and a cap below it, keep the heights and wides instead of dropping them", arguments: [
        ("7.1.4", "stereo"), ("7.1.4", "5.1"), ("7.1.4", "7.1"), (shuffled916, "stereo"), (shuffled916, "7.1"),
    ])
    func capFoldsHeights(source name: String, target: String) throws {
        var source = try Self.layout(name)
        defer { av_channel_layout_uninit(&source) }
        var bed = AVChannelLayout()
        defer { av_channel_layout_uninit(&bed) }
        WidePCMLayout.outputLayout(for: try #require(WidePCMLayout.matchingBed(&source)), into: &bed)
        var output = try Self.layout(target)
        defer { av_channel_layout_uninit(&output) }
        let matrix = try #require(AudioShapingMatrix.coefficients(input: &bed, output: &output, dialogueGain: 1))
        let inputs = Self.channels(&bed)
        for (c, channel) in inputs.enumerated() where channel != AV_CHAN_LOW_FREQUENCY {
            let reach = (0..<Int(output.nb_channels)).map { matrix[$0 * inputs.count + c] }.reduce(0, +)
            #expect(reach > 0, "\(name) channel \(c) is dropped from \(target)")
        }
    }

    // MARK: - The software decode (sample-buffer renderer route)

    /// Decodes `name` through `AudioDecoder` and hands over its sample buffers.
    private func decode(_ name: String, mode: AudioBridgeMode = .lossless, shaping: AudioShaping = AudioShaping(),
                        unnamed: Bool = false, rate: Int32 = 48_000,
                        _ body: ([CMSampleBuffer]) throws -> Void) throws {
        let format = try #require(avformat_alloc_context())
        defer { var f: UnsafeMutablePointer<AVFormatContext>? = format; avformat_free_context(f); f = nil }
        let stream = try #require(avformat_new_stream(format, nil))
        let cp = try Self.codecpar(name, unnamed: unnamed, rate: rate)
        defer { Self.free(cp) }
        try #require(avcodec_parameters_copy(stream.pointee.codecpar, cp) >= 0)
        stream.pointee.time_base = AVRational(num: 1, den: rate)
        let decoder = AudioDecoder()
        decoder.shaping = shaping
        decoder.bridgeMode = mode
        try decoder.open(stream: stream)
        defer { decoder.close() }
        let source = try Self.packets(channels: Int(cp.pointee.ch_layout.nb_channels))
        defer { Self.freePackets(source) }
        var buffers: [CMSampleBuffer] = []
        for p in source { buffers.append(contentsOf: decoder.decode(packet: p)) }
        buffers.append(contentsOf: decoder.drain())
        try body(buffers)
    }

    @Test("the software decode labels the bed and keeps every channel on its speaker", arguments: ["7.1.4", shuffled916])
    func softwareDecode(name: String) throws {
        var source = try Self.layout(name)
        defer { av_channel_layout_uninit(&source) }
        let sourceChannels = Self.channels(&source)
        let count = sourceChannels.count
        let bed = try #require(WidePCMLayout.matchingBed(&source))
        let sourceIndex = bed.speakers.map { s in sourceChannels.firstIndex(of: s.avChannel)! }
        try decode(name) { buffers in
            try #require(!buffers.isEmpty)
            var frame = 0
            var mismatches = 0
            for buffer in buffers {
                let fd = try #require(CMSampleBufferGetFormatDescription(buffer))
                let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(fd)).pointee
                #expect(Int(asbd.mChannelsPerFrame) == count)
                var size = 0
                let layout = try #require(CMAudioFormatDescriptionGetChannelLayout(fd, sizeOut: &size))
                #expect(layout.pointee.mChannelLayoutTag == bed.channelLayoutTag)
                let block = try #require(CMSampleBufferGetDataBuffer(buffer))
                var length = 0
                var pointer: UnsafeMutablePointer<CChar>?
                try #require(CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                                         totalLengthOut: &length, dataPointerOut: &pointer) == noErr)
                let floats = UnsafeRawPointer(try #require(pointer)).assumingMemoryBound(to: Float.self)
                let n = length / (count * 4)
                for f in 0..<n {
                    for slot in 0..<count {
                        let expected = Float(Self.sample(channel: sourceIndex[slot], frame: frame + f)) / 8_388_608
                        if abs(floats[f * count + slot] - expected) > 1e-6 { mismatches += 1 }
                    }
                }
                frame += n
            }
            #expect(frame == Self.frames)
            #expect(mismatches == 0)
        }
    }

    @Test("AE#1199 a 96 kHz bed leaves at 48 kHz, the rendered bed's rate, on the bridge and the software decode")
    func wideBedLeavesAt48k() throws {
        try bridge("7.1.4", rate: 96_000) { bridge, packets in
            #expect(bridge.outputCodecID == AudioBridge.pcmOutputCodecID)
            let enc = try #require(bridge.encoderCodecpar)
            #expect(enc.pointee.sample_rate == 48_000)
            #expect(enc.pointee.ch_layout.nb_channels == 12)
            #expect(!packets.isEmpty)
        }
        try decode(Self.shuffled916, rate: 96_000) { buffers in
            let first = try #require(buffers.first)
            let fd = try #require(CMSampleBufferGetFormatDescription(first))
            let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(fd)).pointee
            #expect(asbd.mSampleRate == 48_000)
            #expect(asbd.mChannelsPerFrame == 16)
        }
    }

    @Test("the software decode plays FFmpeg's 9.1.6 (FLC/FRC, no wides) as stereo, as before")
    func softwareDecodeFFmpeg916() throws {
        try decode("9.1.6") { buffers in
            let fd = try #require(buffers.first.flatMap(CMSampleBufferGetFormatDescription))
            #expect(CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee.mChannelsPerFrame == 2)
        }
    }

    @Test("the software decode keeps a shaped bed at its width; a capped or refused one stays within 8 channels")
    func softwareDecodeCappedOrRefused() throws {
        try decode(Self.shuffled916, shaping: AudioShaping(compressor: .night)) { buffers in
            let fd = try #require(buffers.first.flatMap(CMSampleBufferGetFormatDescription))
            #expect(CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee.mChannelsPerFrame == 16)
            var size = 0
            let layout = try #require(CMAudioFormatDescriptionGetChannelLayout(fd, sizeOut: &size))
            #expect(layout.pointee.mChannelLayoutTag == SpatialSpeakerLayout.l916.channelLayoutTag)
        }
        try decode("7.1.4", shaping: AudioShaping(maxChannels: 6)) { buffers in
            let fd = try #require(buffers.first.flatMap(CMSampleBufferGetFormatDescription))
            #expect(CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee.mChannelsPerFrame == 6)
        }
        try decode("7.1.4", unnamed: true) { buffers in
            let fd = try #require(buffers.first.flatMap(CMSampleBufferGetFormatDescription))
            #expect(CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee.mChannelsPerFrame == 2)
        }
    }

    @Test("the software host's PCM decode of a wide source takes the tvOS Atmos activator")
    func softwareActivator() throws {
        let cp = try Self.codecpar("7.1.4")
        defer { Self.free(cp) }
        #expect(WidePCMLayout.decodesWide(cp, shaping: AudioShaping(), mode: .lossless))
        #expect(WidePCMLayout.decodesWide(cp, shaping: AudioShaping(maxChannels: 8), mode: .lossless))
        #expect(WidePCMLayout.decodesWide(cp, shaping: AudioShaping(compressor: .night), mode: .lossless))
        #expect(WidePCMLayout.decodesWide(cp, shaping: AudioShaping(dialogueGainDB: 6), mode: .lossless))
        #expect(!WidePCMLayout.decodesWide(cp, shaping: AudioShaping(maxChannels: 6), mode: .lossless))
        #expect(!WidePCMLayout.decodesWide(cp, shaping: AudioShaping(binaural: true), mode: .lossless))
        #expect(SoftwareAtmosRoute.pcm.takesAtmosOutputActivator(decodesWidePCM: true))
        #expect(!SoftwareAtmosRoute.pcm.takesAtmosOutputActivator(decodesWidePCM: false))
        #expect(!SoftwareAtmosRoute.binauralBed(.l714).takesAtmosOutputActivator(decodesWidePCM: true))
        let stereo = try Self.codecpar("7.1")
        defer { Self.free(stereo) }
        #expect(!WidePCMLayout.decodesWide(stereo, shaping: AudioShaping(), mode: .lossless))
    }
}
