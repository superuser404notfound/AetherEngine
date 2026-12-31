import Foundation
import AetherLibavcodec
import AetherLibavutil
import Dovi

/// Generates Profile 8.1 RPUs with libdovi's own generator (`dovi_generate_from_json`, the `GenerateConfig`
/// behind `dovi_tool generate`), two per shot: the scene-cut RPU a shot opens with and the RPU of every
/// picture after it. HDR10+ is per scene, so a title needs a handful of these, and each pair is generated
/// once and kept.
final class DolbyVisionRPUGenerator {

    struct Pair {
        let sceneCut: [UInt8]
        let continuation: [UInt8]
    }

    let level6: HDR10PlusDolbyVisionMapping.Level6
    let primaryIndex: Int?
    private var cache: [HDR10PlusDolbyVisionMapping.Level1: Pair] = [:]
    /// Enough for the shots of a long title; a source that varies per picture (no scenes at all) is bounded.
    private let cacheLimit = 512
    private(set) var generatedCount = 0
    private(set) var lastError: String?

    init(level6: HDR10PlusDolbyVisionMapping.Level6, primaryIndex: Int?) {
        self.level6 = level6
        self.primaryIndex = primaryIndex
    }

    /// The complete unspec62 NAL (header included, emulation prevention applied) for a picture with this
    /// L1, or nil when libdovi refused the configuration.
    func rpuNAL(for level1: HDR10PlusDolbyVisionMapping.Level1, opensShot: Bool) -> [UInt8]? {
        let pair: Pair
        if let cached = cache[level1] {
            pair = cached
        } else {
            let json = HDR10PlusDolbyVisionMapping.generateConfigJSON(
                level1: level1, level6: level6, primaryIndex: primaryIndex)
            guard let generated = Self.generatePair(json: json, error: &lastError) else { return nil }
            if cache.count >= cacheLimit { cache.removeAll(keepingCapacity: true) }
            cache[level1] = generated
            generatedCount += 1
            pair = generated
        }
        return opensShot ? pair.sceneCut : pair.continuation
    }

    static func generatePair(json: String, error: inout String?) -> Pair? {
        guard let list = json.withCString({ dovi_generate_from_json($0) }) else {
            error = "dovi_generate_from_json returned nothing"
            return nil
        }
        defer { dovi_rpu_list_free(list) }
        if let message = list.pointee.error {
            error = String(cString: message)
            return nil
        }
        guard list.pointee.len == 2, let entries = list.pointee.list else {
            error = "dovi_generate_from_json generated \(list.pointee.len) RPUs, expected 2"
            return nil
        }
        var nals: [[UInt8]] = []
        for index in 0..<2 {
            guard let rpu = entries[index], let written = dovi_write_unspec62_nalu(rpu) else {
                error = "dovi_write_unspec62_nalu failed"
                return nil
            }
            defer { dovi_data_free(written) }
            guard let bytes = written.pointee.data, written.pointee.len > 2 else {
                error = "dovi_write_unspec62_nalu wrote nothing"
                return nil
            }
            nals.append(Array(UnsafeBufferPointer(start: bytes, count: written.pointee.len)))
        }
        return Pair(sceneCut: nals[0], continuation: nals[1])
    }
}

/// Per-session packet rewrite for `LoadOptions.convertsHDR10PlusToDolbyVision`: each HEVC access unit gets
/// one Profile 8.1 RPU, derived from the access unit's own HDR10+ and appended as its last NAL unit, which is
/// where a Dolby Vision RPU lives (only an end of sequence or end of bitstream unit stays behind it). Everything else in the packet, the HDR10+ SEI included, passes through
/// byte for byte.
///
/// A picture without HDR10+ of its own keeps its shot's metadata. Before the first HDR10+ picture the shot
/// is the base layer's static metadata (MaxCLL / MaxFALL, or the mastering peak), so no picture of a
/// session that serves Dolby Vision goes out without an RPU.
///
/// Not thread-safe: one instance belongs to one producer read loop (or one I-frame read).
final class HDR10PlusDolbyVisionInjector {

    enum Outcome: Equatable {
        /// An RPU was appended; `opensShot` when it is the scene-cut one.
        case injected(opensShot: Bool)
        /// The packet already carries an RPU (unspec62); left as it is.
        case alreadyDolbyVision
        /// libdovi produced no RPU, or the packet holds no picture.
        case noRPU
        /// A framing this rewrite does not emit (a 1/2/3-byte length prefix).
        case unsupportedFraming
    }

    private static let nalTypeRPU: UInt8 = 62
    static let lengthPrefixSize = 4

    private let generator: DolbyVisionRPUGenerator
    private let peakSource: HDR10PlusDolbyVisionMapping.PeakSource
    private var currentLevel1: HDR10PlusDolbyVisionMapping.Level1
    private var tracker = HDR10PlusDolbyVisionMapping.SceneCutTracker()
    private(set) var injectedCount = 0
    private(set) var framesFromHDR10Plus = 0

    init(generator: DolbyVisionRPUGenerator, peakSource: HDR10PlusDolbyVisionMapping.PeakSource = .histogram) {
        self.generator = generator
        self.peakSource = peakSource
        self.currentLevel1 = Self.staticLevel1(generator.level6)
    }

    /// The L1 a picture gets before any HDR10+: the base layer's own static statement of its peak and
    /// average, through the same encoding and clamp.
    static func staticLevel1(_ level6: HDR10PlusDolbyVisionMapping.Level6) -> HDR10PlusDolbyVisionMapping.Level1 {
        let peak = level6.maxCLL > 0 ? level6.maxCLL : level6.maxMasteringLuminance
        return HDR10PlusDolbyVisionMapping.clamped(.init(
            minPQ: 0,
            maxPQ: HDR10PlusDolbyVisionMapping.pq12(Double(peak)),
            avgPQ: HDR10PlusDolbyVisionMapping.pq12(Double(max(level6.maxFALL, 0)))))
    }

    func process(_ packet: UnsafeMutablePointer<AVPacket>, framing: VideoNALFraming) -> Outcome {
        guard let data = packet.pointee.data, packet.pointee.size > 2 else { return .noRPU }
        let size = Int(packet.pointee.size)
        switch framing {
        case .annexB: break
        case .lengthPrefixed(let width): guard width == Self.lengthPrefixSize else { return .unsupportedFraming }
        }
        let base = UnsafePointer(data)

        var hasPicture = false
        var hasRPU = false
        var insertion = size
        A53SEIParser.forEachNAL(base, size, framing) { nal, length in
            guard length >= 2 else { return }
            let type = (nal[0] >> 1) & 0x3F
            if type < 32 { hasPicture = true }
            if type == Self.nalTypeRPU { hasRPU = true }
            // EOS (36) and EOB (37) close the access unit, and what follows them belongs to the next one.
            if (type == 36 || type == 37), insertion == size {
                switch framing {
                case .annexB: insertion = max(0, (nal - base) - 3)
                case .lengthPrefixed: insertion = (nal - base) - Self.lengthPrefixSize
                }
            }
        }
        guard !hasRPU else { return .alreadyDolbyVision }
        guard hasPicture else { return .noRPU }

        if let stats = HDR10PlusMetadataScan.frameStats(packet, codecID: AV_CODEC_ID_HEVC, framing: framing),
           let level1 = HDR10PlusDolbyVisionMapping.level1(stats, peakSource: peakSource) {
            currentLevel1 = level1
            framesFromHDR10Plus += 1
        }
        let pts = packet.pointee.pts == Int64.min ? nil : packet.pointee.pts
        let opensShot = tracker.opensShot(pts: pts, level1: currentLevel1)
        guard let rpu = generator.rpuNAL(for: currentLevel1, opensShot: opensShot) else { return .noRPU }

        let prefix: [UInt8]
        switch framing {
        case .annexB:
            prefix = [0, 0, 0, 1]
        case .lengthPrefixed:
            let n = rpu.count
            prefix = [UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
        }
        let total = size + prefix.count + rpu.count
        let pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let newRef = av_buffer_alloc(total + pad), let dst = newRef.pointee.data else { return .noRPU }
        memcpy(dst, base, insertion)
        prefix.withUnsafeBufferPointer { _ = memcpy(dst + insertion, $0.baseAddress!, $0.count) }
        rpu.withUnsafeBufferPointer { _ = memcpy(dst + insertion + prefix.count, $0.baseAddress!, $0.count) }
        memcpy(dst + insertion + prefix.count + rpu.count, base + insertion, size - insertion)
        memset(dst + total, 0, pad)   // decoders read past size
        av_buffer_unref(&packet.pointee.buf)
        packet.pointee.buf = newRef
        packet.pointee.data = newRef.pointee.data
        packet.pointee.size = Int32(total)
        injectedCount += 1
        return .injected(opensShot: opensShot)
    }
}

/// Whether a session converts HDR10+ to Dolby Vision, decided at load, before the display is asked for a mode.
enum HDR10PlusDolbyVisionPolicy {

    /// The source half: HEVC with a PQ transfer and no Dolby Vision record of its own. Whether it carries
    /// HDR10+ is `headCarriesHDR10Plus`'s question.
    static func sourceIsEligible(codecID: AVCodecID, hasDolbyVisionRecord: Bool,
                                 colorTransfer: AVColorTransferCharacteristic) -> Bool {
        codecID == AV_CODEC_ID_HEVC && !hasDolbyVisionRecord && colorTransfer == AVCOL_TRC_SMPTE2084
    }

    /// The options half, read again by an in-place rebuild: the host asked, and nothing else it asked for
    /// contradicts it. `.baseLayerOnly` is a wish for no Dolby Vision, and a stripped session has no HDR10+.
    static func optionsAllow(_ options: LoadOptions) -> Bool {
        options.convertsHDR10PlusToDolbyVision && !options.isLive
            && options.preferredDecodePath != .software
            && options.dolbyVisionHandling != .baseLayerOnly && options.hdr10PlusHandling == .keep
    }

    /// Everything but the HDR10+ itself. The conversion lives in the native path's segment producer, so the
    /// session has to be one that path serves.
    static func worthReadingHead(
        options: LoadOptions, displayPresentsDolbyVision: Bool, sourceEligible: Bool
    ) -> Bool {
        optionsAllow(options) && displayPresentsDolbyVision && sourceEligible
    }

    /// Video packets to look at. HDR10+ is per picture, so a carrying source answers on the first one.
    static let headVideoPacketBudget = 8
    /// Packets of any stream, for a file whose sound starts before its picture (AE#1537).
    static let headPacketFuse = DolbyVisionRecordAudit.foreignPacketFloor
    /// Bytes of those packets. A peek holds what it looked at in memory until playback takes it.
    static let headByteBudget = 32 * 1024 * 1024

    /// Shows `inspect` the first video packets, up to `headVideoPacketBudget` of them, until it returns true.
    private static func peekVideoHead(
        _ demuxer: Demuxer, streamIndex: Int32, _ inspect: (UnsafeMutablePointer<AVPacket>) -> Bool
    ) {
        var videoPackets = 0
        var bytes = 0
        try? demuxer.peekPackets(maxPackets: headPacketFuse) { packet in
            bytes += Int(max(packet.pointee.size, 0))
            guard packet.pointee.stream_index == streamIndex else { return bytes >= headByteBudget }
            videoPackets += 1
            return inspect(packet) || videoPackets >= headVideoPacketBudget || bytes >= headByteBudget
        }
    }

    /// Whether the first video packets of the session's own probe demuxer carry HDR10+ this conversion can
    /// serve. Peeks, so playback gets the same packets next and nothing seeks. Blocking; call off the main
    /// actor. After this answer the display and the manifest say Dolby Vision, and Apple's decoder drops
    /// pictures without an RPU, so everything that could keep the RPUs away is asked here:
    /// - RPUs (62) or enhancement-layer units (63) already in the stream: Dolby Vision whose container record
    ///   got lost, possibly Profile 7, which must not go out as 8.1.
    /// - A NAL length prefix the injector does not write.
    /// - A static half libdovi refuses.
    static func headCarriesHDR10Plus(demuxer: Demuxer, videoStreamIndex: Int32) -> Bool {
        guard let stream = demuxer.stream(at: videoStreamIndex),
              let codecpar = stream.pointee.codecpar else { return false }
        let framing = A53SEIParser.nalFraming(
            codec: .hevc, extradata: codecpar.pointee.extradata, size: Int(codecpar.pointee.extradata_size))
        if case .lengthPrefixed(let width) = framing, width != HDR10PlusDolbyVisionInjector.lengthPrefixSize {
            return false
        }
        var found = false
        var carriesDolbyVision = false
        peekVideoHead(demuxer, streamIndex: videoStreamIndex) { packet in
            if carriesDolbyVisionUnits(packet, framing: framing) { carriesDolbyVision = true }
            found = found || HDR10PlusMetadataScan.packetCarriesHDR10Plus(packet, codecParameters: codecpar)
            return carriesDolbyVision || found
        }
        guard found, !carriesDolbyVision else { return false }
        let statics = staticMetadata(demuxer: demuxer, videoStreamIndex: videoStreamIndex, codecpar: codecpar)
        let generator = DolbyVisionRPUGenerator(level6: statics.level6, primaryIndex: statics.primaryIndex)
        guard generator.rpuNAL(for: HDR10PlusDolbyVisionInjector.staticLevel1(statics.level6), opensShot: true) != nil else {
            EngineLog.emit("[HDR10PlusDolbyVision] libdovi wrote no RPU for this source: "
                           + (generator.lastError ?? "no reason given"), category: .engine)
            return false
        }
        return true
    }

    static func carriesDolbyVisionUnits(_ packet: UnsafePointer<AVPacket>, framing: VideoNALFraming) -> Bool {
        guard let data = packet.pointee.data, packet.pointee.size > 2 else { return false }
        var found = false
        A53SEIParser.forEachNAL(data, Int(packet.pointee.size), framing) { nal, length in
            guard length >= 2 else { return }
            let type = (nal[0] >> 1) & 0x3F
            if type == 62 || type == 63 { found = true }
        }
        return found
    }

    /// The static half of every RPU. The container's values come first, then the SEI in the `hvcC`, then the
    /// SEI of the first pictures, which is the only place a transport stream has them. Peeks like
    /// `headCarriesHDR10Plus`, and only while something is missing.
    static func staticMetadata(
        demuxer: Demuxer, videoStreamIndex: Int32, codecpar: UnsafePointer<AVCodecParameters>
    ) -> HDR10PlusDolbyVisionMapping.Conversion {
        var values = HDR10StaticMetadataSEI.declared(by: codecpar).values
        if !values.isComplete {
            let framing = A53SEIParser.nalFraming(
                codec: .hevc, extradata: codecpar.pointee.extradata, size: Int(codecpar.pointee.extradata_size))
            peekVideoHead(demuxer, streamIndex: videoStreamIndex) { packet in
                if let data = packet.pointee.data, packet.pointee.size > 0 {
                    values = values.filling(from: HDR10StaticMetadataSEI.scan(
                        data, size: Int(packet.pointee.size), codec: .hevc, framing: framing))
                }
                return values.isComplete
            }
        }
        var result = conversion(from: values)
        // A container may state the luminance without the primaries, which `declared` treats as nothing.
        if values.masteringDisplay == nil,
           let item = av_packet_side_data_get(codecpar.pointee.coded_side_data, codecpar.pointee.nb_coded_side_data,
                                              AV_PKT_DATA_MASTERING_DISPLAY_METADATA),
           let raw = item.pointee.data, item.pointee.size >= MemoryLayout<AVMasteringDisplayMetadata>.size {
            let metadata = raw.withMemoryRebound(to: AVMasteringDisplayMetadata.self, capacity: 1) { $0.pointee }
            if metadata.has_luminance != 0, metadata.max_luminance.den != 0, metadata.min_luminance.den != 0,
               metadata.max_luminance.num > 0 {
                result.level6.maxMasteringLuminance = Int(av_q2d(metadata.max_luminance).rounded())
                result.level6.minMasteringLuminance = Int((av_q2d(metadata.min_luminance) * 10_000).rounded())
            }
        }
        return result
    }

    /// Level 6 and the Level 9 index from the two HDR10 SEI payloads. What is missing keeps the generator's
    /// default.
    static func conversion(from values: HDR10StaticMetadataSEI.Values) -> HDR10PlusDolbyVisionMapping.Conversion {
        var level6 = HDR10PlusDolbyVisionMapping.Level6.generatorDefault
        var primaryIndex: Int?
        if let statics = HDR10StaticMetadata(masteringDisplayColorVolume: values.masteringDisplay,
                                             contentLightLevel: values.contentLightLevel) {
            if statics.masteringPeakNits > 0 {
                level6.maxMasteringLuminance = Int(statics.masteringPeakNits.rounded())
                level6.minMasteringLuminance = Int((statics.masteringMinNits * 10_000).rounded())
            }
            level6.maxCLL = statics.maxCLL
            level6.maxFALL = statics.maxFALL
        }
        if let bytes = values.masteringDisplay.map({ [UInt8]($0) }), bytes.count == HDR10StaticMetadataSEI.masteringDisplaySize {
            // Green, blue, red, white in the SEI; red, green, blue, white in the table.
            let xy = [8, 10, 0, 2, 4, 6, 12, 14].map { Double(Int(bytes[$0]) << 8 | Int(bytes[$0 + 1])) / 50_000 }
            primaryIndex = HDR10PlusDolbyVisionMapping.primaryIndex(xy)
        }
        return .init(level6: level6, primaryIndex: primaryIndex)
    }

    /// The load's log line for a host that asked.
    static func outcomeDescription(
        options: LoadOptions, displayPresentsDolbyVision: Bool, sourceEligible: Bool, converts: Bool
    ) -> String {
        if converts { return "converting, the source carries HDR10+ and the display presents Dolby Vision; served as Profile 8.1" }
        if !displayPresentsDolbyVision { return "not converting, the display does not present Dolby Vision" }
        if !sourceEligible { return "not converting, the source is not HEVC PQ without Dolby Vision" }
        if !optionsAllow(options) {
            return "not converting, a live or software-path session, or one that asks for no Dolby Vision or no HDR10+"
        }
        return "not converting, no HDR10+ this conversion can serve in the source's first video packets"
    }
}
