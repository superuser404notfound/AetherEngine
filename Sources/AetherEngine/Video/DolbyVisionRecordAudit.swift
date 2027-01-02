import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import Dovi

/// AE#532: what a Dolby Vision source's own RPU says about the profile its container claims.
///
/// A container record is a claim, and for one class of remux it is a false one: a Profile 5 record over
/// a bitstream whose VUI declares BT.2020 YCbCr with a PQ or HLG transfer. IPT-PQ-c2 has no VUI code
/// point, so a genuine Profile 5 leaves `matrix_coeffs` and `transfer_characteristics` unspecified, and
/// a record that fills them in contradicts itself. Served as the record asks, the decoder reads YCbCr as
/// IPT and the picture comes out green / violet (#4, #176).
///
/// The RPU settles which half is lying, without a heuristic: a Profile 5 RPU cannot carry a residual or
/// an NLQ, so an RPU that carries one was authored for a different profile. libdovi answers it in one
/// field, and the engine already parses RPUs on this path for the Profile 7 conversion.
public enum DolbyVisionRecordAudit {

    private static let nalTypeRPU: UInt8 = 62   // unspec62: Dolby Vision RPU

    /// The profile libdovi reads out of the first RPU in this packet, or nil when the packet carries no
    /// parseable one. Unparseable says nothing rather than guessing: the record stands.
    static func rpuProfile(
        _ packet: UnsafePointer<AVPacket>,
        framing: VideoNALFraming = .lengthPrefixed(size: 4)
    ) -> Int? {
        guard let data = packet.pointee.data, packet.pointee.size > 4 else { return nil }
        let size = Int(packet.pointee.size)

        var result: Int?
        A53SEIParser.forEachNAL(data, size, framing) { nal, len in
            guard result == nil, (nal[0] >> 1) & 0x3F == nalTypeRPU else { return }
            // Behind the CRC and panic-path checks: libdovi aborts the process on some malformed RPUs.
            guard let rpu = DoviRpuGuard.parse(nal, len) else { return }
            defer { dovi_rpu_free(rpu) }
            guard let hdr = dovi_rpu_get_header(rpu) else { return }
            defer { dovi_rpu_free_header(hdr) }
            result = Int(hdr.pointee.guessed_profile)
        }
        return result
    }

    /// Whether this source's container record contradicts its own bitstream, i.e. whether reading the
    /// RPU can tell us anything the record does not. Only a Profile 5 record over a VUI that declares a
    /// BT.2020 YCbCr base with a PQ or HLG transfer qualifies, which is what keeps the audit free for
    /// every other source: a genuine Profile 5 leaves the VUI unspecified and is never read.
    ///
    /// HEVC only. AV1 Profile 10.0 has the same contradiction available in principle, but its RPU rides
    /// in an ITU-T T.35 metadata OBU rather than an `unspec62` NAL, which this walk cannot reach.
    static func recordIsContradicted(
        codecID: AVCodecID,
        dvProfile: Int?,
        colorTransfer: AVColorTransferCharacteristic,
        colorMatrix: AVColorSpace
    ) -> Bool {
        guard codecID == AV_CODEC_ID_HEVC, dvProfile == 5 else { return false }
        return VideoRoutingPolicy.vuiDeclaresYCbCrHDRBase(
            colorTransfer: colorTransfer, colorMatrix: colorMatrix)
    }

    /// The profile the route should believe, or nil to leave the record standing.
    ///
    /// Only a contradiction is a correction: an RPU that agrees with the record, an RPU that could not be
    /// read, and a profile this engine has no route for all leave the record alone. 7 and 8 are the two
    /// answers worth acting on, and both already have a route, so the correction costs no new packaging:
    /// a 7 takes the Profile 7 branch (RPU conversion on a Dolby Vision display, the HDR10 base without
    /// one) and an 8 takes the Profile 8.1 branch, whose compatibility rewrite turns the record's
    /// compatibility 0 into the 1 it should have carried.
    static func correctedProfile(record: Int?, rpu: Int?) -> Int? {
        guard record == 5, let rpu, rpu != record else { return nil }
        return (rpu == 7 || rpu == 8) ? rpu : nil
    }

    // MARK: - A record over a stream with no RPU (AE#1310)

    /// Whether a source is worth checking for an RPU at all before its Dolby Vision is served.
    ///
    /// Some remuxes keep the container's Profile 7 or 8 record after the RPU and the enhancement layer
    /// were dropped from the bitstream. Served as Dolby Vision (P7 converted to 8.1, or 8.1 as it is),
    /// the init carries a `dvvC` and AVPlayer's Dolby Vision decoder presents nothing: the clock runs,
    /// no frame is ever ready. Measured on macOS 27 with a La La Land Profile 7 excerpt whose NAL 62
    /// and 63 units were filtered out: 0 frames in 12 s as Dolby Vision, 260 as the base layer. The
    /// reporter saw the same on an Apple TV 4K (1st gen).
    ///
    /// Only a source whose base layer can stand on its own qualifies, since the answer is to present
    /// that base layer. HEVC only, because the walk reads `unspec62` NALs (an AV1 RPU rides in a
    /// metadata OBU). Live is left alone, and so is a source whose layers the demuxer assembles itself
    /// (UHD Blu-ray PIDs, dual-track files): its record was written from an enhancement layer the
    /// demuxer saw. A session that starts on `.baseLayerOnly` is checked too, so a later correction to
    /// `.automatic` on a custom reader, which rebuilds without a new probe, still knows.
    static func rpuAbsenceIsWorthChecking(
        codecID: AVCodecID,
        baseLayerPresentable: Bool,
        isLive: Bool,
        demuxerAssemblesLayers: Bool
    ) -> Bool {
        codecID == AV_CODEC_ID_HEVC && baseLayerPresentable && !isLive && !demuxerAssemblesLayers
    }

    /// The handling a session plays under once the RPU check has run: the base layer when the stream
    /// carries no RPU, whatever the host asked for, because there is no Dolby Vision to present.
    static func sessionHandling(
        option: DolbyVisionHandling, routedProfile: Int?, rpuMissing: Bool
    ) -> DolbyVisionHandling {
        rpuMissing ? .baseLayerOnly : option.resolved(forDolbyVisionProfile: routedProfile)
    }

    /// Whether any NAL in this packet is an RPU (`unspec62`). Presence only, no parse: the decoder
    /// cares whether one is there.
    ///
    /// Walked in the framing the config record names and, failing that, in the other one. The record
    /// and the packets can disagree (#365: an Annex-B record over length-prefixed packets), and a walk
    /// in the wrong framing finds nothing, which here would strip a genuine source's Dolby Vision. A
    /// stray match in the wrong framing only keeps the record, which is the safe side.
    static func carriesRPU(_ packet: UnsafePointer<AVPacket>, framing: VideoNALFraming) -> Bool {
        guard let data = packet.pointee.data, packet.pointee.size > 2 else { return false }
        let size = Int(packet.pointee.size)
        let other: VideoNALFraming = framing == .annexB ? .lengthPrefixed(size: 4) : .annexB
        for candidate in [framing, other] {
            var found = false
            A53SEIParser.forEachNAL(data, size, candidate) { nal, len in
                if !found, len > 0, (nal[0] >> 1) & 0x3F == nalTypeRPU { found = true }
            }
            if found { return true }
        }
        return false
    }

    /// Video packets to see before calling the RPU missing. A Dolby Vision stream has one on every
    /// picture and the walk stops at the first, so a real source costs one packet. The slack covers
    /// a damaged mux that drops some: the worst one measured (the remux `DoviRpuGapFiller` was written
    /// for, 11 of every 24 pictures without an RPU) missed four in a row, never eight.
    static let rpuAbsenceVideoPacketBudget = 8
    /// Ceilings on what the peek holds in memory. Peeked packets stay queued for playback, so this
    /// is RAM, not network. The packet count is generous on purpose: TrueHD in Matroska arrives as
    /// about 1100 packets a second (measured on an ffmpeg mux, 24 video packets beside it), so eight
    /// video packets sit among some 370 audio ones. A fuse of 128 ended the walk after three pictures
    /// and left the picture black. The byte budget is what bounds the memory.
    static let rpuAbsencePacketFuse = 4096
    static let rpuAbsenceByteBudget = 32 * 1024 * 1024

    /// Counts what the head of the stream says, one packet at a time.
    struct HeadRPUSurvey {
        let videoStreamIndex: Int32
        let framing: VideoNALFraming
        private(set) var videoPackets = 0
        private(set) var packets = 0
        private(set) var bytes = 0
        private(set) var foundRPU = false

        /// True once the survey has an answer or hit a ceiling.
        mutating func observe(_ packet: UnsafePointer<AVPacket>) -> Bool {
            packets += 1
            bytes += Int(max(packet.pointee.size, 0))
            if packet.pointee.stream_index == videoStreamIndex {
                videoPackets += 1
                if DolbyVisionRecordAudit.carriesRPU(packet, framing: framing) { foundRPU = true }
            }
            return foundRPU
                || videoPackets >= DolbyVisionRecordAudit.rpuAbsenceVideoPacketBudget
                || packets >= DolbyVisionRecordAudit.rpuAbsencePacketFuse
                || bytes >= DolbyVisionRecordAudit.rpuAbsenceByteBudget
        }

        /// true: the full video budget went by without an RPU. false: one turned up. nil: the walk
        /// ended early (end of source, a read error, a ceiling), which is no evidence, so the record
        /// stands.
        var rpuMissing: Bool? {
            if foundRPU { return false }
            return videoPackets >= DolbyVisionRecordAudit.rpuAbsenceVideoPacketBudget ? true : nil
        }
    }

    /// Looks at the first video packets of the session's own probe demuxer for an RPU. Peeks, so
    /// playback gets the same packets next and nothing seeks. Blocking; call off the main actor.
    static func headLacksRPU(demuxer: Demuxer, videoStreamIndex: Int32) -> Bool? {
        guard let stream = demuxer.stream(at: videoStreamIndex) else { return nil }
        let codecpar = stream.pointee.codecpar
        var survey = HeadRPUSurvey(
            videoStreamIndex: videoStreamIndex,
            framing: A53SEIParser.nalFraming(
                codec: .hevc, extradata: codecpar?.pointee.extradata,
                size: Int(codecpar?.pointee.extradata_size ?? 0)))
        try? demuxer.peekPackets(maxPackets: rpuAbsencePacketFuse) { packet in
            survey.observe(packet)
        }
        return survey.rpuMissing
    }

    // MARK: - A record the container never wrote

    /// Whether a stream with NO Dolby Vision record is worth reading for one. The mirror image of
    /// `recordIsContradicted`: some Matroska releases are Profile 5 (IPT-PQ-c2, no base layer) with the
    /// `BlockAdditionMapping` dropped, and with nothing else declaring HDR either, so the source loads as
    /// plain SDR and the IPT picture is decoded as YCbCr (violet / green).
    ///
    /// The pairing is narrow on purpose, so the audit stays free for everything else: HEVC, no record,
    /// 10-bit 4:2:0, and a VUI that says nothing at all (transfer, matrix and primaries all unspecified).
    /// A file that names any colour description is a file whose author described it, and the RPU is not
    /// consulted. Ordinary SDR and HDR10 remuxes all carry a description and never reach a packet read.
    static func recordlessProfile5IsCandidate(
        codecID: AVCodecID,
        hasRecord: Bool,
        pixelFormat: Int32,
        colorTransfer: AVColorTransferCharacteristic,
        colorMatrix: AVColorSpace,
        colorPrimaries: AVColorPrimaries
    ) -> Bool {
        guard codecID == AV_CODEC_ID_HEVC, !hasRecord,
              pixelFormat == AV_PIX_FMT_YUV420P10LE.rawValue else { return false }
        return colorTransfer == AVCOL_TRC_UNSPECIFIED
            && colorMatrix == AVCOL_SPC_UNSPECIFIED
            && colorPrimaries == AVCOL_PRI_UNSPECIFIED
    }

    /// Whether the RPU proves a recordless candidate is Profile 5. Anything else, including an RPU that
    /// could not be read, is no evidence and leaves the source as it was.
    static func rpuProvesProfile5(_ rpu: Int?) -> Bool { rpu == 5 }

    /// Append the record a Profile 5 container would have carried to `codecpar`, through the same
    /// `coded_side_data` list a demuxed record lives in, so every reader of it (`dvConfig`, the route
    /// policy, the segment muxer's `dvcC`) sees a genuine Profile 5 record. Profile 5, level 6 (the level
    /// the route defaults to when a record carries none), RPU present, no enhancement layer, base layer
    /// present, signal compatibility 0. Returns false if the allocation failed.
    @discardableResult
    static func synthesizeProfile5Record(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) -> Bool {
        synthesizeRecord(codecpar, RecordShape(profile: 5, compatibility: 0), level: 6)
    }

    struct RecordShape: Equatable {
        let profile: UInt8
        let compatibility: UInt8
    }

    static func synthesizeRecord(
        _ codecpar: UnsafeMutablePointer<AVCodecParameters>, _ shape: RecordShape, level: Int
    ) -> Bool {
        let size = MemoryLayout<AVDOVIDecoderConfigurationRecord>.size
        guard let item = av_packet_side_data_new(
            &codecpar.pointee.coded_side_data, &codecpar.pointee.nb_coded_side_data,
            AV_PKT_DATA_DOVI_CONF, size, 0),
              let raw = item.pointee.data else { return false }
        memset(raw, 0, size)
        raw.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { rec in
            rec.pointee.dv_version_major = 1
            rec.pointee.dv_version_minor = 0
            rec.pointee.dv_profile = shape.profile
            rec.pointee.dv_level = UInt8(level)
            rec.pointee.rpu_present_flag = 1
            rec.pointee.el_present_flag = 0
            rec.pointee.bl_present_flag = 1
            rec.pointee.dv_bl_signal_compatibility_id = shape.compatibility
        }
        return true
    }

    /// The record an MPEG-TS copy of a Dolby Vision film lost. A media server's ffmpeg writes no Dolby
    /// Vision descriptor into the segments of its HLS copy (Jellyfin and Emby, measured), while every
    /// picture keeps its RPU. nil when the RPU and the picture's own colour do not name one shape.
    ///
    /// Profile 7 is left out: its copy still carries the enhancement layer, and its record would have to
    /// say which kind.
    static func recordLostInTransportStream(rpuProfile: Int?, transfer: AVColorTransferCharacteristic) -> RecordShape? {
        switch (rpuProfile, transfer) {
        case (5, AVCOL_TRC_UNSPECIFIED): return RecordShape(profile: 5, compatibility: 0)
        case (8, AVCOL_TRC_SMPTE2084): return RecordShape(profile: 8, compatibility: 1)
        case (8, AVCOL_TRC_ARIB_STD_B67): return RecordShape(profile: 8, compatibility: 4)
        default: return nil
        }
    }

    /// Writes that record for the finite HLS ingest. Peeks at the packets playback gets next, since the
    /// reader has no second cursor and a second open would cost the server another start. Every open of
    /// the reader repeats it, so a rebuilt session sees the same stream.
    static func addRecordLostInTransportStream(demuxer: Demuxer, streamIndex: Int32) {
        guard let stream = demuxer.stream(at: streamIndex), let codecpar = stream.pointee.codecpar,
              codecpar.pointee.codec_id == AV_CODEC_ID_HEVC,
              codecpar.pointee.format == AV_PIX_FMT_YUV420P10LE.rawValue,
              !(0..<Int(codecpar.pointee.nb_coded_side_data)).contains(where: {
                  codecpar.pointee.coded_side_data?[$0].type == AV_PKT_DATA_DOVI_CONF
              }) else { return }
        let framing = A53SEIParser.nalFraming(
            codec: .hevc, extradata: codecpar.pointee.extradata, size: Int(codecpar.pointee.extradata_size))
        var survey = HeadRPUSurvey(videoStreamIndex: streamIndex, framing: framing)
        var profile: Int?
        try? demuxer.peekPackets(maxPackets: rpuAbsencePacketFuse) { packet in
            if packet.pointee.stream_index == streamIndex { profile = rpuProfile(packet, framing: framing) }
            return survey.observe(packet)
        }
        guard let shape = recordLostInTransportStream(rpuProfile: profile, transfer: codecpar.pointee.color_trc)
        else { return }
        let level = HDR10PlusDolbyVisionMapping.dolbyVisionLevel(
            width: Int(codecpar.pointee.width), height: Int(codecpar.pointee.height),
            framesPerSecond: AetherEngine.detectFrameRate(stream: stream))
        guard synthesizeRecord(codecpar, shape, level: level) else { return }
        EngineLog.emit(
            "[AetherEngine] MPEG-TS HLS: Dolby Vision profile \(shape.profile).\(shape.compatibility) level \(level) "
            + "from the first RPU, the segments name none", category: .engine)
    }

    /// Run the recordless audit on a freshly probed video stream: when it is a candidate, read the first
    /// RPU from a second open of `url` and add the Profile 5 record if it says so. Called by the demuxer
    /// at the end of its own probe, so the load, the HLS producer's own open and every rebuild see the
    /// same stream and none of them needs the verdict carried to it. A failed read is no evidence.
    @discardableResult
    static func addRecordIfProfile5(
        codecpar: UnsafeMutablePointer<AVCodecParameters>, url: URL, extraHeaders: [String: String],
        decryption: ClearKeyDecryption? = nil
    ) -> Bool {
        let hasRecord = (0..<Int(codecpar.pointee.nb_coded_side_data)).contains {
            codecpar.pointee.coded_side_data?[$0].type == AV_PKT_DATA_DOVI_CONF
        }
        guard recordlessProfile5IsCandidate(
            codecID: codecpar.pointee.codec_id, hasRecord: hasRecord,
            pixelFormat: codecpar.pointee.format,
            colorTransfer: codecpar.pointee.color_trc, colorMatrix: codecpar.pointee.color_space,
            colorPrimaries: codecpar.pointee.color_primaries) else { return false }
        let rpu = rpuProfileOfSource(
            url: url, extraHeaders: extraHeaders, decryption: decryption, packetBudget: recordlessPacketBudget)
        guard rpuProvesProfile5(rpu), synthesizeProfile5Record(codecpar) else {
            EngineLog.emit(
                "[AetherEngine] AE#recordless: untagged 10-bit HEVC with no DV record, RPU "
                + (rpu.map { "reads profile \($0)" } ?? "could not be read") + "; left as it was",
                category: .engine)
            return false
        }
        EngineLog.emit(
            "[AetherEngine] AE#recordless: DV profile 5 from the first RPU, container has no record",
            category: .engine)
        return true
    }

    /// How many video packets to walk before giving up. Every frame of a Dolby Vision source carries an
    /// RPU, so the answer is in the first one; the slack is for a container whose head is audio.
    static let auditPacketBudget = 16

    /// The same for the recordless gate, where the slack is paid by the wrong sources. #532 reads packets
    /// only for a record its own VUI already contradicts, which is a source that is broken either way;
    /// the recordless gate is met by every untagged 10-bit HEVC, and an SDR encode with no colour
    /// description is a common shape that walks the whole budget to learn nothing. Measured against an
    /// origin at 150 ms latency and 1 MB/s on a 30 MB untagged 10-bit SDR Matroska: `probe` costs 0.50 s
    /// without the audit, 2.75 s at a budget of 16 and about 1.2 s at 2. A Profile 5 answers in the first
    /// video packet, so four is slack and not budget.
    private static let recordlessPacketBudget = 4

    /// Open the source a second time and read what its first RPU says. nil when the source cannot be
    /// opened, carries no video, or holds no parseable RPU in its first frames, which all mean the same
    /// thing to the caller: the record stands.
    ///
    /// A second open rather than a read from the session's own probe demuxer, because that demuxer is
    /// handed to the software path as it stands and packets taken out of it here would be packets that
    /// path never sees. The audit is gated on `recordIsContradicted`, so this cost is paid by the one
    /// class of source that is already broken without it, and by no other.
    static func rpuProfileOfSource(
        url: URL, extraHeaders: [String: String], decryption: ClearKeyDecryption? = nil,
        packetBudget: Int = auditPacketBudget
    ) -> Int? {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        do {
            try demuxer.open(
                url: url, extraHeaders: extraHeaders,
                profile: .dolbyVisionRecordAuditDemuxer(callerProbesize: nil, callerMaxAnalyzeDuration: nil)
                    .withDecryption(decryption))
        } catch {
            return nil
        }
        return rpuProfile(walking: demuxer, packetBudget: packetBudget)
    }

    /// The walk over an opened demuxer, split out so a test can hand it a counting reader.
    static func rpuProfile(
        walking demuxer: Demuxer, packetBudget: Int = auditPacketBudget,
        byteBudget: Int64 = Int64(walkByteBudget)
    ) -> Int? {
        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0 else { return nil }
        return walkVideoPackets(
            demuxer: demuxer, streamIndex: videoIdx,
            packetBudget: packetBudget, byteBudget: byteBudget
        ) { packet, framing in
            rpuProfile(packet, framing: framing)
        }
    }

    /// Walks the first video packets of an open demuxer for the first RPU of a Profile 7 source and reads
    /// its enhancement-layer type ("FEL" or "MEL"). nil when no packet in the budget carries one.
    ///
    /// Takes the session's own probe demuxer, so the packets read here are packets the caller must not
    /// need afterwards: the caller seeks it back or opens another. The same packet and byte ceilings as
    /// `rpuProfile(walking:)` apply, for the same reason (audit BIT-2, BIT-103).
    static func probeEnhancementLayerType(
        demuxer: Demuxer, streamIndex: Int32, packetBudget: Int = auditPacketBudget,
        byteBudget: Int64 = Int64(walkByteBudget)
    ) -> String? {
        walkVideoPackets(
            demuxer: demuxer, streamIndex: streamIndex,
            packetBudget: packetBudget, byteBudget: byteBudget
        ) { packet, framing in
            DoviRpuConverter.enhancementLayerType(packet, framing: framing)
        }
    }

    private static func walkVideoPackets<T>(
        demuxer: Demuxer,
        streamIndex: Int32,
        packetBudget: Int,
        byteBudget: Int64,
        extract: (UnsafePointer<AVPacket>, VideoNALFraming) -> T?
    ) -> T? {
        guard let stream = demuxer.stream(at: streamIndex) else { return nil }
        let codecpar = stream.pointee.codecpar
        let framing = A53SEIParser.nalFraming(
            codec: .hevc, extradata: codecpar?.pointee.extradata,
            size: Int(codecpar?.pointee.extradata_size ?? 0))

        // Audit BIT-103: Matroska resyncs byte by byte through junk inside one av_read_frame, where
        // neither the packet fuse nor the packet byte count below can see the bytes go by.
        demuxer.beginInputByteBudget(byteBudget)
        defer { demuxer.endInputByteBudget() }

        var walked = 0
        var packetsRead = 0
        var bytesRead = 0
        while walked < packetBudget {
            guard !walkExhausted(packetsRead: packetsRead, bytesRead: bytesRead, packetBudget: packetBudget)
            else { return nil }
            guard let packet = (try? demuxer.readPacket()) ?? nil else { return nil }
            defer {
                av_packet_unref(packet)
                av_packet_free_safe(packet)
            }
            packetsRead += 1
            bytesRead += Int(max(packet.pointee.size, 0))
            guard packet.pointee.stream_index == streamIndex else { continue }
            walked += 1
            if let value = extract(packet, framing) { return value }
        }
        return nil
    }

    /// Audit BIT-2: the walk counted only video packets, so a source that stops delivering video after
    /// its head made every open read the rest of the file. Every packet counts against these instead.
    /// No AVDISCARD_ALL on the other streams: the demuxer would then skip them inside one read, where
    /// neither ceiling can see the bytes go by.
    static let foreignPacketFuseMultiplier = 16
    static let walkByteBudget = 64 * 1024 * 1024
    /// The least packets of any stream a head walk reads. TrueHD has 1200 packets a second, so sound that
    /// starts 0.84 s before the picture puts 1000 of them ahead of the first video packet (AE#1537). This is
    /// about seven seconds of it, and the byte budget still ends a walk through a file without pictures.
    static let foreignPacketFloor = 8192

    static func walkExhausted(packetsRead: Int, bytesRead: Int, packetBudget: Int) -> Bool {
        let (fuse, overflow) = packetBudget.multipliedReportingOverflow(by: foreignPacketFuseMultiplier)
        return packetsRead >= (overflow ? Int.max : max(fuse, foreignPacketFloor)) || bytesRead >= walkByteBudget
    }

    /// The verdict for a source in one call, gate included: opens it, reads the record and the VUI, and
    /// walks packets only when the record is contradicted. nil means the record stands.
    ///
    /// For a caller that has no probe of its own, which is the CLI harness. A session gates on the record
    /// its own probe already read and calls `rpuProfileOfSource` directly, so it does not open the source
    /// a second time for a source there is nothing to audit.
    public static func rpuCorrection(url: URL, extraHeaders: [String: String] = [:]) -> Int? {
        let demuxer = Demuxer()
        do {
            // The full profile, not the audit one: the gate reads the DOVI record and the colour
            // description, and both arrive only with `find_stream_info`. Measured, not assumed: the same
            // fixture comes back with no record at all under `skipStreamInfo`, while the extradata the
            // packet walk needs for its framing survives it, which is why `rpuProfileOfSource` can stay
            // on the cheap open and this cannot.
            try demuxer.open(url: url, extraHeaders: extraHeaders, profile: .playback)
        } catch {
            demuxer.close()
            return nil
        }
        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0, let stream = demuxer.stream(at: videoIdx),
              let codecpar = stream.pointee.codecpar else {
            demuxer.close()
            return nil
        }
        let record = AetherEngine.dvConfig(stream: stream)
        let contradicted = recordIsContradicted(
            codecID: codecpar.pointee.codec_id, dvProfile: record?.profile,
            colorTransfer: codecpar.pointee.color_trc, colorMatrix: codecpar.pointee.color_space)
        demuxer.close()
        guard contradicted else { return nil }
        return correctedProfile(record: record?.profile,
                                rpu: rpuProfileOfSource(url: url, extraHeaders: extraHeaders))
    }
}
