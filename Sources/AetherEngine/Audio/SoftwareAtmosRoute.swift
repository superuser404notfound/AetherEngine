import Foundation
import AetherLibavcodec

/// How the software host (the route Dolby Vision Profile 7 FEL takes, and the one for video the hardware
/// decoder cannot play) hands a track's audio to its renderer.
///
/// It decodes to PCM, which is where Atmos was lost: a JOC stream decoded by libavcodec is its 5.1
/// core, and TrueHD Atmos or DTS:X decoded the same way is its 7.1 bed. The two Atmos routes of the
/// AVPlayer path have a software-host counterpart:
///
/// - E-AC-3 JOC is stream-copied there. Here the compressed packets go to the audio renderer, which
///   decodes Atmos once the process has registered the system's Atmos decoder
///   (`AtmosDecoderPrimer`).
/// - TrueHD Atmos and DTS:X are rendered into a speaker bed, as on the AVPlayer path, and the bed goes
///   to the renderer as APAC packets or as PCM in the bed's layout (`SpatialBedFormat`).
///
/// The host opts in with `ObjectAudioRendering`, the engine's one setting for object-audio delivery;
/// `.off` keeps the PCM decode on every codec.
enum SoftwareAtmosRoute: Equatable, Sendable {
    case pcm
    case compressedEAC3JOC
    /// E-AC-3 JOC decoded by the system's Atmos decoder into the speaker bed, delivered as PCM
    /// (`SoftwareEAC3AtmosDecoder`). On tvOS always, where the renderer plays the compressed stream silent;
    /// on iOS and macOS under a shaping that runs on the bed, since the compressed stream has no PCM to shape.
    case decodedEAC3JOC(SpatialSpeakerLayout)
    case apac(SpatialSpeakerLayout)
    /// The rendered bed as PCM in its own layout, as opposed to `.pcm`, the source's decode.
    case pcmBed(SpatialSpeakerLayout)
    /// The rendered bed as binaural stereo PCM for headphones (`AudioShaping.binaural`).
    case binauralBed(SpatialSpeakerLayout)
    /// AC-3, E-AC-3 or DTS wrapped into IEC 61937 bursts for the receiver to decode
    /// (`SoftwareBitstreamPassthrough`), played as stereo PCM at `sampleRate`.
    case bitstream(sampleRate: Int)

    /// The route for a track. `confirmedJOC` is whether the first E-AC-3 packets carry the JOC flag
    /// (a container does not declare it reliably, so the host reads it off the stream). `shapesBed` is
    /// whether the session's shaping runs on a bed (`AudioShaping.shapesBedInPlace`).
    ///
    /// Live sessions stay PCM: their timeline folds and splices re-time audio in ways a compressed
    /// stream, and the APAC encoder's priming, do not follow.
    static func route(
        codecID: AVCodecID,
        profile: Int32,
        sampleRate: Int32,
        channels: Int32,
        framesPerPacket: Int32,
        isLive: Bool,
        rendering: ObjectAudioRendering,
        confirmedJOC: Bool,
        shapesBed: Bool = false,
        osSupportsAPAC: Bool = ObjectAudioRendering.isAvailable,
        decodesJOC: Bool = SoftwareAtmosRoute.decodesJOCOnThisPlatform,
        routeFormat: @autoclosure () -> SpatialBedFormat = SpatialBedFormat.forCurrentRoute()
    ) -> SoftwareAtmosRoute {
        guard let layout = rendering.layout, !isLive else { return .pcm }
        if codecID == AV_CODEC_ID_EAC3 {
            // The 5.1 core of a JOC stream, one 6-block access unit per packet: the shape the renderer's
            // Atmos decoder is described for. Anything else keeps the decode it has.
            guard confirmedJOC, channels == 6, sampleRate == 48_000,
                  framesPerPacket == 0 || framesPerPacket == 1536 else { return .pcm }
            // A PCM bed only: over AirPlay the TrueHD route sends APAC, and a decoded JOC bed there is
            // unmeasured, so that route keeps the compressed stream it had. A shaping that runs on the bed
            // (AE#923) needs the decoded bed on every platform: the compressed hand-off has no PCM to shape.
            if decodesJOC || shapesBed, rendering.bedFormat(routeFormat: routeFormat()) == .lpcm {
                return .decodedEAC3JOC(layout)
            }
            return .compressedEAC3JOC
        }
        guard osSupportsAPAC,
              let bed = HLSVideoEngine.spatialRenderingLayout(
                rendering: .apac(layout), codecID: codecID, profile: profile, sampleRate: sampleRate)
        else { return .pcm }
        return rendering.bedFormat(routeFormat: routeFormat()) == .lpcm ? .pcmBed(bed) : .apac(bed)
    }

    /// Why `route` kept a TrueHD or DTS track on the PCM decode although object rendering was asked
    /// for, for the session log; nil for any other codec, for `.off` and for a track `route` renders.
    /// The E-AC-3 side has its own reason (`SoftwareEAC3Passthrough.Probe.pcmReason`).
    static func apacRefusal(
        codecID: AVCodecID,
        profile: Int32,
        sampleRate: Int32,
        rendering: ObjectAudioRendering,
        osSupportsAPAC: Bool = ObjectAudioRendering.isAvailable
    ) -> String? {
        guard rendering.layout != nil, codecID == AV_CODEC_ID_TRUEHD || codecID == AV_CODEC_ID_DTS else {
            return nil
        }
        guard let source = HLSVideoEngine.objectAudioSource(codecID: codecID, profile: profile) else {
            return codecID == AV_CODEC_ID_TRUEHD
                ? "TrueHD not marked Atmos (profile=\(profile))"
                : "DTS is not DTS-HD Master Audio (profile=\(profile))"
        }
        if !source.isBuiltIn { return "\(source.name) not built in (\(source.traitName) trait off)" }
        if !osSupportsAPAC { return "no APAC encoder on this OS" }
        if sampleRate != 0, sampleRate != Int32(ObjectAudioRendering.sampleRate) {
            return "\(source.name) at \(sampleRate) Hz, rendered at 48 kHz only"
        }
        return nil
    }

    /// Whether E-AC-3 JOC is always decoded here rather than handed to the renderer compressed: tvOS, where
    /// `AVSampleBufferAudioRenderer` plays the compressed stream silent (`SoftwareEAC3AtmosDecoder`). It is
    /// also the one platform that opens the decoder without registering it first. Elsewhere a shaping on the
    /// bed decodes it too (`route`'s `shapesBed`).
    static var decodesJOCOnThisPlatform: Bool {
        #if os(tvOS)
        return true
        #else
        return false
        #endif
    }

    /// How a track on this route reaches the renderer, in the loopback route's terms: the PCM decode is
    /// `.decoded`, compressed E-AC-3 JOC arrives as authored (`.streamCopy`), and a bed rendered or
    /// decoded by the system is `.bridged`, which is how the loopback route reports the same APAC.
    var audioDelivery: AudioDelivery {
        switch self {
        case .pcm: return .decoded
        case .compressedEAC3JOC, .bitstream: return .streamCopy
        case .apac, .pcmBed, .binauralBed, .decodedEAC3JOC: return .bridged
        }
    }

    /// Whether the route needs the Atmos decoder registered first (`AtmosDecoderPrimer`).
    var needsAtmosDecoder: Bool {
        switch self {
        case .compressedEAC3JOC, .decodedEAC3JOC: return true
        case .pcm, .apac, .pcmBed, .binauralBed, .bitstream: return false
        }
    }

    /// Whether this route needs `AtmosOutputActivator` on tvOS: compressed E-AC-3 JOC and every rendered
    /// bed, TrueHD Atmos or DTS:X. Without it some sinks never switch to Dolby MAT and play the bed as
    /// stereo or 7.1 PCM, heights folded away. Not a binaural bed, which is stereo on purpose.
    var takesAtmosOutputActivator: Bool {
        switch self {
        case .pcm, .binauralBed, .bitstream: return false
        case .compressedEAC3JOC, .decodedEAC3JOC, .apac, .pcmBed: return true
        }
    }

    /// The same, for a host that knows whether its PCM decode keeps a wide PCM source at full width
    /// (`WidePCMLayout.decodesWide`). That decode is a bed with heights like a rendered one, and a sink
    /// that needs the activator for a rendered PCM bed needs it for this one.
    func takesAtmosOutputActivator(decodesWidePCM: Bool) -> Bool {
        takesAtmosOutputActivator || (self == .pcm && decodesWidePCM)
    }

    /// Whether `shaping` reaches the output on this route: always on the PCM decode and the binaural
    /// bed, on a rendered or system-decoded bed when it runs there at full width (`shapesBedInPlace`),
    /// never on compressed E-AC-3, which the renderer decodes itself.
    func carriesShaping(_ shaping: AudioShaping) -> Bool {
        switch self {
        case .pcm, .binauralBed: return true
        case .decodedEAC3JOC, .apac, .pcmBed: return shaping.shapesBedInPlace
        case .compressedEAC3JOC, .bitstream: return false
        }
    }

    /// Packets of the source's head the JOC check may look at, and the bytes it may hold. The check
    /// needs one E-AC-3 access unit, which a muxed file interleaves within the first few packets;
    /// the byte budget keeps a late-starting track in a 4K remux from pinning the video before it.
    static let jocPeekPacketBudget = 512
    static let jocPeekByteBudget = 24 << 20
    /// Audio packets the `dec3` box is tried on before the stream stays PCM.
    static let jocBoxAttempts = 4
}
