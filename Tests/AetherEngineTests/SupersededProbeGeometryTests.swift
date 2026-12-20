import Foundation
import Testing
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// Audit LIF-107: the probe block wrote the source geometry and codec into engine state before its
/// post-probe generation check. The AE#532 RPU audit (a Dolby Vision Profile 5 record over an HDR10
/// VUI) is a second network read `stopInternal` cannot abort, so a load superseded inside it came
/// back after its successor's prologue and wrote its own width, height and codec over the reset.
/// A successor that never probes (the remote-HLS bypass) then kept them for the session.
@Suite("A superseded probe leaves its successor's geometry alone", .timeLimit(.minutes(3)))
@MainActor
struct SupersededProbeGeometryTests {

    /// The 64x64 HDR10 fixture with a Dolby Vision Profile 5 record added: the one pairing the
    /// AE#532 audit reads the bitstream for.
    static func dolbyVisionProfile5OverHDR10() throws -> Data {
        try dolbyVisionRecordOverHDR10(profile: 5, blCompatID: 0)
    }

    /// The 64x64 HDR10 fixture under a Dolby Vision record of any profile and compatibility ID. The
    /// samples carry no RPU, so only the record and the VUI speak for the source.
    ///
    /// `passes` writes the fixture's video that many times back to back (timestamps continued), so a
    /// head walk has more pictures to read than the fixture holds. `rpuNAL`, when given, is appended
    /// to every sample as a length-prefixed NAL (AE#1310).
    static func dolbyVisionRecordOverHDR10(
        profile: UInt8, blCompatID: UInt8, passes: Int = 1, rpuNAL: [UInt8]? = nil
    ) throws -> Data {
        let video = Demuxer()
        defer { video.close() }
        try video.open(reader: DataIOReader(data: ProbeTestFixtures.hdr10Plus()), formatHint: "mp4")
        let source = try #require(video.stream(at: video.videoStreamIndex))

        var output: UnsafeMutablePointer<AVFormatContext>?
        try #require(avformat_alloc_output_context2(&output, nil, "mp4", nil) >= 0)
        let context = try #require(output)
        defer { avformat_free_context(context) }
        // movenc writes the dvcC box only when unofficial extensions are allowed.
        context.pointee.strict_std_compliance = FF_COMPLIANCE_UNOFFICIAL

        var io: UnsafeMutablePointer<AVIOContext>?
        try #require(avio_open_dyn_buf(&io) >= 0)
        let buffer = try #require(io)
        context.pointee.pb = buffer
        var bytes: UnsafeMutablePointer<UInt8>?
        var bufferClosed = false
        defer {
            if !bufferClosed { _ = avio_close_dyn_buf(buffer, &bytes) }
            av_free(bytes)
        }

        let target = try #require(avformat_new_stream(context, nil))
        let codecpar = try #require(target.pointee.codecpar)
        try #require(avcodec_parameters_copy(codecpar, source.pointee.codecpar) >= 0)
        target.pointee.time_base = source.pointee.time_base
        var recordSize = 0
        let record = try #require(av_dovi_alloc(&recordSize))
        record.pointee.dv_version_major = 1
        record.pointee.dv_profile = profile
        record.pointee.dv_level = 1
        record.pointee.rpu_present_flag = 1
        record.pointee.bl_present_flag = 1
        record.pointee.dv_bl_signal_compatibility_id = blCompatID
        guard av_packet_side_data_add(&codecpar.pointee.coded_side_data, &codecpar.pointee.nb_coded_side_data,
                                      AV_PKT_DATA_DOVI_CONF, UnsafeMutableRawPointer(record), recordSize, 0) != nil else {
            av_free(record)
            throw DemuxerError.openFailed(code: -1)
        }

        try #require(avformat_write_header(context, nil) >= 0)
        var passOffset: Int64 = 0
        for pass in 0..<max(passes, 1) {
            if pass > 0 { _ = video.seek(to: 0) }
            var passEnd: Int64 = 0
            while let packet = try video.readPacket() {
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                defer { trackedPacketFree(&owned) }
                guard packet.pointee.stream_index == video.videoStreamIndex else { continue }
                if let rpuNAL {
                    let size = Int(packet.pointee.size)
                    let grown = size + 4 + rpuNAL.count
                    try #require(av_grow_packet(packet, Int32(4 + rpuNAL.count)) >= 0)
                    let n = rpuNAL.count
                    let prefix: [UInt8] = [UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF),
                                           UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
                    let tail = prefix + rpuNAL
                    tail.withUnsafeBytes { _ = memcpy(packet.pointee.data! + size, $0.baseAddress, tail.count) }
                    try #require(Int(packet.pointee.size) == grown)
                }
                av_packet_rescale_ts(packet, source.pointee.time_base, target.pointee.time_base)
                if packet.pointee.pts != Int64.min { packet.pointee.pts += passOffset }
                if packet.pointee.dts != Int64.min { packet.pointee.dts += passOffset }
                passEnd = max(passEnd, (packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts)
                    + max(packet.pointee.duration, 1))
                packet.pointee.stream_index = 0
                packet.pointee.pos = -1
                try #require(av_interleaved_write_frame(context, packet) >= 0)
            }
            passOffset = passEnd
        }
        try #require(av_write_trailer(context) >= 0)
        let count = avio_close_dyn_buf(buffer, &bytes)
        bufferClosed = true
        context.pointee.pb = nil
        try #require(count > 0)
        return Data(bytes: try #require(bytes), count: Int(count))
    }

    @Test("The fixture is the pairing the RPU audit exists for")
    func fixtureIsAContradictedRecord() throws {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: Self.dolbyVisionProfile5OverHDR10()), formatHint: "mp4")
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        let codecpar = try #require(stream.pointee.codecpar)
        #expect(AetherEngine.dvConfig(stream: stream)?.profile == 5)
        #expect(DolbyVisionRecordAudit.recordIsContradicted(
            codecID: codecpar.pointee.codec_id, dvProfile: 5,
            colorTransfer: codecpar.pointee.color_trc, colorMatrix: codecpar.pointee.color_space))
    }

    @Test("A load superseded during its RPU audit does not write its width over the successor's")
    func supersededAuditPublishesNothing() async throws {
        let origin = try ProbeHTTPTestOrigin(data: try Self.dolbyVisionProfile5OverHDR10())
        defer { origin.stop() }
        let engine = try AetherEngine()
        defer { engine.stop() }
        // The probe task ends on its own thread before the load reads its result, so every request
        // from here on is the audit's. A `.streamsProbed` sink used to set the hold. Once the probe
        // started ahead of the audio-session wait (PR #1147), that sink's main-actor hop could come
        // after the audit's request under CPU load: the audit went out unheld and the wait below
        // spun until the time limit (sampled: parked in `waitFor { origin.held.entered }`).
        engine.probeTaskCompletedForTesting = { origin.holdLaterRequests() }

        let superseded = Task { @MainActor in
            try await engine.load(url: try #require(URL(string: "http://127.0.0.1:\(origin.port)/p5.mp4")))
        }
        try await waitFor { origin.held.entered }
        _ = try await engine.load(url: try #require(URL(string: "http://127.0.0.1:9/vod.m3u8")),
                                  options: LoadOptions(nativeRemoteHLS: true))
        #expect(engine.sourceVideoWidth == 0)
        origin.held.open()

        await #expect(throws: CancellationError.self) { try await superseded.value }
        #expect(engine.sourceVideoWidth == 0)
        #expect(engine.sourceVideoHeight == 0)
        #expect(engine.sourceDVBLCompatID == nil)
        #expect(!engine.sourceDolbyVisionBaseLayerPresentable)
    }
}
