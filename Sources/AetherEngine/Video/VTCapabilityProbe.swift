import Foundation
import os
import VideoToolbox
import CoreMedia
import AetherLibavcodec
import AetherLibavutil

/// Cached VTIsHardwareDecodeSupported probe after VTRegisterSupplementalVideoDecoderIfAvailable. Cached on first access; registration is idempotent.
enum VTCapabilityProbe {

    /// True only when AVPlayer's HLS-fMP4 pipeline can HW-decode AV1. Apple's dav1d (macOS 14+/iOS 17+) is reachable via direct file playback but NOT via AVPlayer HLS in practice (verified 2026-05-14 on M1 macOS 26.4): VTIsHardwareDecodeSupported returns false, AVURLAsset.isPlayable returns false. False routes to SoftwarePlaybackHost/dav1d.
    static let av1Available: Bool = {
        // Swift 6.2.3 is a proxy for the mobile declaration in stock Xcode 26.2 SDKs.
        // Custom compiler/SDK pairings are not covered; capability queries stay outside.
        #if os(macOS) || compiler(>=6.2.3)
        if #available(tvOS 26.2, iOS 26.2, macOS 16.0, visionOS 26.2, *) {
            VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1)
        }
        #endif
        let supported = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        EngineLog.emit("[VTProbe] codec=av01 hwSupported=\(supported)", category: .engine)
        #if os(tvOS)
        if supported {
            EngineLog.emit(
                "[VTProbe] AE#1144: tvOS keeps AV1 on dav1d despite the hardware decoder "
                + "(native AV1 plays sound over a black picture on the Apple TV 4K 4th generation)",
                category: .engine)
        }
        #endif
        return supported
    }()

    /// AE#1144: whether AV1 may use the hardware decoder, for the native route and for Dolby Vision 10.1
    /// on the software host. Read this, not `av1Available`, for any decision about where AV1 plays.
    ///
    /// On tvOS it may not. The Apple TV 4K (4th generation, A19, tvOS 27.0) passes the probe, and AVPlayer
    /// then reaches `readyToPlay` and plays the sound, but `isReadyForDisplay` never turns true and no
    /// error arrives, so no fallback runs. Nobody with that box has shown whether VideoToolbox or AVPlayer
    /// is the part that fails, so tvOS keeps the route every earlier Apple TV takes: dav1d on the software
    /// host. `AetherEngine.usesHardwareAV1OnTVOS` lifts the hold to measure a later tvOS.
    static var av1HardwareUsable: Bool {
        #if os(tvOS)
        let isTVOS = true
        #else
        let isTVOS = false
        #endif
        return VideoRoutingPolicy.usesHardwareAV1(
            hardwareDecodeSupported: av1Available, isTVOS: isTVOS,
            allowedOnTVOS: hardwareAV1AllowedOnTVOS)
    }

    /// Backs `AetherEngine.usesHardwareAV1OnTVOS`. Read when a load routes AV1.
    nonisolated(unsafe) static var hardwareAV1AllowedOnTVOS = false

    /// What the per-format hardware probe could establish. The two consumers read an unclassifiable
    /// format in OPPOSITE directions, which is why this is three-valued rather than a Bool:
    /// - the routing gate (`canHardwareDecode`) keeps the native path, because AVPlayer's decoder reads
    ///   in-band parameter sets and Annex-B carriage that the probe cannot see from the config record;
    /// - `SoftwarePlaybackHost` must pick libavcodec, because `HardwareVideoDecoder` builds its format
    ///   description from the hvcC alone, so every unclassifiable class is one it can never open
    ///   (AE#461: a decode-path correction onto software failed `sessionCreationFailed(-4)` there).
    enum HardwareDecodeVerdict: Equatable {
        /// A hardware session was built from this exact config record.
        case supported
        /// The config record was complete and VideoToolbox refused a hardware session for it.
        case unsupported
        /// Nothing in the config record to judge (no extradata, Annex-B extradata, in-band parameter
        /// sets, format-description build failure).
        case unclassifiable(reason: String)

        /// Routing gate: only a proven refusal leaves the native path, so a probe gap never forces software.
        var keepsNativeRoute: Bool { self != .unsupported }

        /// Software host: only a proven hardware session may be served by `HardwareVideoDecoder`, which has
        /// no software fallback.
        var opensHardwareDecoder: Bool { self == .supported }
    }

    /// True when VideoToolbox can build a HARDWARE-accelerated decompression session for this exact
    /// H.264 / HEVC format (profile + chroma + bit depth encoded in the avcC / hvcC config). AV1's coarse
    /// `av1Available` gate has no per-format analogue because H.264 / HEVC decodability is profile-specific:
    /// AVPlayer accepts the HLS CODECS string for H.264 High 4:2:2 / 4:4:4 / High-10 and HEVC Rext, but the
    /// underlying VT decoder only exists on some silicon (Apple Silicon: yes; Intel Macs / older Apple TV: no
    /// HW decoder), so the item reaches readyToPlay then renders nothing (issue #2, DrHurt Intel Mac mini).
    /// Callers route `false` to the SoftwarePlaybackHost (libavcodec), which decodes these profiles fine.
    ///
    /// Returns `true` (keep the native path) whenever the format can't be classified, so a probe gap never
    /// wrongly forces the software path. Not the question `SoftwarePlaybackHost` asks, see
    /// `HardwareDecodeVerdict`.
    static func canHardwareDecode(codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        if codecpar.pointee.codec_id == AV_CODEC_ID_AV1 {
            let av1C = codecpar.pointee.extradata.map {
                Array(UnsafeBufferPointer(start: $0, count: Int(max(0, codecpar.pointee.extradata_size))))
            }
            let fits = VideoRoutingPolicy.av1FitsHardwareDecoder(
                av1C: av1C, codecparProfile: codecpar.pointee.profile)
            EngineLog.emit(
                "[VTProbe] canHardwareDecode codec=av01 profile=\(codecpar.pointee.profile) -> \(fits)",
                category: .engine
            )
            return fits
        }
        return routingVerdict(codecpar: codecpar).keepsNativeRoute
    }

    /// Strict form of the gate for routes that need a PROVEN hardware session, such as the dual-layer path:
    /// `.unclassifiable` is false here, unlike `canHardwareDecode`, because `SoftwarePlaybackHost` would
    /// hand an unclassifiable stream to libavcodec.
    static func opensHardwareDecoder(codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        routingVerdict(codecpar: codecpar).opensHardwareDecoder
    }

    /// What identifies a format to the probe: everything `hardwareDecodeVerdict` reads.
    struct FormatKey: Hashable {
        let codecID: UInt32
        let profile: Int32
        let level: Int32
        let pixelFormat: Int32
        let width: Int32
        let height: Int32
        let configRecord: [UInt8]

        init(codecpar: UnsafePointer<AVCodecParameters>) {
            let cp = codecpar.pointee
            codecID = cp.codec_id.rawValue
            profile = cp.profile
            level = cp.level
            pixelFormat = cp.format
            width = cp.width
            height = cp.height
            configRecord = cp.extradata.map {
                Array(UnsafeBufferPointer(start: $0, count: Int(max(0, cp.extradata_size))))
            } ?? []
        }
    }

    /// Formats a hardware session was already built for, in this process. Only `.supported` is kept.
    /// A refusal can be passing (the session taken while the panel switches, AE#348, or while other
    /// sessions hold the decoder), and the load asks again after the switch, so it must not stick.
    /// Hardware that decoded a format once still decodes it.
    private static let provenFormats = OSAllocatedUnfairLock(initialState: Set<FormatKey>())
    /// A ceiling, not a working set: a process sees a handful of formats.
    static let provenFormatMemory = 64

    /// The routing gates' verdict. One load asks it up to four times for the same stream (the
    /// dual-layer gate before and after the el_type probe, the routing policy, the undecodable-format
    /// gate), and each probe is a `VTDecompressionSessionCreate` on the main actor. A proven format
    /// answers from memory. `SoftwarePlaybackHost` keeps asking `hardwareDecodeVerdict` itself, because
    /// it opens a decoder with no software fallback and must see a refusal of the moment.
    static func routingVerdict(codecpar: UnsafePointer<AVCodecParameters>) -> HardwareDecodeVerdict {
        let codecID = codecpar.pointee.codec_id
        guard codecID == AV_CODEC_ID_H264 || codecID == AV_CODEC_ID_HEVC else {
            return hardwareDecodeVerdict(codecpar: codecpar)
        }
        let key = FormatKey(codecpar: codecpar)
        if provenFormats.withLock({ $0.contains(key) }) {
            EngineLog.emit(
                "[VTProbe] routingVerdict codec=\(codecID.rawValue) "
                + "\(codecpar.pointee.width)x\(codecpar.pointee.height) -> supported (proven format, from memory)",
                category: .engine
            )
            return .supported
        }
        let verdict = hardwareDecodeVerdict(codecpar: codecpar)
        if verdict == .supported {
            provenFormats.withLock { proven in
                if proven.count >= provenFormatMemory { proven.removeAll() }
                proven.insert(key)
            }
        }
        return verdict
    }

    /// The throwaway session is invalidated immediately; the whole probe costs well under a millisecond and
    /// runs once per consult.
    static func hardwareDecodeVerdict(codecpar: UnsafePointer<AVCodecParameters>) -> HardwareDecodeVerdict {
        let codecID = codecpar.pointee.codec_id
        let vtCodecType: CMVideoCodecType
        let atomKey: String
        switch codecID {
        case AV_CODEC_ID_H264: vtCodecType = kCMVideoCodecType_H264; atomKey = "avcC"
        case AV_CODEC_ID_HEVC: vtCodecType = kCMVideoCodecType_HEVC; atomKey = "hvcC"
        default: return .unclassifiable(reason: "codec outside the H.264 / HEVC gate")
        }

        func unclassifiable(_ reason: String) -> HardwareDecodeVerdict {
            EngineLog.emit(
                "[VTProbe] hardwareDecodeVerdict codec=\(codecID.rawValue) "
                + "\(codecpar.pointee.width)x\(codecpar.pointee.height) -> unclassifiable (\(reason))",
                category: .engine
            )
            return .unclassifiable(reason: reason)
        }

        guard let extradata = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 else {
            return unclassifiable("no extradata")
        }
        // avcC / hvcC config records start with a configurationVersion byte (0x01). Annex-B extradata starts
        // with a 0x00 00 (00) 01 start code and can't seed the atom-based format description.
        if extradata.pointee == 0x00 { return unclassifiable("Annex-B extradata") }

        let configBytes = Array(UnsafeBufferPointer(
            start: extradata, count: Int(codecpar.pointee.extradata_size)))
        // In-band parameter sets (`hev1` / `avc1` with an empty config record, what
        // `MP4Box ...:xps_inband` and the common Dolby-Vision MP4 recipes write): the record parses, so
        // CMVideoFormatDescriptionCreate succeeds, but VideoToolbox has no SPS to configure a decoder and
        // fails the session with -4. That says nothing about hardware support (AetherPlayer#2).
        guard configRecordCarriesParameterSets(configBytes, codecID: codecID) else {
            return unclassifiable("in-band parameter sets")
        }

        let configData = Data(configBytes)
        var formatDescription: CMVideoFormatDescription?
        let atoms: NSDictionary = [atomKey: configData]
        let extensions: NSDictionary = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms,
        ]
        let fdStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: vtCodecType,
            width: codecpar.pointee.width,
            height: codecpar.pointee.height,
            extensions: extensions,
            formatDescriptionOut: &formatDescription
        )
        guard fdStatus == noErr, let formatDesc = formatDescription else {
            return unclassifiable("format description failed, status=\(fdStatus)")
        }

        // Require hardware, matching HardwareVideoDecoder's session spec: a format VT can only software-decode
        // is exactly what we want to hand to libavcodec instead (predictable path, no black screen).
        let decoderSpec: NSDictionary = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true,
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDesc,
            decoderSpecification: decoderSpec,
            imageBufferAttributes: nil,  // don't constrain output; probe decodability, not pixel conversion
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        if let session { VTDecompressionSessionInvalidate(session) }
        let ok = status == noErr && session != nil
        EngineLog.emit(
            "[VTProbe] canHardwareDecode codec=\(codecID.rawValue) "
            + "\(codecpar.pointee.width)x\(codecpar.pointee.height) -> \(ok) (status=\(status))",
            category: .engine
        )
        return ok ? .supported : .unsupported
    }

    /// True when the avcC / hvcC config record actually carries out-of-band parameter sets, i.e. enough
    /// for VideoToolbox to build a decoder from the record alone. `false` means "not classifiable from the
    /// record" (in-band xPS, or a record truncated before the count), never "unsupported".
    /// hvcC: `numOfArrays` is the 23rd byte. avcC: `numOfSequenceParameterSets` is the low 5 bits of the
    /// 6th. Other codecs never reach this gate.
    static func configRecordCarriesParameterSets(_ record: [UInt8], codecID: AVCodecID) -> Bool {
        switch codecID {
        case AV_CODEC_ID_HEVC:
            guard record.count >= 23 else { return false }
            return record[22] > 0
        case AV_CODEC_ID_H264:
            guard record.count >= 6 else { return false }
            return (record[5] & 0x1F) > 0
        default:
            return true
        }
    }

}

extension AetherEngine {
    /// Default off (AE#1144): let tvOS use the hardware AV1 decoder, on the native route and for Dolby
    /// Vision 10.1 and 10.4 on the software host. Off, every Apple TV plays AV1 with dav1d, because the first box
    /// with hardware AV1 plays the native route as sound over a black picture. On is for measuring a
    /// later tvOS on that box. No effect on other platforms. Applies to the next load.
    @_spi(Diagnostics)
    public nonisolated static var usesHardwareAV1OnTVOS: Bool {
        get { VTCapabilityProbe.hardwareAV1AllowedOnTVOS }
        set { VTCapabilityProbe.hardwareAV1AllowedOnTVOS = newValue }
    }
}
