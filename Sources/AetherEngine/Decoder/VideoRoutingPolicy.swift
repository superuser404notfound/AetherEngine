import AetherLibavcodec
import AetherLibavutil

/// Pure codec-and-field-order routing decision extracted from AetherEngine.load's dispatch so it is
/// unit-testable. Native carries HEVC, H.264 and HW-decodable AV1; every other video codec is
/// software. The #107 rule sits on top: interlaced H.264 goes software too, so DeinterlaceFilter
/// (bwdif) can deinterlace it. tvOS AVPlayer does not deinterlace, so 1080i broadcast otherwise combs.
enum VideoRoutingPolicy {

    /// HEVC Dolby Vision profiles whose base layer is IPT-PQ-c2 and has no colour of its own: Profile 5,
    /// and Profile 20, Dolby Vision on MV-HEVC (3D). Profile 20's base view is a Profile 5 base view
    /// with a Profile 5 RPU (`dovi_tool` reads the RPU of a real sample as 5), and its second view
    /// travels in NAL units of its own layer, so everything that holds for 5 holds for 20.
    static func hevcDolbyVisionHasIPTBase(_ dvProfile: Int?) -> Bool {
        dvProfile == 5 || dvProfile == 20
    }

    /// The largest picture this platform is handed at its full size, in luma samples. On tvOS, AVPlayer keeps
    /// a queue of full-size frames for the compositor, and a 10-bit 7680x4320 frame is about 100 MB: on an
    /// Apple TV 4K (1st generation, tvOS 26.6.1) VideoToolbox accepts the format and playback starts, then
    /// the system's render server passes its 2112 MB limit within seconds and takes the app with it.
    static let largestFullSizePicture = 4096 * 2304

    /// True when a picture has to be made smaller while it is decoded, which only the software host can ask for.
    static func decodesBelowItsSize(width: Int, height: Int, isTelevision: Bool) -> Bool {
        isTelevision && width > 0 && height > 0 && width * height > largestFullSizePicture
    }

    /// The size a too large picture is decoded to: inside 3840x2160, its aspect kept,
    /// even on both sides for 4:2:0. Nil when the picture is taken at its own size.
    static func reducedDecodeSize(width: Int, height: Int, isTelevision: Bool) -> (width: Int, height: Int)? {
        guard decodesBelowItsSize(width: width, height: height, isTelevision: isTelevision) else { return nil }
        let scale = min(3840.0 / Double(width), 2160.0 / Double(height))
        func even(_ side: Int) -> Int { max(2, Int((Double(side) * scale / 2).rounded(.down)) * 2) }
        return (even(width), even(height))
    }

    #if os(tvOS)
    static let isTelevision = true
    #else
    static let isTelevision = false
    #endif

    /// Field orders that indicate interlaced content warranting software deinterlacing.
    static let interlacedFieldOrders: Set<AVFieldOrder> = [
        AV_FIELD_TT, AV_FIELD_BB, AV_FIELD_TB, AV_FIELD_BT
    ]

    /// Whether the Profile 7 dual-layer route is both requested and possible, which is everything that
    /// decides it except the stream's `el_type`. `requiresSoftwarePath` adds the FEL condition; the load
    /// asks this one first, so the `el_type` probe (a packet scan and a seek) only runs when its answer
    /// can change the route. A nil `canHardwareDecode` assumes hardware decode.
    static func dualLayerRouteIsWanted(
        codecID: AVCodecID,
        dvProfile: Int?,
        dolbyVisionHandling: DolbyVisionHandling,
        preferDualLayerDolbyVision: Bool,
        canHardwareDecode: (() -> Bool)?
    ) -> Bool {
        guard codecID == AV_CODEC_ID_HEVC, dvProfile == 7,
              preferDualLayerDolbyVision, DualLayerRouteDecision.isBuiltIn,
              dolbyVisionHandling == .automatic else { return false }
        return canHardwareDecode?() ?? true
    }

    /// True when a video codec must use the software decode path (SoftwarePlaybackHost) instead of
    /// native AVPlayer. `av1Available` is `VTCapabilityProbe.av1Available` (HW AV1 decode support).
    /// Evaluated only for AV1; registering its decoder must not delay unrelated formats.
    /// #150: `spsIndicatesInterlaced` (SPS frame_mbs_only_flag == 0) breaks the tie when the demuxer's
    /// field_order probe stays UNKNOWN; a concrete PROGRESSIVE probe analyzed actual frames and wins.
    /// A false positive costs an unnecessary SW decode (deint=interlaced passes progressive frames
    /// through untouched), never a wrong deinterlace. #232 narrows that class: on a seekable VOD
    /// source the declaration is checked against decoded frames before it routes (see
    /// `InterlaceProbe` and `routesSoftwareForDeclaredInterlace`).
    ///
    /// FFmpegBuild#1: the native side is an allowlist, not a denylist. `HLSVideoEngine` refuses
    /// anything that is not HEVC / H.264 / HW-decodable AV1 (`unsupportedCodec`), so a codec that is
    /// merely absent from the software list did not fall back, it failed the load. That took every
    /// codec nobody had enumerated (qtrle, ProRes, MJPEG, Theora, the QuickTime long tail) to the one
    /// path that cannot play it, while the software path decodes them. Only `AV_CODEC_ID_NONE` stays
    /// native by default: an audio-only source probes as NONE and has no video route to get wrong.
    static func requiresSoftwarePath(
        codecID: AVCodecID,
        fieldOrder: AVFieldOrder,
        av1Available: @autoclosure () -> Bool,
        spsIndicatesInterlaced: Bool = false,
        stereo3DType: AVStereo3DType? = nil,
        dvProfile: Int? = nil,
        dolbyVisionHandling: DolbyVisionHandling = .automatic,
        preferDualLayerDolbyVision: Bool = false,
        canHardwareDecode: (() -> Bool)? = nil,
        elType: String? = nil
    ) -> Bool {
        // Profile 7 FEL dual-layer Metal reconstruction routes to the software host pipeline
        // when preferDualLayerDolbyVision is enabled, dolbyVisionHandling is .automatic, and hardware decode is confirmed (or assumed true if closure
        // not provided).
        // Only elType == "FEL" routes to software; MEL, nil, or unknown stay native
        // (the 8.1 conversion where the display takes Dolby Vision, the HDR10 base layer where it does
        // not; the conversion is lossless only for MEL).
        // If dolbyVisionHandling is .baseLayerOnly, it also stays native (HDR10 base layer).
        if codecID == AV_CODEC_ID_HEVC, dvProfile == 7 {
            return elType == "FEL" && dualLayerRouteIsWanted(
                codecID: codecID,
                dvProfile: dvProfile,
                dolbyVisionHandling: dolbyVisionHandling,
                preferDualLayerDolbyVision: preferDualLayerDolbyVision,
                canHardwareDecode: canHardwareDecode
            )
        }
        switch codecID {
        case AV_CODEC_ID_NONE, AV_CODEC_ID_HEVC:
            return false
        case AV_CODEC_ID_AV1:
            return !av1Available()
        case AV_CODEC_ID_H264:
            if routesSoftwareForMultiviewCarriage(codecID: codecID, stereo3DType: stereo3DType) {
                return true
            }
            return routesSoftwareForDeclaredInterlace(
                codecID: codecID, fieldOrder: fieldOrder,
                spsIndicatesInterlaced: spsIndicatesInterlaced)
        default:
            return true
        }
    }

    /// #435: H.264 that carries both stereo views inside one track, which is how a 3D Blu-ray MVC remux
    /// is muxed: Matroska StereoMode 13 / 14 (`block_lr` / `block_rl`, both eyes in one block), reported
    /// by libavformat as stream-level `AV_PKT_DATA_STEREO3D` of type `AV_STEREO3D_FRAMESEQUENCE`. The
    /// dependent view's slices reference a subset SPS the base decoder does not have, so a decoder that
    /// only knows plain H.264 has to skip them, and VideoToolbox gets no say in that: it is handed whole
    /// samples with both views' NALs inside and renders nothing (reported as black video with audio
    /// playing). libavcodec skips the extension NALs and decodes the base view, which is the left eye and
    /// exactly the 2D fallback every non-3D player shows, so the software path is the one that produces a
    /// picture. Same shape as the interlaced and High 4:2:2 rules: native on paper, no picture in practice.
    ///
    /// Only these two carriages qualify. The frame-packed modes (side by side, top / bottom, checkerboard,
    /// row or column interleaved, anaglyph) are single self-contained pictures that decode natively and
    /// keep the native route; the host, not the engine, decides whether to crop an eye out of them.
    /// HEVC is excluded on purpose: MV-HEVC is Apple's own spatial-video format, and the native path
    /// plays its base layer.
    static func routesSoftwareForMultiviewCarriage(
        codecID: AVCodecID,
        stereo3DType: AVStereo3DType?
    ) -> Bool {
        guard codecID == AV_CODEC_ID_H264 else { return false }
        return stereo3DType == AV_STEREO3D_FRAMESEQUENCE
    }

    /// #232: true when the declared-interlace rule, and only that rule, is what sends this stream to
    /// software. That is the single routing decision `InterlaceProbe` is allowed to overrule, so the
    /// load path asks this before paying for a decode sample: a codec that is software-bound anyway
    /// (MPEG-2, VC-1, AV1 without HW) must not trigger a probe whose answer changes nothing.
    static func routesSoftwareForDeclaredInterlace(
        codecID: AVCodecID,
        fieldOrder: AVFieldOrder,
        spsIndicatesInterlaced: Bool
    ) -> Bool {
        guard codecID == AV_CODEC_ID_H264 else { return false }
        if interlacedFieldOrders.contains(fieldOrder) { return true }
        return fieldOrder == AV_FIELD_UNKNOWN && spsIndicatesInterlaced
    }

    /// AE#1070: true when interlaced H.264 that the declared-interlace rule alone sends to software
    /// should take the native route instead, because a wireless AirPlay receiver that shows video holds
    /// the route. The software host's layer stays on the device, so the receiver would get sound only;
    /// native hands it the stream, at the cost of this device's deinterlacer.
    static func declaredInterlaceYieldsToAirPlayReceiver(
        declaredInterlaceRoutesSoftware: Bool,
        airPlayVideoReceiver: Bool
    ) -> Bool {
        declaredInterlaceRoutesSoftware && airPlayVideoReceiver
    }

    /// Hardware deinterlace setup is unrelated to progressive software codecs such as VP8/VP9/AV1.
    /// Start that relatively expensive Metal/VideoToolbox warm-up only when probe metadata says the
    /// source can actually enter the deinterlacer.
    static func requiresDeinterlaceWarmup(
        codecID: AVCodecID,
        fieldOrder: AVFieldOrder,
        spsIndicatesInterlaced: Bool = false
    ) -> Bool {
        // The decoder can deinterlace any codec whose frames carry the interlaced flag.
        // Concrete probe evidence also covers DV, MPEG-1, H.263 and interlaced ProRes.
        // A progressive declaration skips speculative work. If later mixed-cadence frames are
        // interlaced, DeinterlaceFilter still builds its graph on demand at that first frame.
        if interlacedFieldOrders.contains(fieldOrder) { return true }
        switch codecID {
        case AV_CODEC_ID_H264:
            return fieldOrder == AV_FIELD_UNKNOWN && spsIndicatesInterlaced
        case AV_CODEC_ID_MPEG4, AV_CODEC_ID_MPEG2VIDEO, AV_CODEC_ID_VC1:
            // Shallow/live probes often leave legacy codecs UNKNOWN even though decoded frames later
            // carry AV_FRAME_FLAG_INTERLACED. Warm conservatively for those codecs so the first such
            // frame does not have to build the Metal/VideoToolbox graph inline.
            return fieldOrder != AV_FIELD_PROGRESSIVE
        default:
            return false
        }
    }

    /// The same SPS tie-breaker for the initial probe and a reopened disc title. A concrete field
    /// order wins; no borrowed codec-parameter storage escapes this synchronous classification.
    static func spsIndicatesInterlaced(codecParameters: UnsafePointer<AVCodecParameters>) -> Bool {
        let parameters = codecParameters.pointee
        guard parameters.codec_id == AV_CODEC_ID_H264, parameters.field_order == AV_FIELD_UNKNOWN,
              let extradata = parameters.extradata, parameters.extradata_size > 0 else { return false }
        let bytes = Array(UnsafeBufferPointer(start: extradata, count: Int(parameters.extradata_size)))
        return spsIndicatesInterlaced(extradata: bytes)
    }

    /// #150: pure extradata classifier feeding `spsIndicatesInterlaced`. Accepts Annex-B (MPEG-TS) and
    /// avcC (MP4/MKV) extradata; anything unparseable classifies as not-interlaced so a missing or
    /// malformed config never forces the software path.
    static func spsIndicatesInterlaced(extradata: [UInt8]) -> Bool {
        guard let sps = H264SPS.spsNAL(fromExtradata: extradata) else { return false }
        return H264SPS.frameMbsOnly(fromNAL: sps) == false
    }

    /// Second-stage gate (#2): a codec that passed `requiresSoftwarePath` as native (H.264 / HEVC) but whose
    /// specific format VideoToolbox cannot HARDWARE-decode must still fall back to software, or the native
    /// AVPlayer path reaches readyToPlay and then renders nothing (H.264 High 4:2:2/4:4:4/High-10, HEVC Rext
    /// on Intel Macs / older Apple TV). Pure so it is unit-testable; the impure VT probe
    /// (`VTCapabilityProbe.canHardwareDecode`) is injected as the `canHardwareDecode` closure and only runs
    /// when the gate actually consults it. H.264 / HEVC and HW-routed AV1 consult this gate (AV1 by
    /// profile, see `av1FitsHardwareDecoder`); VP9 / etc. have their own routing above.
    ///
    /// #176: HEVC DV Profile 5 bypasses the gate entirely. The probe builds a plain-HEVC format description
    /// from the raw hvcC, which is not what the native path plays (dvh1 + dvcC, decoded by Apple's DV
    /// decoder), so a probe rejection there is not evidence the dvh1 route fails. And P5 has no compatible
    /// base layer: libavcodec decodes its IPT-PQ-c2 signal as YCbCr (green/purple cast), so it
    /// is never a correct fallback for it. P7 / P8.x keep the gate; their base layer is standard
    /// Main10 that the software path decodes with correct color.
    ///
    /// H.264 whose chroma is not 4:2:0 goes to software ahead of the probe where the native path does not
    /// render it (`nativeRendersNon420H264`). Measured on an Apple TV 4K: H.264 High 4:4:4 Predictive at
    /// 720x406, `canHardwareDecode -> true`, `dispatch: codec=27 → native`, the item `readyToPlay` and
    /// playing, and `isReadyForDisplay` only 33.5 s later; libavcodec decodes the same file in real time.
    ///
    /// 8-bit HEVC under PQ goes to software where the native path loses its chroma (`nativeRendersEightBitPQ`).
    /// VideoToolbox still decodes it there. `HardwareVideoDecoder` asks for 10-bit buffers under every HDR
    /// transfer; the depth of the delivered ones was not measured.
    static func forcesSoftwareForUndecodableFormat(
        codecID: AVCodecID,
        dvProfile: Int?,
        h264Profile: Int32 = AV_PROFILE_UNKNOWN,
        pixelFormat: Int32 = -1,
        nativeRendersNon420H264: Bool = VideoRoutingPolicy.nativeRendersNon420H264,
        nativeRenders444H264: Bool = VideoRoutingPolicy.nativeRenders444H264,
        eightBitPQ: Bool = false,
        nativeRendersEightBitPQ: Bool = VideoRoutingPolicy.nativeRendersEightBitPQ,
        h264Level: Int32 = AV_LEVEL_UNKNOWN,
        width: Int32 = 0,
        height: Int32 = 0,
        canHardwareDecode: () -> Bool
    ) -> Bool {
        switch codecID {
        case AV_CODEC_ID_H264 where everyDeviceDecodesH264(
            profile: h264Profile, level: h264Level, pixelFormat: pixelFormat, width: width, height: height):
            return false
        case AV_CODEC_ID_HEVC where hevcDolbyVisionHasIPTBase(dvProfile):
            return false
        case AV_CODEC_ID_HEVC where !nativeRendersEightBitPQ && eightBitPQ:
            return true
        case AV_CODEC_ID_H264 where routesH264AheadOfProbe(
            profile: h264Profile, pixelFormat: pixelFormat, nativeRendersNon420H264: nativeRendersNon420H264,
            nativeRenders444H264: nativeRenders444H264):
            return true
        case AV_CODEC_ID_H264, AV_CODEC_ID_HEVC, AV_CODEC_ID_AV1:
            return !canHardwareDecode()
        default:
            return false
        }
    }

    /// 8-bit 4:2:0 H.264 up to High, 1080p and level 4.2 (1080p60), which every device the engine runs on
    /// decodes in hardware. A refused session then means that the decoder is busy or not answering, and it
    /// would put the whole title on the CPU. Load tests on a slow CI Mac went to software that way
    /// (2026-12-31). Anything above asks the probe, since the oldest devices stop there. So does everything on
    /// a Simulator, which has no hardware decoder.
    static func everyDeviceDecodesH264(
        profile: Int32, level: Int32, pixelFormat: Int32, width: Int32, height: Int32
    ) -> Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        // Baseline, Main and High. The bit above them is the constrained flag (578).
        guard [66, 77, 100].contains(profile & ~0x200), (1...42).contains(level),
              pixelFormat == AV_PIX_FMT_YUV420P.rawValue || pixelFormat == AV_PIX_FMT_YUVJ420P.rawValue,
              width > 0, height > 0 else { return false }
        return max(width, height) <= 1920 && min(width, height) <= 1088
        #endif
    }

    /// Whether the native path puts H.264 High 4:2:2 / High 4:4:4 on screen in time. Measured false on an
    /// Apple TV 4K (A10X), although VideoToolbox builds a hardware session for the config record. Only tvOS
    /// is ruled out for both; iOS is ruled out for 4:4:4 alone (`nativeRenders444H264`). Everything else
    /// keeps the probe's answer.
    #if os(tvOS)
    static let nativeRendersNon420H264 = false
    #else
    static let nativeRendersNon420H264 = true
    #endif

    /// The same question for 4:4:4 alone, which an iPhone does not show either. Measured on an iPhone SE
    /// (A13, iOS 17.5): the probe answers yes for High 4:4:4 Predictive at 720x406, the item is
    /// `readyToPlay`, no picture comes in 13 s, and a decode session given the first pictures refuses them with
    /// -12909. H.264 4:2:2 plays natively on the same phone, so it keeps the probe's answer there.
    #if os(tvOS) || (os(iOS) && !targetEnvironment(macCatalyst))
    static let nativeRenders444H264 = false
    #else
    static let nativeRenders444H264 = true
    #endif

    /// Whether the native path shows 8-bit HEVC under PQ in its own colours. Measured false on
    /// an Apple TV 4K (A10X) between 2026-12-17 and 2026-12-21; the same file on an iPhone and a Mac is
    /// right, so only tvOS is ruled out.
    #if os(tvOS)
    static let nativeRendersEightBitPQ = false
    #else
    static let nativeRendersEightBitPQ = true
    #endif

    /// Whether AVPlayer on this hardware model shows H.264 only from the next IDR on. Read from the log of an
    /// Apple TV 4K (1st generation, A10X, tvOS 26.6.1): a 1080p Blu-ray film resumed on four keyframes, and
    /// one start had a picture at once, two got theirs 6 and 17 s into the sound, exactly at a later keyframe, and
    /// one had none in 15 s (docs/measurements.md). That those keyframes were the IDRs is inferred. No other
    /// model has been seen doing it.
    static func nativeNeedsIDREntry(hardwareModel: String) -> Bool {
        hardwareModel == "AppleTV6,2"
    }

    /// Whether an A10X is known to decode this H.264 on the CPU: up to 1080p30. Two 1080p24 films ran there at
    /// 18 to 30% of the CPU; 50 and 60 fps and 2160p were never measured, and a picture that stutters all the way
    /// through is worse than one that waits after a skip. An unknown rate counts as film.
    static func cpuKeepsUpWithOpenEntryH264(width: Int32, height: Int32, frameRate: Double?) -> Bool {
        width <= 1920 && height <= 1088 && (frameRate ?? 24) <= 30.5
    }

    /// 8-bit samples tagged PQ. An unknown pixel format is not evidence of anything.
    static func isEightBitPQ(pixelFormat: Int32, transfer: AVColorTransferCharacteristic) -> Bool {
        guard transfer == AVCOL_TRC_SMPTE2084,
              let described = av_pix_fmt_desc_get(AVPixelFormat(rawValue: pixelFormat)) else { return false }
        return described.pointee.comp.0.depth == 8
    }

    /// Whether the tvOS / iOS rule sends this H.264 stream to software without asking the probe. The load uses it
    /// to skip the AE#348 re-ask after the panel settles, which only a probe answer needs.
    static func routesH264AheadOfProbe(
        profile: Int32, pixelFormat: Int32 = -1,
        nativeRendersNon420H264: Bool = VideoRoutingPolicy.nativeRendersNon420H264,
        nativeRenders444H264: Bool = VideoRoutingPolicy.nativeRenders444H264
    ) -> Bool {
        (!nativeRendersNon420H264 && h264ChromaIsNot420(profile: profile, pixelFormat: pixelFormat))
            || (!nativeRenders444H264 && h264ChromaIs444(profile: profile, pixelFormat: pixelFormat))
    }

    /// Whether H.264 carries 4:4:4 chroma, read the way `h264ChromaIsNot420` reads it: the pixel format
    /// first, and without one the profiles 244 and 44.
    static func h264ChromaIs444(profile: Int32, pixelFormat: Int32 = -1) -> Bool {
        if pixelFormat >= 0, let desc = av_pix_fmt_desc_get(AVPixelFormat(rawValue: pixelFormat)) {
            return desc.pointee.nb_components >= 3
                && desc.pointee.log2_chroma_w == 0 && desc.pointee.log2_chroma_h == 0
        }
        guard profile >= 0 else { return false }
        return [244, 44].contains(profile & ~0x800)
    }

    /// Whether H.264 carries 4:2:2 or 4:4:4 chroma. The pixel format decides when the probe found one:
    /// x264 writes High 4:4:4 Predictive (244) for lossless 4:2:0 too, and High 4:2:2 (122) can carry 4:2:0.
    /// Without a pixel format the profile stands in: 122, 244 and CAVLC 4:4:4 Intra (44), with or without
    /// libavcodec's Intra flag (`AV_PROFILE_H264_INTRA`, 0x800). An unknown profile keeps the probe's answer.
    static func h264ChromaIsNot420(profile: Int32, pixelFormat: Int32 = -1) -> Bool {
        if pixelFormat >= 0, let desc = av_pix_fmt_desc_get(AVPixelFormat(rawValue: pixelFormat)) {
            return desc.pointee.nb_components >= 3
                && (desc.pointee.log2_chroma_w != 1 || desc.pointee.log2_chroma_h != 1)
        }
        guard profile >= 0 else { return false }
        switch profile & ~0x800 {
        case 122, 244, 44: return true
        default: return false
        }
    }

    /// Whether a load consults `forcesSoftwareForUndecodableFormat` at all. H.264 / HEVC keep it VOD-only:
    /// broadcast live is hardware-decodable and forced-native live keeps its verified path. AV1 is
    /// consulted on live too (audit HLS-5 follow-up): a live AV1 High / Professional stream on a
    /// hardware-AV1 device has no native picture, and live AV1 already goes to the software host
    /// wherever hardware AV1 is missing entirely.
    static func consultsUndecodableFormatGate(codecID: AVCodecID, isLive: Bool) -> Bool {
        !isLive || codecID == AV_CODEC_ID_AV1
    }

    /// AE#1144: hardware AV1 is used where the device has it, except on tvOS unless a host lifted the
    /// hold for a measurement (`AetherEngine.usesHardwareAV1OnTVOS`). Pure so the matrix is testable on
    /// a Mac, which never compiles the tvOS branch of `VTCapabilityProbe.av1HardwareUsable`.
    static func usesHardwareAV1(hardwareDecodeSupported: Bool, isTVOS: Bool, allowedOnTVOS: Bool) -> Bool {
        hardwareDecodeSupported && (!isTVOS || allowedOnTVOS)
    }

    /// Audit HLS-5: Apple's hardware AV1 decoders (A17 Pro, M3 and later) decode Main profile only,
    /// 8/10-bit 4:2:0. `av1Available` is a codec-level answer, so High (4:4:4) and Professional
    /// (4:2:2, 12-bit) reached AVPlayer and rendered nothing while dav1d would have played them.
    /// The av1C states `seq_profile` in the top 3 bits of its second byte; the codecpar profile is the
    /// fallback. Unknown on both counts keeps the native route, like the H.264 / HEVC probe gap.
    static func av1FitsHardwareDecoder(av1C: [UInt8]?, codecparProfile: Int32) -> Bool {
        if let av1C, av1C.count >= 4, av1C[0] & 0x80 != 0 {
            return av1C[1] >> 5 == 0
        }
        guard codecparProfile >= 0 else { return true }
        return codecparProfile == 0
    }

    /// AE#461: the decode path a session ends up on, given what the routing concluded and what the
    /// host asked for. Pure so the override is unit-testable next to the decisions it overrules.
    ///
    /// One-way by construction: `.software` moves a session onto `SoftwarePlaybackHost`, and nothing
    /// moves one off it. Every route the engine sends to software it sends there because the native
    /// path cannot serve it (AV1 without hardware decode, VP9, a forward-only source, MVC carriage,
    /// a format VideoToolbox cannot hardware-decode), so a `.native` preference would buy a black
    /// screen and does not exist. The host's evidence is only ever "this native session is not
    /// decoding", never "this software session should be native".
    ///
    /// This does NOT suspend the guards that run after the routing decision. A Dolby Vision
    /// source the software host cannot show still fails the load through `softwarePathCannotRepresent`, and a
    /// demuxed-audio live source still fails rather than playing silent: an override says which host
    /// serves the session, not what that host is able to represent.
    static func usesSoftwarePath(routedSoftware: Bool, preferred: DecodePath) -> Bool {
        switch preferred {
        case .automatic: return routedSoftware
        case .software: return true
        }
    }

    /// A URL source that turned out forward-only (the origin ignores `Range` and names no length, so
    /// the reader could only stream it front to back) is served the way a declared sequential origin
    /// is, when its container states a duration: native path, one linear pass, seeks only inside the resident tail (AE#958).
    /// The software path it used to take cannot seek on such a source either, so the promotion costs
    /// nothing it had, and it buys what only the native path has: hardware decode, AVPlayer's
    /// buffering, and a picture on an AirPlay receiver (the software host renders on the device,
    /// only its audio follows the route).
    ///
    /// Only when the routing had already chosen native and the host did not ask for software, so
    /// the promotion never moves a session between hosts on its own. A custom reader is the host's
    /// to describe. Without a duration the segment plan has nothing to stride over, so that source
    /// keeps the software path.
    static func promotesForwardOnlySourceToSequential(
        isSourceSeekable: Bool,
        isLive: Bool,
        declaredSequential: Bool,
        isCustomSource: Bool,
        routedSoftware: Bool,
        preferred: DecodePath,
        containerDurationSeconds: Double
    ) -> Bool {
        !isSourceSeekable && !isLive && !declaredSequential && !isCustomSource
            && !routedSoftware && preferred == .automatic
            && containerDurationSeconds.isFinite && containerDurationSeconds > 0
    }

    /// #176 follow-up: a Dolby Vision source whose only signal is IPT-PQ-c2 needs its RPU on the frame, or the
    /// compositor reads the IPT as YCbCr and the picture is green and purple. HEVC Profile 5 gets it from
    /// VideoToolbox (`HEVCDolbyVision`), so it needs a hardware session on the software host: without one,
    /// libavcodec would decode it and drop the RPU. AV1 10.0 gets it from the engine on any decoder
    /// (`AV1DolbyVisionRPU`). Profile 20 (3D) has no such route. Every other profile has a base layer.
    /// Consulted after the final routing decision; a true here fails the load instead of playing wrong color.
    ///
    /// - `opensProfile5`: `HEVCDolbyVision.opensProfile5` for this stream.
    static func softwarePathCannotRepresent(
        codecID: AVCodecID,
        dvProfile: Int?,
        dvBlCompatID: Int?,
        presentsDolbyVisionBaseLayer: Bool = false,
        opensProfile5: Bool
    ) -> Bool {
        // The base-layer route exists for a record the VUI contradicts, and it is only taken when the
        // VUI names a YCbCr base (`dolbyVisionBaseLayerIsPresentable`), so the IPT class this guard
        // exists for never reaches it.
        if presentsDolbyVisionBaseLayer { return false }
        switch codecID {
        case AV_CODEC_ID_HEVC:
            return dvProfile == 20 || (dvProfile == 5 && !opensProfile5)
        default:
            return false
        }
    }

    /// Whether the decoded picture is IPT, which only the system's Dolby Vision display management turns into
    /// colours. For a consumer that has none, like the AirPlay transcoder.
    static func decodesToIPT(
        codecID: AVCodecID,
        dvProfile: Int?,
        dvBlCompatID: Int?,
        presentsDolbyVisionBaseLayer: Bool = false
    ) -> Bool {
        if presentsDolbyVisionBaseLayer { return false }
        switch codecID {
        case AV_CODEC_ID_HEVC: return hevcDolbyVisionHasIPTBase(dvProfile)
        case AV_CODEC_ID_AV1: return dvProfile == 10 && dvBlCompatID == 0
        default: return false
        }
    }

    /// Whether a Dolby Vision source carries a base layer that can be presented on its own as HDR10 /
    /// HLG, i.e. what `LoadOptions.dolbyVisionHandling = .baseLayerOnly` can act on.
    ///
    /// For HEVC Profile 7 / 8.1 / 8.4 and AV1 Profile 10.1 / 10.4 the record says so (a compatibility
    /// id of 1 or 4, or the dual-layer profile whose base layer is HDR10 by definition); 8.2 and 10.2
    /// declare an SDR base and are admitted with them, though there the option moves nothing but the
    /// display criteria, the engine already serving that base layer as plain `hvc1` / `av01` (the
    /// predicate table in `DolbyVisionBaseLayerTests` pins that). Profile 5 and AV1 Profile 10.0 say the
    /// opposite: compatibility 0 is IPT-PQ-c2, a signal no YCbCr pipeline can show, which is why the
    /// option does nothing for them. The VUI is the tie-breaker for that class. A genuine Profile 5
    /// leaves `matrix_coeffs` and `transfer_characteristics` unspecified because IPT has no VUI code
    /// point, so a Profile 5 record over a VUI that declares BT.2020 YCbCr with a PQ or HLG transfer is
    /// a container contradicting its own bitstream, and the bitstream is the half a decoder consumes.
    /// The measured shape is a Profile 7 remux whose record was rewritten to Profile 5: the RPU still
    /// carries the NLQ and residual fields only Profile 7 has, the mapping is the identity, and the base
    /// layer is plain HDR10 with its own static metadata. Presenting that base layer is what every
    /// player that ignores the record does with it, and what this predicate admits.
    static func dolbyVisionBaseLayerIsPresentable(
        codecID: AVCodecID,
        dvProfile: Int?,
        dvBlCompatID: Int?,
        colorTransfer: AVColorTransferCharacteristic,
        colorMatrix: AVColorSpace
    ) -> Bool {
        guard let dvProfile else { return false }
        switch codecID {
        case AV_CODEC_ID_HEVC:
            switch dvProfile {
            case 7: return true
            case 8: return true
            case 5: return vuiDeclaresYCbCrHDRBase(colorTransfer: colorTransfer, colorMatrix: colorMatrix)
            default: return false
            }
        case AV_CODEC_ID_AV1:
            guard dvProfile == 10 else { return false }
            if let dvBlCompatID, dvBlCompatID != 0 { return true }
            return vuiDeclaresYCbCrHDRBase(colorTransfer: colorTransfer, colorMatrix: colorMatrix)
        default:
            return false
        }
    }

    /// The transfer of the base layer an HEVC source is played as when no Apple decoder takes its Dolby
    /// Vision profile, or nil when the profile has a route or the record names no compatible base layer.
    /// The record decides (1 HDR10, 4 HLG), since the VUI of such a file may say less; for 2 (SDR) the VUI
    /// stands. The format the load reports, the display request and the served route all read this, so
    /// nothing asks the display for a Dolby Vision the route does not serve.
    static func unroutedDolbyVisionBaseTransfer(
        codecID: AVCodecID, dvProfile: Int, dvBlCompatID: Int, baseLayerPresent: Bool,
        declared: AVColorTransferCharacteristic
    ) -> AVColorTransferCharacteristic? {
        guard codecID == AV_CODEC_ID_HEVC, ![5, 7, 8, 20].contains(dvProfile), baseLayerPresent else { return nil }
        switch dvBlCompatID {
        case 1: return AVCOL_TRC_SMPTE2084
        case 2: return declared
        case 4: return AVCOL_TRC_ARIB_STD_B67
        default: return nil
        }
    }

    /// A VUI that names a BT.2020 YCbCr base with an HDR transfer: what an HDR10 or HLG base layer
    /// declares, and what IPT-PQ-c2 cannot (its matrix has no code point, so a genuine Profile 5 leaves
    /// both unspecified).
    static func vuiDeclaresYCbCrHDRBase(
        colorTransfer: AVColorTransferCharacteristic,
        colorMatrix: AVColorSpace
    ) -> Bool {
        let hdrTransfer = colorTransfer == AVCOL_TRC_SMPTE2084 || colorTransfer == AVCOL_TRC_ARIB_STD_B67
        let ycbcrMatrix = colorMatrix == AVCOL_SPC_BT2020_NCL || colorMatrix == AVCOL_SPC_BT2020_CL
        return hdrTransfer && ycbcrMatrix
    }

    /// The `[AetherEngine] dolbyVisionHandling=` line for a Dolby Vision source, or nil for `.automatic`,
    /// which changes nothing. Says which way the option resolved (AE#1157) and whether the base layer is
    /// shown, so a log tells a Profile 7-only choice that passed a title by from one that took it.
    static func dolbyVisionHandlingLogLine(
        option: DolbyVisionHandling,
        routedProfile: Int?,
        blCompatID: Int?,
        presentsBaseLayer: Bool
    ) -> String? {
        let source = routedProfile.map { "DV Profile \($0)" } ?? "DV source without a profile record"
        switch option.resolved(forDolbyVisionProfile: routedProfile) {
        case .baseLayerOnly:
            let resolution = option == .baseLayerOnly ? "" : " resolved to baseLayerOnly"
            if presentsBaseLayer {
                return "[AetherEngine] dolbyVisionHandling=\(option.rawValue)\(resolution): \(source) "
                    + "presents its base layer; the format clamp and the criteria request leave Dolby Vision "
                    + "unclaimed"
            }
            // Compatibility 0 is the IPT-PQ-c2 base the docs name; anything else simply has no base layer
            // the engine can serve on its own (a codec other than HEVC or AV1).
            let reason = blCompatID == 0 || blCompatID == nil
                ? "(IPT-PQ-c2, VUI unspecified)" : "(not an HEVC / AV1 YCbCr HDR base)"
            return "[AetherEngine] dolbyVisionHandling=\(option.rawValue)\(resolution) ignored: \(source) "
                + "compat=\(blCompatID ?? 0) has no base layer to present \(reason); keeping the Dolby Vision route"
        case .automatic, .baseLayerOnlyForProfile7:
            guard option != .automatic else { return nil }
            return "[AetherEngine] dolbyVisionHandling=\(option.rawValue) resolved to automatic: \(source) "
                + "keeps its Dolby Vision route"
        }
    }

    /// `LoadOptions.dolbyVisionHandling` resolved against the source: true when the host asked for the
    /// base layer AND the source has one to present. Both halves are here so the format clamp, the
    /// criteria request, the codec route and the software-path guard read one answer.
    static func presentsDolbyVisionBaseLayer(
        handling: DolbyVisionHandling,
        codecID: AVCodecID,
        dvProfile: Int?,
        dvBlCompatID: Int?,
        colorTransfer: AVColorTransferCharacteristic,
        colorMatrix: AVColorSpace
    ) -> Bool {
        guard handling == .baseLayerOnly else { return false }
        return dolbyVisionBaseLayerIsPresentable(
            codecID: codecID, dvProfile: dvProfile, dvBlCompatID: dvBlCompatID,
            colorTransfer: colorTransfer, colorMatrix: colorMatrix)
    }
}
