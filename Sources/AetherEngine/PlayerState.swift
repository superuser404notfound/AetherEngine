import Foundation
import CoreGraphics

/// The playback state of a `AetherEngine` instance.
public enum PlaybackState: Sendable, Equatable {
    /// No session: pre-load, or torn down via `stop()`. Distinct from `.ended` (see below).
    case idle
    case loading
    case playing
    case paused
    case seeking
    /// The source played to completion on its own. Terminal, like `.idle`, but reached by reaching
    /// end-of-media rather than by `stop()`. Surfaced on every backend (native / software / audio) so a
    /// host can run end-of-playback handling (mark-watched, autoplay-next, dismiss) without observing the
    /// AVPlayer directly, which is impossible on the software-decode path (#63). Cleared by the next
    /// `load(...)`. Transport calls (`seek`, `togglePlayPause`) are no-ops here; reload to replay.
    /// The one exception is a seek made on the AVPlayer itself on the native route (AVKit's scrubber,
    /// native PiP, `currentAVPlayer`): once the item stands more than 2 s from where it ended, the
    /// state follows the transport again, and the next end publishes `.ended` again (AE#1353).
    case ended
    /// Terminal failure carrying a human-readable message. The text is a payload, not a classification key:
    /// part of it is the engine's own sentence naming the cause, the rest is forwarded from the failure
    /// underneath (on the native paths `AVPlayerItem.error.localizedDescription`, which AVFoundation
    /// localizes into the device language). Bucket failures by `videoRoute`, `playbackPhase` and the
    /// furthest `startupProgress` checkpoint, and keep the string for the log.
    case error(String)
}

/// Internal rendering backend. Exposed read-only for diagnostic overlays; hosts must not branch on this value.
public enum PlaybackBackend: String, Sendable, Equatable {
    case none
    /// Removed in 1.0.0; reserved for hosts that still switch on it.
    case aether
    /// HLS-fMP4 over loopback to AVPlayer + AVPlayerLayer. Default for HEVC, H.264 and hardware-decodable AV1.
    case native
    /// FFmpeg / dav1d + AVSampleBufferDisplayLayer. Every codec or shape the native route does not carry
    /// (AV1 without a hardware decoder, VP9, MPEG-2, VC-1, interlaced H.264, FEL dual layer, ...).
    case software
    /// FFmpeg audio + AVSampleBufferAudioRenderer. No video pipeline.
    case audio
}

/// Which pipeline is actually serving the session (#321). `LoadOptions.nativeRemoteHLS` records what the
/// host asked for; the engine can change the effective route after that, and until now only a log line
/// said so. Observe `$videoRoute` for decisions that differ per pipeline, above all who owns subtitle
/// drawing: on `.remoteBypass` AVPlayer renders the origin's own legible renditions, on `.loopback` and
/// `.software` the host's renderer does.
///
/// Derived from `playbackBackend` + the session's effective options, never assigned on its own, so it
/// cannot drift from the running session (the `playbackPhase` arrangement, #85).
///
/// Route changes the host does not request:
/// - `.remoteBypass` -> `.loopback` when the #168 carriage watchdog finds no video track on a master
///   that advertises one, when the #199 memory routes a known such master straight onto the ingest, and
///   when the AE#268 probe classifies a VOD playlist as HEVC-in-MPEG-TS;
/// - `.loopback` -> `.remoteBypass` when AE#154 / AE#246 find an HLS playlist on the loopback path.
public enum VideoRoute: String, Sendable, Equatable {
    /// Nothing loaded, or the session was torn down.
    case none
    /// AVPlayer plays the origin URL directly (`LoadOptions.nativeRemoteHLS`). No demuxer, no local
    /// server: media selection, subtitle drawing and buffering all belong to AVFoundation.
    case remoteBypass
    /// Demuxer plus local HLS-fMP4 server feeding AVPlayer. The engine owns the source connection and
    /// the subtitle pipeline; this is the default video route.
    case loopback
    /// FFmpeg / dav1d into AVSampleBufferDisplayLayer.
    case software
    /// An audio-only session. There is no video pipeline to route.
    case audio

    /// Single point where a backend and the session's effective remote-HLS bit become a route.
    static func derive(backend: PlaybackBackend, nativeRemoteHLS: Bool) -> VideoRoute {
        switch backend {
        case .none, .aether: return .none
        case .native: return nativeRemoteHLS ? .remoteBypass : .loopback
        case .software: return .software
        case .audio: return .audio
        }
    }
}

/// How the session's audio reaches the renderer, as a typed fact (AE#462).
///
/// The reason this exists is `.droppedNoPipeline`. A source whose audio can neither stream-copy into
/// fMP4 nor go through the bridge plays video-only: `state` reaches `.playing`, nothing failed by the
/// error taxonomy's lights, and before this the only account was a log line. A host with a fallback
/// ladder (a server-side transcode, a second player) could reconstruct the drop from a non-empty
/// `audioTracks` paired with a nil `activeAudioDecoder`, which was an undocumented pairing of two
/// publishers that broke in both directions: it read as a drop where a probe had merely failed to list
/// the tracks, and it read as healthy on the software path, whose label is built from the probe rather
/// than from the decoder that was opened. `audioDelivery` is the fact itself, published where the
/// pipelines decide it. **A host with a ladder should demote on `.droppedNoPipeline`**, the way it
/// demotes on `PlaybackErrorKind.audioBridgeProducedNoOutput`, which is the same user outcome reached
/// through a bridge that WAS built and then decoded nothing.
///
/// Not a `PlaybackErrorKind`: `publishError` makes a failure terminal by moving `state` to `.error`,
/// and `errorInfo` is cleared by the state's own move away from it. Video-only playback is neither
/// terminal nor an error for every host, so carrying it there would break the invariant that ties
/// those two publishers together.
///
/// Derived from `playbackBackend`, the session's effective options and the live pipeline's own
/// classification, never assigned on its own, so it cannot drift from the running session (the
/// `videoRoute` arrangement, #321). Raw values are API, like `PlaybackErrorKind`'s.
///
/// The pair with `activeAudioDecoder` still holds and is now honest on both paths: that publisher
/// names the pipeline for a human, this one classifies it for a ladder.
public enum AudioDelivery: String, Sendable, Equatable, CaseIterable {
    /// No session: pre-load, or torn down.
    case none
    /// The source carries no audio stream. Silence is the source's, not the engine's, and no ladder
    /// rung can change it. A source whose audio stream the pick passed over (its parameters left
    /// empty by the probe) is `.droppedNoPipeline`, not this (AE#641).
    case noAudioInSource
    /// The source's audio bitstream reaches the renderer unchanged: muxed into fMP4 on the loopback route
    /// (Atmos, DTS-HD and every other bitstream exactly as authored), or, on the software host under
    /// `LoadOptions.objectAudioRendering`, an E-AC-3 JOC track handed to the sample-buffer renderer compressed.
    case streamCopy
    /// The audio is decoded and re-encoded, because its codec is not fMP4-legal or AVPlayer rejects it
    /// there. The channel bridge (FLAC or E-AC-3) is lossless for the bed channels, and object metadata in
    /// a TrueHD-MAT or JOC bitstream does not survive its PCM intermediate; under
    /// `LoadOptions.objectAudioRendering`, in a build with the `TrueHDObjectAudio` / `DTSXObjectAudio`
    /// traits (off by default), TrueHD Atmos and DTS:X are rendered with their objects and heights into a
    /// speaker bed instead, delivered as linear PCM or, over AirPlay (or when forced), as APAC, on the
    /// loopback route and on the software host alike. On tvOS the software host also decodes an E-AC-3
    /// JOC track to a PCM bed through the system's Atmos decoder (AE#995) and reports this case.
    case bridged
    /// libavcodec decodes the audio to PCM and the engine renders it itself (the software path without an
    /// object-audio route, and the software audio-only host).
    case decoded
    /// The source HAS audio and none of it could be delivered: no libavcodec decoder for it, the
    /// bridge could not be built or could not write its header, no stream could be picked because the
    /// probe left its parameters empty, or a live bridge was built and its decoder produced nothing,
    /// after which the engine rebuilt the session without the track (AE#641). The session plays
    /// video-only and silently. This is the one value a fallback ladder acts on.
    case droppedNoPipeline
    /// AVFoundation owns the audio: the remote-HLS bypass and the native audio-only host both hand
    /// the source to AVPlayer, which does its own media selection. The engine has no pipeline of its
    /// own to classify and does not guess on AVFoundation's behalf.
    case playerManaged

    /// Single point where a backend, the session's remote-HLS bit and a pipeline's own classification
    /// become one published fact.
    ///
    /// The routing bits alone can never produce `.droppedNoPipeline`: the drop is only ever reported
    /// by the pipeline that dropped, about itself.
    static func derive(backend: PlaybackBackend,
                       nativeRemoteHLS: Bool,
                       loopbackSession: AudioDelivery?,
                       softwareHost: AudioDelivery?,
                       audioOnlyHost: AudioDelivery?) -> AudioDelivery {
        switch backend {
        case .none, .aether:
            return .none
        case .native:
            // The bypass has no HLSVideoEngine to ask, and a leftover fact from the session before a
            // reroute must not answer for it.
            return nativeRemoteHLS ? .playerManaged : (loopbackSession ?? .none)
        case .software:
            return softwareHost ?? .none
        case .audio:
            return audioOnlyHost ?? .none
        }
    }
}

/// What playback is doing right now, as one observable (#85). Derived from `state`, `isBuffering`,
/// `isSeeking`, and the reader network phase, so it can never desync from them. Observe `$playbackPhase`
/// instead of stitching `state == .loading` + `$isBuffering` + `$isSeeking` together, and instead of
/// regex-matching `EngineLog` for stall/reconnect, which is no longer necessary.
///
/// `.stalled(reconnecting:)` reports a source-connection problem (drop / 429 / 503 backoff) distinct from
/// `.rebuffering` (a healthy-connection buffer underrun). The associated value is `true` while the reader is
/// retrying and `false` once it has spent its ladder and handed the outcome to the producer's reopen, which
/// is still a dead source but no longer one being retried (#410). Not available on the direct AVPlayer-HLS
/// live path (no demuxer / reader): a reconnect there reads as `.rebuffering`.
public enum PlaybackPhase: Sendable, Equatable {
    case idle
    case loading
    case playing
    case paused
    case seeking
    case rebuffering
    case stalled(reconnecting: Bool)
    case ended
    case error(String)
}

/// Source-fetch network axis feeding `PlaybackPhase` (#85). `.flowing` covers normal delivery,
/// `.reconnecting` the `AVIOReader` stall / drop / backoff loop, `.exhausted` a ladder that ran out and left
/// the read (#410): the reader is gone, the producer's reopen owns the recovery, and until some reader
/// delivers again the source is still down. `.exhausted` is deliberately NOT `.flowing`: the dying reader
/// used to claim delivery on its way out purely so the next reader's gate could not strand the phase, which
/// reported a healthy source across the whole reopen window.
enum ReaderNetworkPhase: Sendable, Equatable {
    case flowing
    case reconnecting
    case exhausted
}

extension PlaybackPhase {
    /// Pure fold of the four playback axes into one phase, with fixed precedence
    /// (highest first): error > ended > idle > loading > stalled > seeking > rebuffering > playing/paused.
    ///
    /// The reader axis outranks `isSeeking` (#410). A seek cannot land over a source that stopped
    /// delivering, so the level stays up for the whole outage, and the seek doing it is not necessarily the
    /// host's: the producer's restart coalescer issues its own `nativeScrub` seeks while recovering, so the
    /// engine's recovery hid the outage it was recovering from, for as long as it lasted. A seek stays
    /// observable through `isSeeking` and `seekEvents`; the reader axis is observable nowhere else, which is
    /// the whole reason this phase exists. Over a delivering source nothing changes: the reader is
    /// `.flowing` and a seek reads `.seeking` exactly as before, and a seek that can land from cache over a
    /// reconnecting reader clears itself in milliseconds.
    static func derive(state: PlaybackState,
                       isBuffering: Bool,
                       isSeeking: Bool,
                       stall: ReaderNetworkPhase,
                       transportHasRolled: Bool) -> PlaybackPhase {
        switch state {
        case .error(let message): return .error(message)
        case .ended:              return .ended
        case .idle:               return .idle
        case .loading:            return .loading
        case .playing, .paused, .seeking:
            switch stall {
            case .reconnecting: return .stalled(reconnecting: true)
            case .exhausted:    return .stalled(reconnecting: false)
            case .flowing:      break
            }
            if isSeeking { return .seeking }
            // AE#440: `state` is transport INTENT, and every autostart writes it before AVPlayer has
            // rolled anything. On a live join that gap is seconds wide, so a phase of `.playing` there
            // describes a picture that is standing still. Until the transport has moved once, the
            // session is still starting, which is what `.loading` already means; `.rebuffering` is
            // reserved for an underrun after playback existed. A paused mount stays `.paused`: it is
            // honestly not playing rather than still arriving.
            if !transportHasRolled, state != .paused { return .loading }
            if isBuffering { return .rebuffering }
            return state == .paused ? .paused : .playing
        }
    }
}

/// Static snapshot of what the current display can present. Single source of truth shared with the host.
public struct DisplayCapabilities: Sendable, Equatable {
    public let supportsHDR: Bool
    public let supportsDolbyVision: Bool
    public let supportsHDR10: Bool
    public let supportsHLG: Bool

    public init(supportsHDR: Bool, supportsDolbyVision: Bool, supportsHDR10: Bool, supportsHLG: Bool) {
        self.supportsHDR = supportsHDR
        self.supportsDolbyVision = supportsDolbyVision
        self.supportsHDR10 = supportsHDR10
        self.supportsHLG = supportsHLG
    }

    /// AE#493: what a display that engages EDR on demand can present, where no per-mode table exists.
    ///
    /// `AVPlayer.availableHDRModes` is `API_UNAVAILABLE(macos)`, so the macOS branch had nothing to read
    /// for the per-mode split and returned a table of `false`. That is not the same as unknown: it is an
    /// assertion, and `effectiveVideoFormat` clamps a PQ base against it, which downgraded every HDR10
    /// and HLG source to SDR before playback started (reported on a 16" XDR, macOS 26).
    ///
    /// Eligibility is the honest answer for the two that only need EDR: HDR10 and HLG are a transfer
    /// function, and a display AVFoundation calls eligible for HDR playback presents both. It is
    /// deliberately NOT the answer for Dolby Vision. Eligibility proves EDR, not that AVFoundation will
    /// accept a given DV variant on this display, and a refusal surfaces as -11868 with nothing playing.
    /// DV therefore stays unclaimed here and belongs to a host assertion instead, where the claim is made
    /// by whoever knows the hardware.
    static func onDemandEDRDisplay(hdrEligible: Bool) -> DisplayCapabilities {
        DisplayCapabilities(
            supportsHDR: hdrEligible,
            supportsDolbyVision: false,
            supportsHDR10: hdrEligible,
            supportsHLG: hdrEligible)
    }

    /// AE#459: what a platform that HAS a per-mode table may honestly claim, now that the table has been
    /// measured wrong about one of its entries.
    ///
    /// `AVPlayer.availableHDRModes` is that table on tvOS and iOS, and it is deprecated as of the 26 SDKs
    /// in favour of `eligibleForHDRPlayback`, a single boolean: Apple has already collapsed the per-mode
    /// question into "can this display do HDR at all". Measured against a display that answers for itself,
    /// the table under-reports HLG over HDMI. A Samsung S93F connected straight to an Apple TV advertises
    /// Hybrid Log-Gamma in its EDID and plays HLG in the TV's own player, while the table reports `.hlg`
    /// absent; a second Apple TV on a different Samsung reports the same; an iPhone 17 Pro running this
    /// engine on its built-in panel reports it present. So the absence is about the platform's HDMI path,
    /// not about the panel.
    ///
    /// Eligibility is therefore the floor for the two modes that need nothing but EDR. HDR10 and HLG are a
    /// transfer function, and a display AVFoundation calls eligible for HDR playback presents both, which
    /// is the identical rule `onDemandEDRDisplay` already applies where no table exists at all. The table
    /// can still ADD (a mode it names is a mode the display has), it can no longer subtract.
    ///
    /// Dolby Vision stays on the table alone, for the same reason it is unclaimed on macOS and for one
    /// more: here the table is measured RIGHT about it in both directions, `false` on a Samsung with no
    /// Dolby Vision and `true` on an iPhone 17 Pro the same day. Eligibility proves EDR, never that
    /// AVFoundation will accept a DV variant, and a wrong claim there surfaces as -11868 with nothing
    /// playing. That claim belongs to a host (`LoadOptions.panelPresentsDolbyVision`).
    ///
    /// What the HLG term actually reaches is narrow, and worth knowing before reading a bug into it:
    /// `effectiveVideoFormat` opens with a guard on Dolby Vision, so `supportsHLG` is consulted only for a
    /// DV source with an HLG base layer, meaning Profile 8.4. A plain HLG title was never clamped by any
    /// of this.
    static func observedPerModeTable(
        hdrEligible: Bool, hdr10: Bool, hlg: Bool, dolbyVision: Bool
    ) -> DisplayCapabilities {
        DisplayCapabilities(
            supportsHDR: hdrEligible,
            supportsDolbyVision: dolbyVision,
            supportsHDR10: hdr10 || hdrEligible,
            supportsHLG: hlg || hdrEligible)
    }

    /// AE#493 / AE#459: the capability a host asserts, because this one cannot be observed.
    ///
    /// `AVPlayer.availableHDRModes` is `API_UNAVAILABLE(macos)`, so a Mac has no per-mode table to read,
    /// and eligibility deliberately does not stand in for one: it proves EDR, not that AVFoundation will
    /// accept a Dolby Vision variant on this display. Whoever knows the hardware is the host, so the claim
    /// is the host's (`LoadOptions.panelPresentsDolbyVision`).
    ///
    /// An assertion only ever ADDS. A display the system already reports DV-capable is not un-asserted by
    /// a `false`, so the flag can claim a capability and never hide one. `supportsHDR` rides along because
    /// Dolby Vision is an HDR format: a display presenting DV presents HDR, and without that term the
    /// session would build a DV master for a route `displaySupportsHDR == false` had already sent
    /// media-direct. HDR10 and HLG are NOT implied; that every DV television also takes HDR10 is a fact
    /// about the market, not an entailment of the claim.
    func assertingDolbyVision(_ asserted: Bool) -> DisplayCapabilities {
        guard asserted else { return self }
        return DisplayCapabilities(
            supportsHDR: true,
            supportsDolbyVision: true,
            supportsHDR10: supportsHDR10,
            supportsHLG: supportsHLG)
    }

    /// The same display with Dolby Vision left unclaimed: what `LoadOptions.dolbyVisionHandling =
    /// .baseLayerOnly` asks the format clamp to read, so a Dolby Vision source resolves to the HDR10 /
    /// HLG its base layer is and the criteria request follows. HDR itself is untouched: the panel still
    /// presents HDR, it is only not asked for Dolby Vision.
    func withoutDolbyVision() -> DisplayCapabilities {
        guard supportsDolbyVision else { return self }
        return DisplayCapabilities(
            supportsHDR: supportsHDR,
            supportsDolbyVision: false,
            supportsHDR10: supportsHDR10,
            supportsHLG: supportsHLG)
    }
}

/// Which closed-caption format the engine reads from captions embedded in the video (ATSC A/53
/// `cc_data` in H.264 / HEVC SEI or MPEG-2 user data). US broadcasts carry CEA-608 and CEA-708 side
/// by side, usually with the same words. Set with `LoadOptions.embeddedClosedCaptionPreference`.
public enum EmbeddedClosedCaptionPreference: String, Sendable, Equatable, CaseIterable {
    /// CEA-608 only. CEA-708 is not decoded. One caption track, id `AetherEngine.a53ClosedCaptionTrackID`.
    case prefer608
    /// CEA-708 where it carries text, CEA-608 where it does not. The main caption track keeps the id
    /// `AetherEngine.a53ClosedCaptionTrackID`: it shows 708 service 1 while that service writes text
    /// and falls back to 608 CC1 when it stops (a stream whose 708 packets are only padding, or a
    /// stretch without 708). Further 708 services that carry text get a track each.
    case prefer708
    /// Both, as separate tracks: 608 CC1 on `AetherEngine.a53ClosedCaptionTrackID`, and every 708
    /// service that carries text on `AetherEngine.cea708ClosedCaptionTrackIDBase` plus its number.
    /// For a host that lets the viewer choose, and for checking one format against the other.
    case both

    /// The value `LoadOptions` starts with: 708 first, 608 as the fallback.
    public static let engineDefault: EmbeddedClosedCaptionPreference = .prefer708
}

/// Deinterlacer selection for the software-decode path (interlaced MPEG-2 / VC-1 / MPEG-4, and
/// interlaced H.264, which routes software because AVPlayer does not deinterlace, #107 /
/// `VideoRoutingPolicy`).
public enum DeinterlaceMode: String, Sendable, Equatable {
    /// A Metal deinterlacer over VideoToolbox frames when the linked FFmpeg build ships one AND a
    /// Metal device exists at runtime: bwdif_videotoolbox, the software path's algorithm on the
    /// GPU (AE#1102), else yadif_videotoolbox. Otherwise falls back to software bwdif.
    /// The hardware path also skips the sws_scale copy: the filter sink emits IOSurface-backed
    /// CVPixelBuffers that go straight to the renderer.
    case auto
    /// Force the software bwdif/yadif path (previous engine behavior).
    case software
}

/// Output cadence of the HARDWARE deinterlacer (`DeinterlaceMode.auto` when the hw graph engages).
/// The software fallback always runs frame-rate: doubling sws_scale + CPU bwdif for field-rate
/// output is the wrong trade without the GPU, and a fallback should not change cost class.
public enum DeinterlaceFieldRate: String, Sendable, Equatable {
    /// One output frame per FIELD (25i -> 50p, 29.97i -> 59.94p): full temporal resolution,
    /// smoother motion. Default for the hardware path.
    case field
    /// One output frame per FRAME (25i -> 25p): halves filter output, matches the sw path.
    case frame
}

/// Inverse telecine on the software-decode path (#853): film that was put on NTSC video with 3:2
/// pulldown baked into the pictures (hard telecine, the usual NTSC DVD of a film-shot series) has
/// its fields matched back into the original film frames, the repeated frame of each five dropped,
/// and the display asked for 23.976 Hz, instead of being deinterlaced. Residual combed frames
/// (titles and credits made at video rate) still go through the deinterlacer `DeinterlaceMode`
/// picks.
public enum InverseTelecineMode: String, Sendable, Equatable {
    /// A load-time sample decides, for VOD at 29.97 / 30 fps in interlaced MPEG-2, VC-1 or H.264; above
    /// 576 lines only where the GPU runs the cadence filters. A sample that is not clearly film keeps
    /// the deinterlacer, so true interlaced video plays as before.
    case auto
    /// Never: interlaced sources are deinterlaced, as before #853.
    case off
    /// Always, on any interlaced NTSC-rate (29.97 / 30 fps) source that plays on the software path
    /// (MPEG-2, VC-1, MPEG-4 Part 2, interlaced H.264), so the display rate it asks for always meets
    /// the graph. The sample still runs where the source can be read twice, for its log line only. On
    /// true interlaced video it drops one frame in five.
    case force
}

/// Live-join latency profile for loopback live sessions (`LoadOptions.liveJoinProfile`, AetherEngine#195).
public enum LiveJoinProfile: Sendable, Equatable {
    /// The pre-default behavior: ~4s segment cut target, served TARGETDURATION >= 6, live-edge holdback
    /// (and with it the first-manifest startup cushion, AE#189) >= 18s. The first playlist always
    /// waits for the full advertised holdback.
    case standard
    /// The default. Channel-zapping profile: cut live segments at every keyframe past 0.5s, so TARGETDURATION and
    /// holdback collapse to the source keyframe cadence. The first playlist is served as soon as the
    /// window holds the full holdback or two finalized segments, whichever comes first
    /// (`LoadOptions.liveStartupGraceSeconds` can add a wait). That bounded start can produce one early
    /// -16832 warning or a short rebuffer.
    case fastZap
}

/// Options for `AetherEngine.load(url:options:)`. All flags default to safe values.
/// Which playback host serves a session's video (#461), or an audio-only session's audio. See
/// `LoadOptions.preferredDecodePath`.
public enum DecodePath: String, Sendable, Equatable, CaseIterable {
    /// The engine routes: codec support, the VideoToolbox capability probe, declared interlace,
    /// source seekability. The default, and right for every session that does not have evidence
    /// the engine cannot have.
    case automatic
    /// Serve this source through `SoftwarePlaybackHost` (`AudioPlaybackHost` on an `audioOnly`
    /// session), whatever the routing concluded. Scoped to the session; it does not touch any other
    /// session on the shared engine.
    case software
}

/// The route that composes a Profile 7 FEL picture, see `LoadOptions.dualLayerRoute`.
public enum DualLayerRoute: String, Sendable, Hashable, CaseIterable {
    /// The software host decodes both layers and presents the composed picture (the default).
    case softwareHost
    /// AVPlayer decodes and times the base layer and the audio; the engine composes the enhancement layer
    /// onto its frames and presents them in a display layer on the item's timebase. Selectable on macOS,
    /// iOS and tvOS; only the Mac has run it.
    case avPlayerOutput
}

/// Which layer of a Dolby Vision source a session presents. See `LoadOptions.dolbyVisionHandling`.
/// For Profile 7, FEL (Full Enhancement Layer, `el_type == 'FEL'`) is reconstructed from both layers
/// on the software host with `DualLayerVideoDecoder` only when `LoadOptions.preferDualLayerDolbyVision`
/// is true (default false) and the capability gate passes. Otherwise a Profile 7 source goes native:
/// the single-layer 8.1 conversion where the display takes Dolby Vision, the HDR10 base layer where
/// it does not. MEL (Minimal Enhancement Layer, `el_type == 'MEL'`) always goes native, because it has
/// no residual to compose, whatever the preference.
public enum DolbyVisionHandling: String, Sendable, Equatable, CaseIterable {
    /// Dolby Vision wherever the profile and the display allow it. A Profile 7 source takes the native route (converted to single-layer 8.1 where the display takes Dolby Vision, the HDR10 base layer where it does not); its FEL is reconstructed (dual-layer Metal) instead only when `LoadOptions.preferDualLayerDolbyVision` is true, which defaults to false. The default.
    case automatic
    /// Present the HDR10 / HLG base layer and leave the Dolby Vision out of the container: `hvc1` /
    /// `av01` sample entry, `dvcC` stripped, no `SUPPLEMENTAL-CODECS`, HDR10 / HLG display criteria.
    /// The RPU NAL units stay in the bitstream and are ignored, the way a Profile 7 already plays on a
    /// display without Dolby Vision. Only for a source whose base layer is a YCbCr HDR signal: HEVC
    /// Profile 7 / 8.1 / 8.4, AV1 Profile 10.1 / 10.4, and a Profile 5 record over a VUI that declares
    /// a BT.2020 YCbCr PQ or HLG base (a mislabelled Profile 7 / 8 remux, the class this exists for).
    /// A Profile 5 or AV1 Profile 10.0 whose VUI says nothing carries IPT-PQ-c2 and has no base layer to
    /// present, so it keeps its Dolby Vision route and the engine says so in the log.
    case baseLayerOnly
    /// `.baseLayerOnly` for a Profile 7 source, `.automatic` for every other profile (AE#1157). The
    /// choice a host offers as "Profile 7: HDR10 base layer" next to the FEL fold and the plain 8.1
    /// conversion, without taking Dolby Vision away from 8.1, 8.4, 10.x or Profile 5 titles.
    ///
    /// The profile is the one the session routes as: a Profile 5 record whose own RPU reads Profile 7
    /// (AE#532) counts as Profile 7. The load resolves it once the source is open, so it costs no
    /// second open and no mode switch, and the `[AetherEngine] dolbyVisionHandling=` log line says
    /// which way it went.
    case baseLayerOnlyForProfile7

    /// The handling a source of Dolby Vision profile `dvProfile` gets: `.automatic` or `.baseLayerOnly`,
    /// never `.baseLayerOnlyForProfile7`. Every route decision reads this, not the option itself.
    public func resolved(forDolbyVisionProfile dvProfile: Int?) -> DolbyVisionHandling {
        switch self {
        case .automatic, .baseLayerOnly: return self
        case .baseLayerOnlyForProfile7: return dvProfile == 7 ? .baseLayerOnly : .automatic
        }
    }
}

/// What an untagged video stream is shown as. See `LoadOptions.untaggedVideoColor` (AE#1103).
public enum UntaggedVideoColor: Sendable, Equatable {
    /// The engine's own reading. An untagged stream is SDR and is presented as BT.709 (AE#654).
    case standard
    /// HDR10, which is BT.2020 primaries, PQ transfer (SMPTE ST 2084) and the BT.2020 non-constant-luminance matrix.
    case hdr10
    /// HLG, which is BT.2020 primaries, HLG transfer (ARIB STD-B67) and the BT.2020 non-constant-luminance matrix.
    case hlg
}

/// Clear-key CENC keys for an MP4 or fragmented MP4 source (ISO/IEC 23001-7). See
/// `LoadOptions.decryption` (AE#1180).
///
/// Every key and key ID is 16 bytes. The initializer returns nil for any other length, and when no key
/// is given at all. A key is a secret: `description`, `debugDescription` and the mirror say how many
/// keys there are and never their bytes.
public struct ClearKeyDecryption: Sendable, Equatable, CustomStringConvertible,
                                  CustomDebugStringConvertible, CustomReflectable {
    /// The key for every sample whose key ID is not in `keysByKeyID`.
    public let defaultKey: Data?
    /// Keys by the key ID the track's `tenc` box (or a sample's encryption info) names.
    public let keysByKeyID: [Data: Data]

    public init?(defaultKey: Data? = nil, keysByKeyID: [Data: Data] = [:]) {
        guard defaultKey != nil || !keysByKeyID.isEmpty,
              defaultKey.map({ $0.count == Self.byteCount }) ?? true,
              keysByKeyID.allSatisfy({ $0.key.count == Self.byteCount && $0.value.count == Self.byteCount })
        else { return nil }
        self.defaultKey = defaultKey
        self.keysByKeyID = keysByKeyID
    }

    /// The length of a CENC key and of a key ID.
    static let byteCount = 16

    public var description: String {
        "ClearKeyDecryption(defaultKey: \(defaultKey == nil ? "none" : "set"), keyIDs: \(keysByKeyID.count))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

public struct LoadOptions: Sendable, Equatable {
    /// Diagnostic identity only; retained with the source across internal reloads.
    public var sourceDiagnosticsContext: SourceNetworkDiagnostics.Context? = nil
    /// Diagnostic lever: omit BT.2020 / transfer / YCbCr matrix from AVDisplayCriteria so AVPlayer re-reads color from the bitstream. Default off.
    public var omitCriteriaColorExtensions: Bool
    /// The engine writes no display criteria because AVKit does: `true` is `DisplayCriteriaOwner.avKit`, and the
    /// engine holds play() up to a second for AVKit's write on HDR and Dolby Vision content. Also the setting for
    /// previews and `aetherctl`, where no panel exists. A host that keeps the panel in its system format, or
    /// writes criteria itself, wants `displayCriteriaOwner = .host` instead. Default off.
    public var suppressDisplayCriteria: Bool
    /// Who writes `preferredDisplayCriteria` for this load (AE#842). `.engine` (default) defers to
    /// `suppressDisplayCriteria`; `.avKit` and `.host` win over it. See `DisplayCriteriaOwner`.
    public var displayCriteriaOwner: DisplayCriteriaOwner = .engine
    /// Extra HTTP headers for HEAD probe, Range chunks, side-demuxer fetches. On the loopback paths they are NOT forwarded to AVPlayer (it hits the local server); on `nativeRemoteHLS` they ride into the AVURLAsset so header-enforcing origins (IPTV Referer / User-Agent / Authorization) work (#119). Forwarded to `selectSidecarSubtitle` by default; pass explicit headers to override (#32). Default empty.
    public var httpHeaders: [String: String]
    /// Clear-key CENC keys for an encrypted MP4 or fragmented MP4 source (AE#1180). The demuxer
    /// decrypts every sample before either route sees it, so the native and the software path both get
    /// clear media. Without keys, a source whose audio or video is encrypted fails the load with
    /// `AetherEngineError.encryptedWithoutKey` instead of decoding ciphertext. Names the session.
    /// Default nil.
    public var decryption: ClearKeyDecryption? = nil

    /// Opt-in decoded-frame diagnostics for SDR native loopback playback. Default off.
    /// Samples an additional AVPlayerItemVideoOutput; reports output gaps, not physical display
    /// freezes. Disabled during seek/pause, external playback and mobile background activity.
    public var nativeVideoFrameDiagnostics: Bool = false

    /// Opt-in bounded repair of stalled SDR decoded output on native loopback playback.
    /// Enables frame observation independently of diagnostics. Default off; short gaps,
    /// unavailable output, PiP, background, external playback, pause and seeks never repair.
    /// Output that shows only its keyframes counts as stalled too (AE#1346).
    public var nativeVideoFrameRecovery: Bool = false

    /// The host owns the retry after a verified live replay exhausts in-engine recovery: the engine
    /// publishes `liveSourceReplayExhausted` and waits for `retryLiveSourceRecovery()`. Default off,
    /// where that exhaustion publishes `liveSourceReset` like any other source loss, so a host that
    /// only knows that event still retunes instead of holding the last frame.
    public var hostRetriesExhaustedLiveReplay: Bool = false

    /// Diagnostic lever: force dvh1 codec tags + master playlist regardless of display capability. OFF by default: non-DV displays route DV through the media playlist (no master) so AVPlayer auto-tonemaps the HEVC base layer (only path that avoids AVFoundationErrorDomain -11868 on tvOS 26). AetherEngine#4.
    public var keepDvh1TagWithoutDV: Bool

    /// AE#455, EXPERIMENTAL, default OFF. On a display with no Dolby Vision of its own, serve a Profile 8.1
    /// source the way a Profile 5 source is served: `dvh1` sample entry, container `dvcC` rewritten to
    /// profile 5 / compatibility 0, `CODECS="dvh1.05.LL"`. AVPlayer then runs its own DV composition and
    /// applies the per-frame RPU to the pixels before they reach the panel, instead of handing the panel the
    /// static-metadata HDR10 base layer it hands it today.
    ///
    /// The bitstream is untouched: only the container's claim about it changes. What makes that survivable is
    /// that a P8.1 RPU already carries the mapping out of its HDR10 base layer, so the composer does not need
    /// the container to tell it what the base layer is. What makes it experimental is that this is not what
    /// the profile field means, and a tvOS build that reads the base layer's colorimetry from the profile
    /// rather than the RPU would render IPT out of YCbCr (the green/violet cast of AE#4 and AE#176).
    ///
    /// Ignored when the display does support Dolby Vision, and applies to HEVC Profile 8.1 and to Profile 7,
    /// which is served as the Profile 8.1 it is converted to. Reported by DrHurt against a Samsung HDR10 panel.
    public var forceDolbyVisionOnNonDVDisplay: Bool

    /// Sodalite#245, default OFF. Lets a source's own HDR10+ (ST 2094-40) outrank the
    /// `forceDolbyVisionOnNonDVDisplay` route.
    ///
    /// The forced route packages the Dolby Vision as Profile 5, so AVPlayer composes the RPU and the panel
    /// receives HDR10 with the dynamic mapping already in the pixels. A Profile 8.1 remux very often carries
    /// HDR10+ in its HDR10 base layer as well, and an HDR10+ panel would rather have that: on the native
    /// Profile 8.1 route the base layer reaches the panel with its HDR10+ metadata intact. With this on, a
    /// load that would take the forced route reads the head of the video stream first (the packets
    /// `avformat_find_stream_info` already queued, plus a few more within a small budget), and a source
    /// that carries HDR10+ keeps the native route. A source without it still takes the forced route.
    ///
    /// Whether the panel takes HDR10+ is not observable on tvOS (`AVPlayer.HDRMode` has no HDR10+ value), so
    /// the claim is the host's, the same way `panelPresentsDolbyVision` is. On a panel that only takes
    /// static HDR10 this costs the RPU composition for exactly the sources that carry HDR10+.
    ///
    /// Read only where `forceDolbyVisionOnNonDVDisplay` would apply: a display without Dolby Vision, HEVC
    /// Profile 8.1 or Profile 7, `dolbyVisionHandling == .automatic`, on the native route. The head scan runs
    /// on a seekable VOD source only; a live load keeps the forced route. A rebuild of the running session
    /// also counts HDR10+ the segment producer has seen since, so turning this on mid-session through
    /// `reloadAtCurrentPosition(applying:)` takes effect.
    public var preferHDR10PlusOverForcedDolbyVision: Bool

    /// A `DolbyVisionHandling`. Default `.automatic`. `.baseLayerOnly` presents the HDR10 / HLG base layer
    /// of a Dolby Vision source and leaves the Dolby Vision out of the container, on every display: the
    /// route a host offers as "Dolby Vision: off (HDR10)".
    ///
    /// The case it exists for is a source whose Dolby Vision is wrong and whose base layer is right. A
    /// remux that carries a Profile 7 RPU under a container record claiming Profile 5 is the reported
    /// shape: the record says IPT-PQ-c2, the VUI says BT.2020 YCbCr PQ, and a player that believes the
    /// record decodes YCbCr as IPT (the green / violet cast of AE#4 and AE#176). No player can tell which
    /// half is lying from the container alone, so the choice is the host's, and a host that offers it
    /// offers it per title.
    ///
    /// Applies to the profiles whose base layer is a YCbCr HDR signal (HEVC 7 / 8.1 / 8.4, AV1 10.1 /
    /// 10.4) and to a Profile 5 record whose VUI declares one; a Profile 5 or AV1 10.0 whose VUI says
    /// nothing has no base layer to present and keeps its route. A tuning field: correctable on the
    /// playing session through `reloadAtCurrentPosition(applying:)`. Takes precedence over
    /// `forceDolbyVisionOnNonDVDisplay`, which asks for the opposite. On the software path
    /// it leaves the RPU off the frames of the same profiles, and lifts the Profile 5 refusal (#176) for a
    /// record the VUI contradicts.
    ///
    /// `.baseLayerOnlyForProfile7` (AE#1157) is `.baseLayerOnly` for a Profile 7 source and `.automatic`
    /// for every other one, decided once the source is open. It is the per-library form of the same
    /// choice: "play my UHD Blu-ray rips as HDR10" without losing Dolby Vision on streaming-style 8.1.
    public var dolbyVisionHandling: DolbyVisionHandling
    /// What playback does with HDR10+ in the video stream. `.keep` is the default. `.strip` presents an
    /// H.264 / HEVC stream as plain HDR10. See `HDR10PlusHandling` for the cases it does not cover.
    public var hdr10PlusHandling: HDR10PlusHandling

    /// What to show a video stream as when it carries no colour description at all (AE#1103). Some
    /// IPTV and re-encoded files are HDR10 with every tag stripped (no VUI colour, no HDR SEI, no
    /// container colour). The engine cannot tell such a stream from SDR and plays it as BT.709 (AE#654),
    /// so the picture looks pale. A host that knows better (its own frame check, a per-title switch)
    /// sets `.hdr10` or `.hlg` here.
    ///
    /// It applies only when the stream is at least 10 bit, declares none of primaries, transfer and
    /// matrix (neither in the bitstream nor in the container) and is not Dolby Vision. A stream that
    /// declares anything keeps what it declares, so the option is safe to set for a whole library.
    /// The range stays as declared and is limited where the stream says nothing. When it applies, the
    /// whole session follows, which means the route, the display criteria, the `colr` box of the
    /// native stream, the software path's frame tags and `probe(url:options:)`. The log says when it
    /// was used.
    ///
    /// A tuning field, correctable on the playing session through `reloadAtCurrentPosition(applying:)`
    /// on a URL source. A custom `IOReader` source refuses the change with
    /// `SessionReloadRefusal.untaggedVideoColorNeedsFreshLoad`. Default `.standard`.
    public var untaggedVideoColor: UntaggedVideoColor = .standard

    /// Opt in to full dual-layer Dolby Vision decoding of Profile 7 FEL streams, composed on the GPU, instead of
    /// the native route (the single-layer Profile 8.1 conversion, or the HDR10 base layer). When true, `dolbyVisionHandling` is `.automatic`, the stream's
    /// enhancement layer is FEL, VideoToolbox decodes HEVC in hardware and the stream fits the real-time
    /// budget (`DualLayerRouteDecision.maximumPixelsPerSecond`: UHD at 30 fps plus a 1080p enhancement
    /// layer), the stream routes through the dual-layer pipeline (SoftwarePlaybackHost +
    /// DualLayerVideoDecoder). A Profile 7 MEL stream, and anything the device cannot decode twice in real
    /// time, keeps the native route either way (8.1 where the display takes Dolby Vision, the HDR10 base
    /// layer where it does not); the load logs one line saying which route it took and why. The source
    /// must be a seekable VOD: live and non-seekable sources keep the native route. Default false.
    ///
    /// Needs the `DualLayerDolbyVision` package trait (off by default): without it this is a no-op and
    /// every Profile 7 source keeps the native route (`AetherEngine.OptionalComponent.dualLayerDolbyVision`).
    ///
    /// The route does not consult the display. With this on and a display that does not take Dolby
    /// Vision, the route is still taken: the composed full-FEL picture is presented with its attached
    /// metadata, and how tvOS presents it is up to the platform. The audio trade-off below applies there
    /// too.
    ///
    /// A tuning field: `reloadAtCurrentPosition(applying:)` carries a change on a URL source (which
    /// re-runs `load()`). On a custom `IOReader` source a Profile 7 session refuses it with
    /// `SessionReloadRefusal.dualLayerRouteNeedsFreshLoad`, because the in-place rebuild keeps the route
    /// the session was loaded with; call `load()` again instead.
    ///
    /// Known trade-off, audio: the route runs on the software host, whose audio is decoded by FFmpeg and
    /// played through the sample-buffer audio renderer, and on tvOS only AVPlayer emits Dolby Atmos objects.
    /// An E-AC-3 (JOC) track therefore plays as its channel-bed core (5.1 or 7.1), without the Atmos objects,
    /// where the native route would hand it to AVPlayer unchanged. TrueHD behaves as on the native route,
    /// which also decodes it and loses the objects. Not engineered around.
    public var preferDualLayerDolbyVision: Bool = false

    /// Which route composes the Profile 7 FEL picture once `preferDualLayerDolbyVision` has chosen the
    /// dual-layer route. Default `.softwareHost`, the route described above. `.avPlayerOutput` is the
    /// second route: AVPlayer plays the base layer and the audio from the engine's loopback HLS
    /// stream and owns the clock, the engine composes the enhancement layer onto AVPlayer's decoded
    /// frames with the same composer and presents the result in a display layer that follows the item's
    /// timebase. It changes nothing unless `preferDualLayerDolbyVision` is on and the route decision takes
    /// the dual-layer route; anywhere else (a MEL or non-Profile 7 source, a build without the
    /// `DualLayerDolbyVision` trait, a source that is not hvcC-framed or whose frame rate is unknown) the
    /// session loads as it would with `.softwareHost`. It is built for macOS, iOS and tvOS; only the Mac has
    /// run it, and the tvOS and iOS builds have not played a Profile 7 title on a device. The picture is a
    /// layer of the bound `AetherPlayerView`, so a host that shows `currentAVPlayer` in its own player
    /// view controller gets no picture from it. While another screen holds the picture (AirPlay, an
    /// external display) the route stops and AVPlayer shows the 8.1 base layer; Picture in Picture is
    /// unavailable on it (`AetherEngine.nativePlayerLayer` is nil). Audio is AVPlayer's on this route, so
    /// the Atmos trade-off above does not apply.
    /// A tuning field, with the same fresh-load rule for a custom source as `preferDualLayerDolbyVision`.
    public var dualLayerRoute: DualLayerRoute = .softwareHost

    /// Whether a Profile 7 FEL source on the native route gets its enhancement-layer luma residual folded
    /// into the Profile 8.1 RPU's luma curve per scene (AE#988, the `DolbyVisionFelCurves` package trait).
    /// Default true, which is the behaviour of every build with the trait. False keeps the plain mode 2
    /// conversion: no GOP held back between demuxer and segmenter, no base- and enhancement-layer decode
    /// per scene, so a start or a seek is as fast as on a build without the trait (AE#1018 measured a
    /// resume 0.5 to 4 s faster on an Apple TV 4K). Use it to turn the fold off for a title a viewer
    /// reports, or to compare the two on one build.
    ///
    /// Independent of this field, the fold pauses on its own where its RPU cannot reach the picture: on tvOS,
    /// at a display without Dolby Vision whose panel presents HDR10 (predicted at load, see AE#1018), off the
    /// `forceDolbyVisionOnNonDVDisplay` route (measured: tvOS hands such a panel the base layer). A Mac, a
    /// panel in SDR and the Profile 5 route all apply the RPU, so the fold stays on there.
    ///
    /// Without the `DolbyVisionFelCurves` trait this field is ignored, like `preferDualLayerDolbyVision`
    /// without `DualLayerDolbyVision`. A tuning field: `reloadAtCurrentPosition(applying:)` carries a
    /// change, and every producer the session builds afterwards (seek, revive) reads the new value.
    public var foldsDolbyVisionFEL: Bool = true

    /// Opt in to upscaling SDR video below 1080p (coded width under 1920 and height under 1080) to the
    /// display's native pixel size (#846). Such a source routes through `SoftwarePlaybackHost`. What scales
    /// it depends on its size under the default `.automatic` scaler. SD (at most 1024x576, 8-bit 4:2:0) runs
    /// VideoToolbox low-latency super resolution where the device and frame size allow it, then Lanczos-3
    /// to the display aspect; without a super-resolution factor it runs Lanczos alone. Anything larger
    /// (720p) runs Lanczos-3, or EWA Lanczos with `ewaLanczos`, straight to the display, 8 or 10-bit
    /// (AE#1229). Needs tvOS / iOS / macOS 26. HDR (PQ, HLG), Dolby Vision, a display no larger than the source,
    /// an AirPlay receiver showing the video and a demuxed-audio live stream keep their usual route; the
    /// load logs one `[Upscale]` line saying which. The stage never stops playback: a frame it cannot
    /// process is delivered as decoded, and repeated failures or a sustained overrun of the frame budget
    /// switch it off for the session (`AetherEngine.activeUpscale`). Default false.
    ///
    /// A tuning field: `reloadAtCurrentPosition(applying:)` carries a change on a URL source, which
    /// re-runs `load()` and re-decides the route. On a custom `IOReader` source turning it off is honoured
    /// in place, and turning it on is refused with `SessionReloadRefusal.upscaleRouteNeedsFreshLoad`.
    public var upscalesLowResolutionVideo: Bool = false

    /// Which scaler the upscale stage runs when `upscalesLowResolutionVideo` is on (AE#1039). `.automatic`
    /// (the default) is the route described there. `.lineArt` replaces it with a 2x line-art network
    /// (Anime4K, mode and size from `lineArt`) made for animation, and widens the route to 1080p sources
    /// and 10-bit SDR.
    /// It suits drawn content only, so a host sets it per title (from the genre, or a per-show switch).
    /// Ignored while `upscalesLowResolutionVideo` is off. A tuning field like it.
    public var upscaleScaler: UpscaleScaler = .automatic

    /// Which Anime4K mode and network size `.lineArt` runs (AE#1317). The default is today's `.lineArt`:
    /// mode A (restore, then upscale) in the small size. Larger sizes cost about twice (medium) and four
    /// times (large) as much GPU time; a size the device cannot keep up with steps down by itself
    /// (`LineArtSettings`). Ignored unless `upscaleScaler` is `.lineArt`. A tuning field like it.
    public var lineArt: LineArtSettings = LineArtSettings()

    /// Opt in to upscaling SDR 1080p sources (larger than 1280x720 on either axis, at most 1920x1080, so
    /// cropped rips such as 1916x1036 count) to the display with `UpscaleScaler.lanczos`. An Apple TV
    /// scales such a picture to a 4K display bilinearly on both playback paths (measured on an A15, tvOS
    /// 27.2); Lanczos-3 keeps clearly more detail at about 8 ms of GPU per frame there. With
    /// `upscalesLowResolutionVideo` also on, a cropped 1080p source runs the same Lanczos either way. Like the low-resolution stage it moves the session to
    /// `SoftwarePlaybackHost`, with the same exceptions (HDR, Dolby Vision, a display no larger than the
    /// source, a wireless AirPlay route, a demuxed-audio live stream). Separate from
    /// `upscalesLowResolutionVideo` because 1080p is most of a library, and the software path has costs a
    /// host should let its user weigh. A `.lineArt` title keeps line art at 1080p when that option is on.
    /// Default false. A tuning field like `upscalesLowResolutionVideo`.
    public var upscalesFullHDVideo: Bool = false

    /// Runs a Lanczos plan (`upscalesFullHDVideo`, `upscaleScaler` `.lanczos`, and 720p under the default
    /// `.automatic` scaler) as libplacebo's EWA
    /// Lanczos instead of the separable Lanczos-3: one radial (polar) pass per plane, with the filter,
    /// anti-ringing and sigmoid these settings name. Only where the ratio repeats (1080p and 720p to 4K);
    /// SD and every other ratio keep the separable stage, where EWA costs 10 to 15 times as much. nil (the
    /// default) keeps the separable Lanczos-3. A
    /// line-art stage that falls back to Lanczos takes the separable one, since it fell back for cost. EWA
    /// that overruns the frame budget falls back to the separable Lanczos-3 for the session. GPUs older than
    /// A11 (Apple TV 4K 1st gen) always take the separable one: EWA hangs the GPU there. Ignored while
    /// no Lanczos plan runs. A tuning field like `upscalesLowResolutionVideo`.
    public var ewaLanczos: EWALanczosSettings?

    /// tvOS: leave a title that starts on a Dolby Digital Plus track with Atmos (E-AC-3 JOC) on the native
    /// path instead of upscaling it, where the software path would drop the Atmos. That path, where the
    /// upscaler runs, keeps it with `objectAudioRendering` on (decoded into a bed with heights, 5.1 at
    /// 48 kHz, VOD) and mixes it to plain channels otherwise. Applies to every scaler and source size. Not when
    /// something else already chose the software path, or when `audioShaping` is active, which decodes the
    /// track anyway. Decided once per load from the track it starts on: switching to an Atmos track later
    /// keeps the upscaler. No effect on iOS and macOS, whose software path keeps the Atmos. Default false.
    public var upscaleYieldsToAtmos: Bool = false

    /// Opt in to picture processing for HDR10 titles brighter than the display (#957). nil (the default)
    /// is off.
    ///
    /// What it costs: a processed title plays on `SoftwarePlaybackHost`, not AVPlayer. There it has no
    /// AVPlayer Picture in Picture (the host presents `softwarePiPSource` instead), less over AirPlay (the
    /// sound goes to the receiver, the picture stays on this device), and an E-AC-3 Atmos (JOC) track
    /// plays as its channel bed, without the objects, because on tvOS only AVPlayer emits them.
    ///
    /// What it does: every decoded frame runs a BT.2390 tone map in the PQ domain, from the source peak
    /// (MaxCLL when it is below the mastering peak, else the mastering peak) to
    /// `VideoProcessingOptions.targetPeakNits`, and the frame goes out with HDR10 metadata that says the
    /// target, so the display does not tone map it again. Needs tvOS / iOS / macOS 26. These keep their
    /// usual route: Dolby Vision, a source that is not HDR10 (SDR, HLG), a display that does not take
    /// HDR10, a source whose container declares no mastering display and no MaxCLL, a source peak at or
    /// below the target, a wireless AirPlay route and a demuxed-audio live stream. The load logs one
    /// `[VideoProcessing]` line saying which.
    ///
    /// The processing never stops playback: a frame it cannot process is delivered as decoded, and
    /// repeated failures, a sustained overrun of the frame budget or HDR10+ metadata in the stream switch
    /// it off for the session (`AetherEngine.activeVideoProcessing`). A session it alone moved to the
    /// software path then reloads on the native path (URL sources, not live).
    ///
    /// A tuning field: `reloadAtCurrentPosition(applying:)` carries a change on a URL source, which
    /// re-runs `load()` and re-decides the route. On a custom `IOReader` source turning it off is honoured
    /// in place, and turning it on or changing the target is refused with
    /// `SessionReloadRefusal.videoProcessingRouteNeedsFreshLoad`.
    public var videoProcessing: VideoProcessingOptions? = nil

    /// Convert HDR10+ to Dolby Vision for a display that presents Dolby Vision. Default `false`.
    ///
    /// A Dolby Vision TV without HDR10+ (LG and Sony panels, most projectors) otherwise receives an HDR10+
    /// title as plain HDR10 and one static grade for the whole film. With this set, an HEVC PQ source that
    /// carries HDR10+ and no Dolby Vision of its own is served as Dolby Vision Profile 8.1 on such a display:
    /// the HDR10 base layer unchanged (its HDR10+ included), a Profile 8.1 configuration record, and one RPU per
    /// picture generated from that picture's HDR10+, the way `dovi_tool generate --hdr10plus-json` does it
    /// (`HDR10PlusDolbyVisionMapping` documents the mapping). `dolbyVisionConversion` reads
    /// `.hdr10PlusToProfile81` and `videoFormat` `.dolbyVision`.
    ///
    /// Whether the source carries HDR10+ is read from its first video packets before the display is asked
    /// for Dolby Vision, on the load's own connection. A display without Dolby Vision, a source without
    /// HDR10+, a live session, and a session on the software path keep their route, and so does one with
    /// `dolbyVisionHandling = .baseLayerOnly` or `hdr10PlusHandling = .strip`. A load identity field: it
    /// decides what the display is asked for at load, which an in-place rebuild does not ask again, so
    /// `reloadAtCurrentPosition(applying:)` refuses to change it and the next load takes it.
    public var convertsHDR10PlusToDolbyVision: Bool

    /// Mirror of `AVDisplayManager.isDisplayCriteriaMatchingEnabled`. Default `true`. When `false`, engine routes HDR sources through the media playlist (auto-tonemap path) because AVKit cannot switch the panel.
    public var matchContentEnabled: Bool

    /// Host assertion that the panel is presenting HDR right now. Default `false` (conservative SDR branch).
    /// When set, master playlist VIDEO-RANGE=PQ and SUPPLEMENTAL-CODECS=dvh1 are accepted upfront for the
    /// HDR10-to-DV upgrade.
    ///
    /// AE#459: this is an OR term over the engine's own readout, not a replacement for it, and it counts on
    /// every platform rather than only where the host suppresses display criteria. The readout it backs up
    /// is `UIScreen.currentEDRHeadroom > 1`, which answers only around a dynamic-range TRANSITION: an Apple
    /// TV whose output format is locked to HDR never makes one, so it reads as an SDR panel forever, and on
    /// tvOS 27 the property has stopped answering at all on at least one box. A host that knows the panel is
    /// in HDR (a user setting, its own probe) says so here.
    public var panelIsInHDRMode: Bool

    /// Serve the HDR master to an HDR-eligible display whose panel state is unproven, and let AVFoundation's
    /// acceptance or refusal be the readout. Default `true`, VOD and live.
    ///
    /// AE#459: `UIScreen.currentEDRHeadroom` is the only tvOS property that ever reported the panel's mode,
    /// and it is measurably unreliable. On one Apple TV 4K 3rd gen on tvOS 26.6 it read a flat 1.00
    /// across 46 samples of HDR content while the TV's own info display reported HDR, and later the same
    /// day, same box, same output format, same title, it read 1.20. What moves it is not established: the
    /// output mode was blamed and then refuted by running the comparison back the other way. The cost of a
    /// wrong 1.00 is not the picture, which media-direct carries unchanged, but the manifest: the SUBTITLES rendition, the AUDIO rendition that
    /// is the only place AVFoundation reads an HLS language from, and SUPPLEMENTAL-CODECS.
    ///
    /// Refusal costs one in-place media fallback, measured at 223 ms end to end on that box (`-11868` after
    /// 54 ms, zero `errorLog` events, position kept, no visible black frame), and it is latched for the
    /// process, so a genuinely SDR panel pays it once rather than per title. A panel that proves itself
    /// through the headroom never attempts anything.
    ///
    /// Turn it off for a host that knows its display is SDR and would rather not spend that once. Live
    /// attempts too: the refusal arrives before the first frame, so the live fallback's rejoin at the edge
    /// (#130) lands where the session was joining anyway. Excluding it left a live session on a panel
    /// parked in HDR with no proof at all, labelled SDR for its whole length.
    public var attemptsHDRMasterOnUnprovenPanel: Bool

    /// Host assertion that this display presents Dolby Vision. Default `false`. Not a capability the engine
    /// observed, a claim the host makes about hardware it knows.
    ///
    /// AE#493: `AVPlayer.availableHDRModes` is `API_UNAVAILABLE(macos)`, so a Mac has no per-mode capability
    /// table at all, and `eligibleForHDRPlayback` answers HDR10 and HLG but cannot answer this one. Setting
    /// it publishes `videoFormat = .dolbyVision` and asks the tvOS display-criteria handshake for `dvh1`.
    /// HDR support rides along because DV is an HDR format; HDR10 and HLG capability are not implied.
    ///
    /// It no longer decides the PACKAGING of a Profile 5, 8.1 or 8.4 source. 6.72.0 gave the non-DV branch
    /// its `dvcC` back and 6.73.0 its `SUPPLEMENTAL-CODECS`, so those three grades serve byte-identical
    /// manifests and segments either way (measured on macOS against the matched Dolby grades: master,
    /// media playlist, `init.mp4` and `seg0.mp4` md5-identical with and without the claim). Profile 7,
    /// whose RPU is converted to 8.1 per packet, and AV1 Dolby Vision, whose record is read only on a
    /// display that takes it, are still gated on it.
    ///
    /// A wrong claim is cheap on the class of failure the engine classifies, and that class is not the whole
    /// space. AVPlayer refusing the master with -11868 / -11848 fails the ITEM, and the engine falls back to
    /// the media playlist once, in place, at the same position, where AVPlayer tone-maps the base layer;
    /// correctable mid-session through `reloadAtCurrentPosition(applying:)`. Two measured limits on that:
    /// on macOS the wrong claim was not refused at all (a DV master on a Mac with no DV display plays,
    /// macOS 26.5.2), and a stall is not an item failure, so the fallback above does not fire for the
    /// -15628 an HDR10-only panel showed on the DV packaging in May 2026 (AE#4). That stall is no longer
    /// the claim's to own: since 6.72.0 / 6.73.0 the same packaging reaches such a panel with or without
    /// it, and it did not reproduce on tvOS 26.6. What the claim can still move on the route is HDR
    /// readiness, since `supportsHDR` rides along, and that is the -11848 the fallback does catch.
    ///
    /// Asserting also turns `forceDolbyVisionOnNonDVDisplay` off, since that one is gated on the display
    /// having no DV. On tvOS, DV composition on a panel without Dolby Vision is what that flag is for, and
    /// its packaging is the one device-verified on that panel class (AE#455).
    public var panelPresentsDolbyVision: Bool

    /// Bridge encoder for codecs that cannot stream-copy into fMP4 (TrueHD, DTS, DTS-HD MA, MP3, Opus, EAC3-from-MKV-without-dec3-extradata).
    ///
    /// - `.surroundCompat` (default): EAC3 128 kbps/ch. Surround on every sink, including a soundbar behind legacy ARC. Lossy; downmixes 7.1 to 5.1.
    /// - `.lossless`: FLAC up to 7.1. Needs a sink that takes multichannel LPCM (an AVR over HDMI, or an AVR or soundbar on eARC); legacy-ARC routes silently downmix to stereo. The engine cannot tell the two apart from the route (AE#794). It also ranks a lossless track ahead of a lossy one of the same language in the `preferredAudioLanguages` pick (AE#1303).
    public var audioBridgeMode: AudioBridgeMode

    /// TrueHD Atmos and DTS:X delivery (#731). `.off` (default) keeps `audioBridgeMode`'s 7.1 channel
    /// decode; `.render(layout)` renders the objects and heights into `layout` and delivers the bed as
    /// 24-bit PCM, or as Apple Positional Audio on an AirPlay route, which reaches an Atmos receiver as
    /// Dolby MAT with its heights; `.apac(layout)` / `.lpcm(layout)` force one form. See
    /// `ObjectAudioRendering`. Needs the `TrueHDObjectAudio` / `DTSXObjectAudio` package traits (off by
    /// default): without a codec's trait this is a no-op for that codec, which keeps `audioBridgeMode`
    /// (`AetherEngine.OptionalComponent`).
    public var objectAudioRendering: ObjectAudioRendering

    /// Whether `objectAudioRendering` applies to DTS:X. `true` (default) renders TrueHD Atmos and DTS:X
    /// alike. `false` keeps every DTS track of this load on `audioBridgeMode`'s 7.1 channel decode while
    /// TrueHD Atmos still renders into the asked layout, so one load covers a file that carries both, and
    /// a switch between them needs no reload (AE#1060). Also stops the initial track pick from preferring
    /// a DTS:X track for its heights.
    public var rendersDTSXObjectAudio: Bool = true

    /// tvOS, experimental: the codecs that go to an HDMI receiver undecoded, wrapped into IEC 61937 bursts,
    /// so the receiver shows and decodes the original format. Empty (the default) decodes everything.
    /// A DTS-HD track goes whole with `.dtsHD`, as its core with only `.dts`, and decodes with neither, so
    /// a sink that decodes TrueHD but not DTS-HD (a Sonos) takes `[.ac3, .eac3, .dts, .trueHD]` (AE#1327).
    /// Takes the FFmpeg host, also under a picture. Needs Continuous Audio Connection off in the tvOS
    /// settings: with it on, tvOS wraps every output in Dolby MAT, so the engine detects it and decodes as
    /// before. The bursts go out through Remote IO with the renderer as the clock (AE#1302, see
    /// `docs/formats.md`). TrueHD needs eight PCM channels at 192 kHz arriving bit for bit, and decodes where
    /// tvOS grants fewer than eight channels. It also needs `audioBitstreamMediaClock` and
    /// the `BitstreamMediaClock` trait, and decodes without them.
    public var audioBitstreamPassthroughCodecs: Set<BitstreamCodec> = []

    /// tvOS, experimental: DTS-HD under `.dtsHD` goes over eight channels at 192 kHz (HDMI high bit rate)
    /// instead of stereo, through Remote IO like TrueHD. The wider transport carries the DTS:X peaks that
    /// stereo has to send as their core. Off by default: a Samsung HW-Q990F locked on it, two Denons
    /// (AVR-X1700H, AVR-X1800H) played eight-channel bursts as noise (AE#1302). Where tvOS grants fewer
    /// than eight channels, DTS-HD goes in stereo as without this. Also needs `audioBitstreamMediaClock` and
    /// the `BitstreamMediaClock` trait; without them DTS-HD always goes in stereo.
    public var audioBitstreamDTSHDHighBitRate: Bool = false

    /// tvOS, experimental: a DTS:X track decodes instead of going out over the stereo transport, whole or as
    /// its core. Many DTS:X frames do not fit there and go as the core alone, so a receiver can keep switching
    /// between DTS-HD and DTS and drop out each time (Denon AVR-X1700H, Sony STR-DH790, AE#1302). Decoded, the
    /// track stays lossless, with heights under `objectAudioRendering`. Other DTS tracks are not affected, and
    /// with `audioBitstreamDTSHDHighBitRate` DTS:X still goes whole where that option takes effect. Goes by
    /// the profile the probe found, which misses some DTS:X tracks.
    public var audioBitstreamDecodesDTSX: Bool = false

    /// tvOS, experimental: Dolby Digital and Dolby Digital Plus tracks under
    /// `audioBitstreamPassthroughCodecs` go out with a dialogue level (dialnorm) of -31, so the receiver
    /// does not turn them down. Off by default: tracks then differ in loudness as they were mastered. Decoded
    /// Dolby tracks are not affected, no decoder here applies the level. An Atmos track can carry a check of
    /// its own over the old value that cannot be redone, so a receiver may play it without Atmos.
    public var audioBitstreamIgnoresDialnorm: Bool = false

    /// tvOS, experimental: names the HDMI output as the clock Remote IO runs on, through a Remote IO property
    /// Apple does not document (2024). Needs the `BitstreamMediaClock` package trait; without it the code is
    /// not compiled and this does nothing. App Store Review Guideline 2.5.1 allows public APIs only, so leave
    /// the trait off in an App Store build. Eight-channel transports (TrueHD, DTS-HD at high bit rate) only
    /// go out with this on, because every receiver tested without it played them as noise. Stereo transports
    /// do not need it: the engine gets the right clock with a short silent Atmos clip (AE#1302).
    public var audioBitstreamMediaClock: Bool = false

    /// Shorthand for `audioBitstreamPassthroughCodecs`: true adds `BitstreamCodec.compressed` (and
    /// `BitstreamCodec.lossless` if `audioBitstreamPassthroughLossless` is set), false empties the set.
    @available(*, deprecated, message: "Use audioBitstreamPassthroughCodecs")
    public var audioBitstreamPassthrough: Bool {
        get { !audioBitstreamPassthroughCodecs.isEmpty }
        set {
            guard newValue else { audioBitstreamPassthroughCodecs = []; return }
            let wasEmpty = audioBitstreamPassthroughCodecs.isEmpty
            audioBitstreamPassthroughCodecs.formUnion(BitstreamCodec.compressed)
            if wasEmpty, legacyBitstreamLossless { audioBitstreamPassthroughCodecs.formUnion(BitstreamCodec.lossless) }
        }
    }

    /// Shorthand for `audioBitstreamPassthroughCodecs`, with the old rule that it only counts while
    /// passthrough is on: true adds `BitstreamCodec.lossless` to a set that is not empty, false takes it out.
    @available(*, deprecated, message: "Use audioBitstreamPassthroughCodecs")
    public var audioBitstreamPassthroughLossless: Bool {
        get {
            audioBitstreamPassthroughCodecs.isEmpty ? legacyBitstreamLossless
                : audioBitstreamPassthroughCodecs.isSuperset(of: BitstreamCodec.lossless)
        }
        set {
            legacyBitstreamLossless = newValue
            guard !audioBitstreamPassthroughCodecs.isEmpty else { return }
            if newValue { audioBitstreamPassthroughCodecs.formUnion(BitstreamCodec.lossless) }
            else { audioBitstreamPassthroughCodecs.subtract(BitstreamCodec.lossless) }
        }
    }

    /// The deprecated lossless switch as the host last set it. Lossless set first and passthrough after
    /// still sends TrueHD and DTS-HD, as it did when the two were separate flags. It only counts while the
    /// set is empty: a set the host wrote itself is never widened by it.
    var legacyBitstreamLossless = false

    /// How a 3D source is presented where the system shows stereo (visionOS; elsewhere every source plays
    /// 2D as before). `.automatic` (default) keeps an MV-HEVC stream's second view and presents the frame
    /// packing a container declares; `.sideBySide` / `.overUnder` say what the file's name alone says (a
    /// host's per-title choice); `.mono` plays 2D. Frame packing is signalled on HEVC only: AVPlayer
    /// refuses it on H.264 over HLS, so an H.264 packed frame plays 2D. See `StereoVideoSignal`. A tuning
    /// field: `reloadAtCurrentPosition(applying:)` carries a change (a viewer's per-title 2D / 3D choice).
    public var stereoPresentation: StereoPresentation = .automatic

    /// The part of the frame that is picture, normalized like `PictureArea.rect` (0...1, origin top-left),
    /// for a film whose bars are painted into the frame (AE#1260). On the native route the init segment
    /// then declares it as a clean aperture (`clap`), so AVPlayer presents the picture at its real size
    /// (`presentationSize` 1920x816 for a 2.39:1 film in 1920x1080) and AVKit's own zoom, the tvOS
    /// double-tap and `.resizeAspectFill` have bars to remove.
    ///
    /// The engine declares less than asked rather than more: the crop is centred (each axis keeps the
    /// thinner of its two bars on both sides), rounded down to even lines, and an axis whose bars are under
    /// 1% stays whole. It is ignored on PQ, HLG and Dolby Vision tracks, where AVFoundation squeezes the
    /// frame into the aperture instead of cropping (AE#1094); when the source carries a crop of its own;
    /// on the 3840x2176 padding route; on live sessions; on the software path and `nativeRemoteHLS`,
    /// which mux nothing.
    /// `AetherEngine.declaredCleanAperture` says what was declared. Every init of the session carries
    /// the same box, so the presentation size never changes mid-session. nil (default) changes nothing.
    /// A tuning field: `reloadAtCurrentPosition(applying:)` carries a change.
    public var declaredPictureArea: CGRect? = nil

    /// Measure the picture area while loading and declare it like `declaredPictureArea` (AE#1260). The
    /// engine samples keyframes spread over the film (`PictureAreaSurvey`) before the session builds its
    /// first init, and declares the area only when the samples clearly agree. Otherwise it declares
    /// nothing and the film starts as it would without the option. `AetherEngine.detectedPictureArea`
    /// publishes the answer either way.
    ///
    /// The survey adds up to `pictureAreaDetectionBudgetSeconds` to the start. It runs only where a
    /// declared area could apply (an SDR VOD on the native route, no crop in the source), and not at all
    /// when `declaredPictureArea` is set, which always wins. A reload of the same source reuses the
    /// answer. A passage wider than the rest that falls between samples stays cropped for the session,
    /// so pass a known area instead when there is one. Default `false`.
    public var declaresDetectedPictureArea: Bool = false

    /// The most the `declaresDetectedPictureArea` survey may add to a load, in seconds. A survey that has
    /// no clear answer by then declares nothing. A Mac took all 35 samples of a local 1080p file in 0.4 to
    /// 0.5 s; a slow remote source fits fewer and gives up more often. Default 3.
    public var pictureAreaDetectionBudgetSeconds: Double = 3

    /// Treat the source as a live stream. `seek(to:)` becomes a no-op; `isLive` surface reflects this for host UIs. Set explicitly: auto-detection from `probe.durationSeconds == 0` is too noisy (VOD MKVs with broken duration headers). Default `false`.
    public var isLive: Bool

    /// Lean audio-only path (FFmpeg + AVSampleBufferAudioRenderer): skips video probe, display-criteria handshake, HLS/muxer/loopback stack. Also set automatically when the probe finds no video stream. Default `false`.
    public var audioOnly: Bool

    /// DVR rewind window in seconds; nil = live-only (seek is a no-op). Engine retains roughly this much past content disk-backed, bounded by the session disk budget (a quarter of the free space, at most 2 GiB), so a long window on a high-bitrate channel or a small volume holds less than it asks for. Suggested default: 1800. Ignored when `isLive == false`. Default nil.
    public var dvrWindowSeconds: Double?

    /// Opt in to strict software DVR storage bounds and runtime capacity leases.
    /// Nil preserves the default spool behavior.
    public var softwareDVRRetention: SoftwareDVRRetentionOptions? = nil

    /// Disk budget in bytes for the software live DVR ring. Nil keeps the default (a quarter of the free
    /// space, at most 2 GiB). An explicit value replaces the 2 GiB cap and is still clamped to a quarter of
    /// the free space the other sessions have not claimed, with the 64 MiB playback floor. For a window
    /// that has to hold hours of broadcast: 2 GiB is about 50 minutes of 5.7 Mbps MPEG-2. Ignored unless
    /// `isLive` and `dvrWindowSeconds` are set and the session routes to software.
    public var liveDVRByteBudget: Int? = nil

    /// LL-HLS blocking-reload (`#EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD`) override for live loopback sessions.
    /// nil (default) = auto: for a `LiveIngestSourceInfo` custom reader the engine derives eligibility from
    /// the OBSERVED upstream arrival cadence (off until sustained discipline is proven, permanently off once
    /// a burst is seen), so a relay/IPTV origin that advertises a normal TARGETDURATION but delivers segments
    /// in irregular batches no longer loops on `-15410`; for a plain-`url:` live source with no cadence signal
    /// (e.g. a Jellyfin real-time transcode) it stays on. `true`/`false` force it regardless of cadence. The
    /// TARGETDURATION floor still tracks observed cadence either way. Ignored for `nativeRemoteHLS` and VOD.
    /// Default nil (AetherEngine#167).
    public var liveBlockingReload: Bool? = nil

    /// Live-join latency profile for loopback live sessions (raw TS over HTTP, live ingest). `.fastZap`
    /// (the default) cuts at every keyframe past 0.5s: segments quantize to the source keyframe
    /// cadence, TARGETDURATION follows the real GOP length with 1.5x headroom over the longest GOP seen
    /// before the seal (a broadcast's GOPs are irregular and each segment is one whole GOP, AE#670), and
    /// the holdback shrinks with it: 1 s GOPs serve TARGETDURATION 2, a 6 s holdback. The first serve
    /// goes out once the window holds that holdback or two finalized segments, whichever comes first,
    /// so a shallow first window is normal. This bounds black-screen startup but may produce one early
    /// `-16832` or a short rebuffer. A smaller TARGETDURATION also
    /// tightens AVPlayer's unchanged-playlist patience and live-edge buffer, so an origin that stalls or
    /// bursts mid-stream is likelier to rebuffer. `.standard` cuts ~4s segments, so the served
    /// TARGETDURATION lands at >= 6 and the first manifest waits for the full `3 x TARGETDURATION`
    /// holdback (AE#189): >= 18 s, and 30 s on a 10 s GOP, which a strict-realtime origin can only fill in
    /// wall-clock time. Choose it for lean-back viewing where the join may take that long. Ignored for
    /// `nativeRemoteHLS` and VOD (AetherEngine#195/#208).
    public var liveJoinProfile: LiveJoinProfile = .fastZap

    /// HTTP VOD opening budgets. Applied to the initial playback reader and its reopens;
    /// live, sequential-only sources and disposable frame probes retain their own policies.
    public var sourceOpenPolicy: SourceOpenPolicy = .init()

    /// The longest one detour block fetch waits before the reader reconnects at its offset, for this load's
    /// readers only. nil keeps the engine's 4 s. It only shortens the wait; values below 0.05 s read as 0.05 s.
    /// For an origin that serves the blocks it already holds at once and anything else behind its one
    /// upstream connection (a local proxy). On a normal remote origin a cap under the time a 4 MB block
    /// takes (about 1 s) sends every block to the reconnect. The tail prefetch keeps 4 s.
    /// A non-finite value is stored as nil, since NaN would make two equal option sets compare unequal.
    public var detourBlockBudgetSeconds: TimeInterval? = nil {
        didSet { if let v = detourBlockBudgetSeconds, !v.isFinite { detourBlockBudgetSeconds = nil } }
    }

    /// How many bytes of the source's tail are fetched beside its head when it opens. nil (the default)
    /// keeps 64 KB; a value is clamped to 64 KB...4 MB (`AVIOReader.tailPrefetchRange`).
    ///
    /// A Matroska file keeps its index (the Cues) behind the media, and the native path reads it before
    /// it plans its segments. An index larger than the prefetch is one more round trip in series with the
    /// start. An entry is about 20 to 30 bytes per keyframe, so 512 KB covers a three-hour film with a
    /// keyframe every second. The cost is that many bytes on every open, whether or not the container
    /// keeps anything there. A read that lands in the range waits for the fetch no longer than it does
    /// today, then reconnects. Ignored for live and `sequentialOrigin`, which fetch no tail.
    public var sourceTailPrefetchBytes: Int? = nil

    /// Ask for only the first 4 MB of the source when a VOD load starts at a resume position. Default
    /// false, which asks for the first 32 MB as a start from zero does.
    ///
    /// A resumed start reads the header and then seeks away. Seeking cancels the head request, and a
    /// cancelled HTTP/1.1 body takes its connection with it, so the resume point pays a new handshake.
    /// A bounded request ends by itself and leaves its connection for the seek. It costs one more request
    /// when the open reads past 4 MB (a large `moov`, large attachments).
    /// Ignored without a start position, for live, and for `heldSourceConnection`.
    public var boundsResumedHeadFetch: Bool = false

    /// Extra wait after an eligible finalized window for `.fastZap` loopback live joins, in the hope of
    /// a deeper first window. Nil (default), zero, invalid or negative values serve as soon as the
    /// minimum media exists. A positive value waits up to that long and ends early once the next
    /// keyframe cannot arrive inside it (AE#936). Before 7.71 nil meant one observed segment duration
    /// clamped to 0.5...2 s; measured, that cost every raw MPEG-TS start 1 to 2 s and prevented no
    /// rebuffer, only a harmless `-16832` warning on a strict-realtime origin. This does not change
    /// TARGETDURATION, HOLD-BACK, or `.standard` joins. The minimum is two segments unless
    /// `liveStartupSingleSegmentMinimumSeconds` explicitly permits a sufficiently long first one.
    public var liveStartupGraceSeconds: Double? = nil

    /// Opt-in minimum media duration for starting a `.fastZap` loopback live session with one
    /// finalized segment. Nil retains the two-segment minimum. A finite, positive value allows a
    /// single segment at least that long to enter the same bounded-start grace; shorter segments
    /// still need a second segment. This avoids waiting for another full GOP on long-GOP sources.
    /// It does not change segment boundaries, TARGETDURATION, HOLD-BACK or `.standard` joins.
    /// A shallow initial playlist can rebuffer if the next segment arrives late. Hosts choose
    /// this latency/resilience tradeoff; invalid values preserve the two-segment minimum.
    public var liveStartupSingleSegmentMinimumSeconds: Double? = nil

    /// How far behind the live edge a live session plays, in seconds: the buffer a live viewer has
    /// against a link that is slower or less steady than the channel. nil (default) keeps each path's
    /// own distance (`liveJoinProfile` decides it on the loopback, the source's delivery unit on the
    /// software path, the origin's HOLD-BACK on `nativeRemoteHLS`). A value only ever moves the
    /// playhead FURTHER back, never closer than the path's own safe distance, and is clamped to
    /// `LiveEdgePolicy.maximumEdgeCushionSeconds` (45 s).
    ///
    /// Live media arrives in real time, so a cushion can only be bought by waiting: a join holds
    /// until that much media stands behind the newest (a live HLS origin that lists a backlog fills it
    /// at link speed, a raw MPEG-TS channel only at 1x after its connect burst), and the session then
    /// plays that far behind the broadcast for as long as it runs. On the loopback it raises the
    /// advertised `HOLD-BACK` and the first-serve gate with it (and floors `.fastZap`'s bounded start
    /// at it), and the live HLS ingest joins deep enough to cover it; on the software path it is the
    /// join lead and the cushion a rebuffer refills before resuming (a session without a DVR window
    /// keeps a packet ring that deep for it and still publishes no rewind window); on `nativeRemoteHLS` it is
    /// `AVPlayerItem.configuredTimeOffsetFromLive`, preserved across stalls and raised to the origin's
    /// `recommendedTimeOffsetFromLive` once its playlist is read. A session holding the
    /// cushion reads `isAtLiveEdge` (on the AVPlayer paths the published edge already sits a holdback
    /// back; the software path widens its tolerance by the cushion). It cannot help a link that is slower than the channel's bitrate,
    /// where a deeper buffer only delays the stall. Invalid or non-positive values mean nil. Ignored
    /// for VOD. Default nil.
    public var liveEdgeCushionSeconds: Double? = nil

    /// How many seconds of the live source the engine keeps so `startRecording(to:from:)` can start a
    /// recording behind the edge (AE#1257). 0 (the default) keeps nothing and costs nothing.
    ///
    /// The engine then writes every source packet a second time, into a ring of files in the temp
    /// directory, so the cost is disk writes at the channel's bitrate and about that many seconds of
    /// it on disk. The ring starts empty at the load, at every source reopen and at every timestamp
    /// seam (a program boundary, a PTS rollback), so a recording never spans a jump. Live sessions on
    /// `.loopback` and `.software` only.
    public var recordingLookbackSeconds: Double = 0

    /// Cut AVPlayer's stall-avoidance wait short at the live join, once it is holding on media it has
    /// already buffered. Live sessions on the AVPlayer-backed paths only. Default `true` (AE#440).
    ///
    /// A live join can present its first frame and then hold it still. AVPlayer decides for itself how
    /// much cushion it wants before letting the rate roll (`AVPlayerWaitingToMinimizeStallsReason`), and
    /// against a source delivered at 1x that cushion can only be bought in wall-clock time. Measured by a
    /// host on an Apple TV 4K over 11 consecutive tunes of a raw MPEG-TS channel: 1.5 to 2.8 s of
    /// bit-static picture on 9 of them, with the engine's clock advancing and `state` already `.playing`
    /// throughout. Nothing set on the item shortens it (`preferredForwardBufferDuration` measured inert),
    /// because the wait is a rate evaluation and not a buffer target.
    ///
    /// Set, the first such hold of a session is cut short with `playImmediately(atRate:)`, which starts on
    /// the media already buffered. It fires at most once per load, only while the item's buffer is
    /// non-empty (`AVPlayer.h`: over an empty buffer that call behaves as a stall instead, which is the
    /// shape that leaves rate parked at 0), and never for the `EvaluatingBufferingRate` reason, which is
    /// the brief monitoring period Apple documents as not worth showing a spinner for. Every later hold in
    /// the session keeps AVPlayer's own policy, so a mid-stream rebuffer is untouched.
    ///
    /// The trade is the one `.fastZap` already prices, from the other end: playback starts on a thinner
    /// cushion, so a source that hiccups right after the join rebuffers where it would otherwise have
    /// started later and played through.
    ///
    /// Default `true` since 6.55.0, on a device A/B rather than an argument. Two runs of ten channel
    /// changes on the reported stack: press-to-moving-picture fell from 6.4 / 6.5 / 7.2 s to
    /// 4.3 / 4.8 / 5.1 / 5.6 s, first PICTURE was unchanged at 3.4 to 3.9 s in both arms (so what it
    /// removes is exactly the frozen tail), and stalls and dropped frames stayed at zero in both. The
    /// buffer was sampled across every hold in the control arm and read non-empty with 3.7 to 4.9 s
    /// ahead throughout: on that stack the hold is always AVPlayer waiting on its own rate estimate,
    /// never starvation, which is why cutting it short cost nothing. Cold joins were identical in both
    /// arms, the guards keeping the lever out of the starved case as designed. Set `false` to keep
    /// AVPlayer's own policy for the join.
    public var liveJoinStartsImmediately: Bool = true

    /// Seconds of buffer at which the engine itself ends a mid-stream rebuffer of a live session on the
    /// AVPlayer paths (the native loopback and `nativeRemoteHLS`). Default nil: AVPlayer decides (AE#1168).
    ///
    /// Without it AVPlayer resumes on its own estimate of the delivery rate, which no API exposes, so
    /// `rebufferProgress` carries no target there. Set, the engine calls `playImmediately(atRate:)` once
    /// this much media stands contiguously ahead of the playhead, and publishes the value as
    /// `rebufferProgress.targetSeconds`. A progress bar then never fills without playback resuming.
    /// AVPlayer can still resume earlier by itself; the bar then ends short of full.
    ///
    /// The trade is the one `liveJoinStartsImmediately` makes for the join: a resume on a thinner
    /// cushion stalls again sooner on a link that is still slow. About 2 s matches the software path,
    /// which resumes at a 2 s audio lead. AVPlayer never buffers past its forward buffer (4 s on the
    /// loopback), so a target closer than 1 s to that is lowered to 1 s under it, and a target above the
    /// live cushion is never reached at all. Only after the session's first roll, never for
    /// the join, a seek or a pause. Ignored for VOD, and on the software path, whose resume rule is its
    /// own (`liveEdgeCushionSeconds` sets its cushion). Non-finite or non-positive values read as nil.
    public var liveRebufferResumeSeconds: Double? = nil

    /// Catch up to the playlist hold-back after a live-only loopback stall or outage.
    /// Turn off when the host manages its own rewind. A DVR window always keeps its position.
    public var rejoinsLiveEdgeAfterStall: Bool = true

    /// Join a live HLS ingest at the oldest segment its playlist lists instead of near the live edge.
    /// Default `false` (AE#1090).
    ///
    /// For "start from the beginning" on a recording that is still running: a DVR's playlist for an
    /// in-progress recording (Plex's `offset=0`, for one) lists every segment since the recording
    /// began and keeps growing. The session then plays as if it had been tuned in when the recording
    /// started: the first serve waits for the same few seconds an edge join does, the rest of the
    /// backlog is fetched at 1x as it is needed, and the rewind window grows from the start of the
    /// recording. It stays that far behind live for the whole session, since nothing past the playhead
    /// plus the join's few seconds has been fetched yet. A host that offers "jump to live" reloads
    /// without the flag.
    ///
    /// Applies to the live ingest path only: an `HLSLiveIngestReader` loaded as `.custom`, or a live
    /// HLS URL the engine routes onto its own ingest. `nativeRemoteHLS` keeps AVPlayer's edge join. An
    /// in-engine reopen after an ingest failure resumes at the first segment not yet delivered rather
    /// than at the edge. On a playlist that slides, the session runs about one window behind live, and
    /// should the window slide past what it still needs, it rejoins at the live edge with a
    /// discontinuity. Ignored for VOD.
    public var liveJoinsAtPlaylistStart: Bool = false

    /// Seconds of audio a software live session without a DVR window has ahead of its clock before it plays
    /// on from its first picture. Default `nil`: it plays at once.
    ///
    /// A source that delivers exactly in real time never adds to the lead it starts with, so a session that
    /// opens quickly keeps a lead of a few tenths of a second for as long as it plays, and a delivery that
    /// is late by that much pauses it until 2 s stand ahead. Set, the first picture stands still for the
    /// time the source needs to deliver the rest of this lead, once per load, and `rebufferProgress` reports
    /// it as any rebuffer. A source that opens with this much audio is not held. A later pause waits for this
    /// lead as well, and for 2 s when it comes within 30 s of the one before it (the start hold does not
    /// count). Values up to 0.15 s ask for no hold, and values over 2 s are read as 2 s. Ignored
    /// for VOD, with a DVR window and on the AVPlayer paths.
    public var liveStartAudioLeadSeconds: Double? = nil

    /// Whether `play()` may move a behind-live playhead by itself. Default `true`, which is the historical
    /// behaviour (AE#444).
    ///
    /// Resuming a live session that has fallen behind, the engine seeks: to the live edge when the source
    /// has no DVR window and the playhead is more than 45 s back (a live-only source retains seconds, and
    /// the position is simply gone), and to the bottom of `seekableLiveRange` plus a margin when a DVR
    /// window has slid past the playhead. Both are recoveries from a position that no longer exists.
    ///
    /// A host with live-pause semantics of its own has its own answer to the same question, and the
    /// implicit seek makes that answer unreachable: it runs inside `play()` and lands before the host can
    /// decide. Set `false` and `play()` moves nothing. The engine still publishes `behindLiveSeconds`,
    /// `seekableLiveRange` and `isAtLiveEdge`, and `seekToLiveEdge()` performs the same recovery on
    /// request, so the policy moves to the host rather than disappearing.
    ///
    /// The trade is that nothing then rescues a playhead the window has evicted: resuming there plays
    /// from wherever the source can still serve, so a host that turns this off owns the eviction case too.
    public var clampsLiveResumeToWindow: Bool = true

    /// AVPlayer item from the remote URL directly: no demuxer probe, no loopback. AVPlayer manages live
    /// edge / reconnect. Built for live (`isLive: true`, Jellyfin live `master.m3u8`); a remote HLS VOD
    /// URL lands here too, whatever this says, because the loopback path reroutes it (AE#154). Default
    /// `false`.
    ///
    /// On this route the clock is AVPlayer's item time, and that is not always the media time of the
    /// frame on screen (AE#616). An origin whose playlist places a segment at its slot while the segment
    /// starts at the keyframe before it (a Jellyfin transcode restarted by a seek) makes item time lead
    /// the picture by that gap. `clock.sourceTime` subtracts the gap while one of the renditions the
    /// engine injects for `LoadOptions.externalSubtitles` (#316) is selected and presenting; without one
    /// it is item time. `clock.currentTime` and `seek(to:)` stay on item time either way.
    public var nativeRemoteHLS: Bool

    /// Reroute a live `nativeRemoteHLS` session onto the loopback live-ingest path when AVPlayer reaches
    /// readyToPlay but never builds a video track for a master that advertises one. That signature means
    /// the master delivers HEVC in MPEG-TS segments, which AVFoundation's HLS demuxer does not support
    /// (the HLS Authoring Spec sanctions HEVC only in fMP4); the ingest path remuxes TS to fMP4 and plays
    /// the same stream. Live-only; finite HEVC-in-MPEG-TS VOD is classified before the native mount and
    /// uses the seekable #268 ingest instead. `httpHeaders` ride along onto the ingest fetches. Default
    /// `true` (AetherEngine#168).
    ///
    /// AE#293: the same verdict is also read off the source while the mount runs (the playlist plus the
    /// head of one segment), so the reroute no longer waits out the watchdog grace and a media playlist
    /// URL with no master to judge is covered as well. That read is gated on the master advertising a
    /// codec sanctioned in fMP4 only, so an H.264 channel never spends the requests; this flag disables
    /// it along with the watchdog.
    public var nativeRemoteHLSIngestFallback: Bool

    /// Play a finished HLS playlist of MPEG-TS segments through the engine instead of AVPlayer, also
    /// where AVPlayer could play it. The engine's own subtitles, audio handling and statistics then work
    /// as on a file, on the same picture and sound. HEVC, and DTS or TrueHD as the only audio, go that
    /// way without it.
    ///
    /// A master's highest variant plays, without its subtitle renditions. fMP4 and live playlists, one
    /// whose first segment is encrypted, one with separate audio or an `EXT-X-DISCONTINUITY`, and a load
    /// with `timelineOrigin` keep AVPlayer. Names the session, so a reload cannot change it.
    public var prefersHLSIngest: Bool = false

    /// With `prefersHLSIngest`: the timestamp, in seconds, the segments give the start of the film, where
    /// the host knows it. The engine then opens a resumed film at `startPosition` instead of reading the
    /// first segment first, which makes a media server start its ffmpeg twice.
    ///
    /// It is twice the `-max_delay` of the server's ffmpeg: 10 on Jellyfin, Emby and Plex (measured on
    /// Jellyfin 12, Emby 4.10 and Plex 1.43), 1.4 for a plain ffmpeg. A value off by more than one segment is ignored. One off
    /// by less moves the whole film against its clock by that much, so subtitles, chapters and the resume
    /// point with it. nil, the default, measures it on the first segment.
    public var hlsIngestTimestampOrigin: Double? = nil

    /// How long a `nativeRemoteHLS` session may sit with no readiness, no failure and no reroute before
    /// the engine ends it with `.noPlayableTrackWithinBudget` (#334). nil keeps the default of 45 s.
    ///
    /// Raise it for a source that is slow to produce its first segment, such as a server transcode: a
    /// Jellyfin 4K HDR conversion on a busy server can take most of a minute, and a host with its own
    /// start watchdog wants that one to fire, not the engine's. Values below 45 s are raised to 45 s,
    /// because the carriage probe needs that long to reroute a stream AVFoundation cannot play; values
    /// above an hour are capped at an hour. A session that becomes ready, fails or reroutes is never
    /// affected, only one where nothing happens at all. Default `nil` (AE#1123).
    public var nativeRemoteHLSReadinessBudgetSeconds: Double? = nil

    /// The item second this HLS stream's first segment shows, for a server that restarts a remux at a
    /// resume point and lists only what follows (Silo's `timeline_offset_seconds`). The engine presents
    /// the stream on the item's timeline: AVPlayer's time, `currentTime`, `sourceTime`, `duration`,
    /// seeks, `startPosition` and sidecar cue matching are all item seconds. It does that by serving every
    /// media playlist through the local relay with `#EXT-X-GAP` entries covering `0..<origin` in front.
    /// A seek before the origin is not performed; it is reported on `timelineGapSeek` for the host to
    /// reopen the stream there.
    ///
    /// Needs `nativeRemoteHLS`, the only route that can carry the gap: a load with an origin and without
    /// it throws `AetherEngineError.timelineOriginNeedsRemoteHLS`. nil, zero, negative and non-finite
    /// values mean no origin. A load-identity field. Default `nil`.
    public var timelineOrigin: Double? = nil

    /// `timelineOrigin` when it is one: finite and above zero.
    var effectiveTimelineOrigin: Double? {
        guard let origin = timelineOrigin, origin.isFinite, origin > 0 else { return nil }
        return origin
    }

    /// Emit raw ASS event lines (`ReadOrder,Layer,Style,...,Text` including override tags) instead of plain-text extraction. Opt-in for hosts that render ASS styling themselves; pair with `TrackInfo.assHeader`. Only affects ASS / SSA codecs, on embedded and sidecar tracks alike: libavcodec normalises SubRip, WebVTT and mov_text through `ff_ass_add_rect` as well, so those carry an ASS payload the engine could emit but never does, and a session that mixes an ASS track with a SubRip one needs no reload to cross between them (AE#587). Default `false` (AetherEngine#30).
    public var preserveASSMarkup: Bool

    /// Declare a mov_text track in the init moov so text subtitles survive PiP / AirPlay / external display via AVMediaSelection. Bitmap codecs (PGS / DVB / DVD) excluded automatically. Default `false` (#55).
    public var prepareNativeSubtitles: Bool = false

    /// Read the text of bitmap subtitle cues (PGS / DVB / DVD, embedded and sidecar) on the overlay path and publish it as `SubtitleImage.recognizedText`, so a host can draw picture subtitles in its own caption style (AE#1114). Runs on-device with Vision, one picture at a time on the engine's recognition thread, inside the window the overlay already decodes (no extra reads). Each cue is published first without text and republished once read; a host shows the picture until then. Covers the primary and the secondary channel, forced cues included. A tuning field: correctable through `reloadAtCurrentPosition(applying:)`. Default `false`.
    public var recognizesBitmapSubtitleText: Bool = false

    /// Start the native WebVTT subtitle readers eagerly at load (instead of lazily on `setNativeSubtitleSelected`), so the `/subs_N_M.vtt` segments are already populated when AVKit fetches them under a host-independent selection (e.g. an `EXT-X-MEDIA ... DEFAULT=YES` rendition that AVKit auto-selects). Equivalent to a fully-populated static VOD subtitle file. Only meaningful with `prepareNativeSubtitles`. Default `false` (Sodalite#32 probe).
    public var eagerNativeSubtitleReaders: Bool = false

    /// List every audio track of the source in the master's audio group, so a stock `AVPlayerViewController` offers all of them in its audio menu (AE#1049). Only the active track is muxed into the variant; the others are entries without a URI. When the viewer picks one, the engine switches to it through `selectAudioTrack(index:)`, which is a reload with a brief hold on the last frame. Off by default because a host with its own track picker gains nothing and the master changes shape. Applies to the loopback route only, and only where `selectAudioTrack` can switch (not live forward-only sources or a sequential origin). A tuning field: correctable through `reloadAtCurrentPosition(applying:)`.
    public var nativeAudioTrackMenu: Bool = false

    /// Serve an I-frame rendition (`EXT-X-I-FRAME-STREAM-INF`) next to the master, so a stock `AVPlayerViewController` shows its own scrub thumbnails and can scan on I-frames, with no host code (AE#682). One still per served segment: the source's own keyframe at full resolution for SDR, and for HDR10, HLG and Dolby Vision a tone-mapped SDR Motion JPEG 640 pixels wide, since AVKit shows no scrub thumbnail from a PQ or Dolby Vision keyframe. Costs a second reader on the source for the whole session, opened shortly after load because AVKit asks for the first keyframe before anyone scrubs. Silently absent, with one log line naming the reason, when the session cannot answer every listed keyframe: live, a source without a trustworthy keyframe index (MPEG-TS), `sequentialOrigin`, `heldSourceConnection`, an origin limited to one request, a disc source, a custom reader that cannot clone, or media-playlist routing. A host with its own transport bar wants `scrubThumbnail` instead. A tuning field: correctable through `reloadAtCurrentPosition(applying:)`. Default `false`.
    public var serveIFramePlaylist: Bool = false

    /// Pre-generate the sparse scrub-still ladder while the source is idle. Default `true`.
    /// Set to `false` when the host does not consume scrub previews to avoid this optional
    /// side reader. Independent of `serveIFramePlaylist`, on-demand snapshots and item-swap
    /// held pictures, including Dolby Vision compositor/reshaping. Correctable by reload.
    public var generatesBackgroundScrubPreviews: Bool = true

    /// Confirm E-AC-3 JOC (Dolby Atmos) on this session's audio tracks, so `audioTracks` carries an honest
    /// `TrackInfo.isAtmos` for a badge instead of the pre-decode guess. No container reliably declares JOC, so
    /// this runs the same bounded decode pass as `AetherEngine.probeDetectingAtmos` (see `AtmosDetectionOptions`
    /// for the caps) on a second handle to the source, once per E-AC-3 track, and republishes `audioTracks` as
    /// tracks confirm. It starts only after the session is up and runs at utility priority, so it never delays
    /// the first frame. Skipped for live sources, for forward-only custom readers, which cannot be re-read, and where a second request would cost the video path its link: an origin limited to one request (`maxConcurrentSourceRequests == 1`, or a limit the engine learned from 429/503/509 refusals, re-checked before every track), `sequentialOrigin` and `heldSourceConnection`. One `[AtmosConfirmation]` log line names the reason, or how far a stopped pass got.
    /// Default `false` (#214 follow-up).
    public var confirmAtmos: Bool = false

    /// Preferred subtitle languages (ISO 639-1/2) used ONLY to choose which native WebVTT rendition is marked DEFAULT=YES in the master, so a host-selected legible track renders (AVKit hides a non-default legible selection as mute-only). Read back as `nativeSubtitleDefaultOrdinal`. Unlike `preferredSubtitleLanguages` this does NOT auto-activate the host-overlay subtitle path, so it won't double up with the native render. Default empty (Sodalite#32).
    public var nativeSubtitlePreferredLanguages: [String] = []

    /// The origin fabricates range answers: any `Range: bytes=X-` gets a plausible-looking
    /// `206 Content-Range: bytes X-.../total`, but the body is positioned on a coarse internal
    /// chunk boundary rather than byte X (IPTV timeshift/catch-up archives are the motivating
    /// case; a device trace showed ~1.9 s of content lost at every 32 MB range rotation, heard
    /// as a once-a-minute audio desync). Headers cannot expose the lie, so this is a caller
    /// declaration. Undeclared, the bytes expose it: the first ranged reconnect that starts inside
    /// bytes the reader holds re-reads 4 KB of them, and a mismatch fails the session as
    /// `PlaybackErrorKind.sourceFabricatesRanges`, which asks for a load with this set (AE#958).
    /// Only byte 0 is addressable: the reader runs its forward-only
    /// streaming mode on one long-lived unranged GET - no bounded-range windowing, no
    /// suffix/tail probes, no detour fills, no byte-offset reconnects - and the demuxer's pb is
    /// non-seekable, so byte seeking is unavailable and a dropped connection surfaces as a read
    /// error (EOF would read as end-of-media) for the host to re-request. FFmpeg's tail-read
    /// duration estimate is skipped with the rest of the ranged reads; pair with
    /// `declaredDurationSeconds` on VOD or the load fails with `zeroDuration`. On a live load this
    /// changes nothing: the live reader opens the source once and reconnects as for any other. Default `false`.
    public var sequentialOrigin: Bool = false

    /// Most requests the reader may have open against this source's origin at once, across every
    /// path it fetches on (the pump's ranges, detour blocks, size probes, the tail prefetch and the
    /// subtitle side reader), AE#377.
    ///
    /// nil (default) means the engine counts but does not cap, and lowers the ceiling on its own if
    /// the origin answers 429/503/509. Set it when the provider states a limit: some CDNs meter
    /// concurrency per signed link and document it ("one connection for large downloads"), and
    /// being told beats being refused a few times first. `1` serialises everything and additionally
    /// switches off the speculative parallel paths, which exist only to overlap with the pump.
    ///
    /// Not a `URLSession` connection cap, deliberately. `httpMaximumConnectionsPerHost` bounds TCP
    /// connections per session, and over HTTP/2 every request of a session is multiplexed onto one
    /// of them, so such a cap bounds nothing while the origin still counts the requests. This
    /// counts requests. The engine logs the negotiated protocol once per origin, so a report can
    /// say which case an origin is.
    ///
    /// #450: it is also the ONLY ceiling now. The reader's long-lived transport pool used to allow
    /// two connections per host, process-wide across every reader and every playback surface, which
    /// made `nil` here ("count, do not cap") untrue from the third concurrent open-ended read on,
    /// and untrue in silence: a parked request has no callback, no error and no metrics. Several
    /// engines on one origin are bounded by this value and by what the origin refuses, nothing else.
    public var maxConcurrentSourceRequests: Int? = nil

    /// Ask the source ONCE and pull it, instead of ending the connection at the reader's window
    /// high water and asking again every 8 to 16 MB of drain (#377).
    ///
    /// Set it when the origin punishes repeated requests rather than concurrency. Some CDNs refuse
    /// new requests for minutes at a stretch while serving an already open connection at full
    /// rate; against one of those, a reader that asks per drain cycle will ask inside a refusal
    /// window on any long file, however large its ranges are (measured at the reporting origin:
    /// 32 MB ranges raised to 256 MB, eight times fewer requests, the refusals unchanged). Holding
    /// the connection is the only lever that removes the ask, which is why this exists as well as
    /// `maxConcurrentSourceRequests`: that one bounds how many requests are in flight, this one
    /// stops there being a second request at all.
    ///
    /// What it costs, and why it is opt in rather than the default:
    ///
    /// - **HTTP/1.1 only.** The framing is the engine's own over a demand-driven stream task, with
    ///   no ALPN negotiation, so an origin that serves only HTTP/2 is out of scope for it.
    /// - **The system proxy configuration is not in this read path.** A stream task connects to a
    ///   host and port; `URLRequest` proxy handling does not apply.
    /// - TLS is the OS's, through the same host trust decision as every other engine session, but
    ///   it has not been exercised against a self-signed origin.
    /// - A viewer who pauses ends the connection after five seconds, and resuming costs one
    ///   request at the frontier. A held flow that nobody reads is the process-wide Network
    ///   .framework starvation of #310, and a pause is where its worst episode came from.
    ///
    /// Applies to the playback reader. The subtitle and enrichment side readers keep the default
    /// transport: they park deliberately for minutes, which is the one shape a held connection
    /// must not take.
    ///
    /// AE#732: it also covers a finite HLS VOD that takes the AE#268 ingest (HEVC in MPEG-TS). Its
    /// playlist, key and segment requests then run over one persistent HTTP/1.1 connection per
    /// origin, reused across segment boundaries, one segment at a time instead of four in parallel,
    /// for origins that refuse h2 or a freshly opened connection but serve consecutive requests on
    /// one keep-alive connection. The connection is replaced only when the origin closes it, the
    /// origin changes, or a seek abandons a body mid-transfer; each open and close is logged with
    /// its protocol and request count. Other HLS routes keep their transport.
    ///
    /// Names the session rather than tuning it: the transport is chosen when the source is opened,
    /// so a reload cannot change it. Default false, which is every reader shipped so far.
    public var heldSourceConnection: Bool = false

    /// Let every reader of an HTTP(S) VOD source share the bytes the session has already fetched,
    /// so a byte range crosses the link once. With this on, the session keeps one in-memory store
    /// of source bytes in 4 MiB blocks. The playback reader, the subtitle forward prefetcher and
    /// its landing reader, the scrub restart and every reopen of the source read from it first and
    /// fetch only what it does not hold. When two readers want the same stretch, one fetches and the
    /// other follows its bytes; the playback reader never waits on a side reader and takes the
    /// stretch over instead. The store is bounded by `sourceByteStoreMemoryBytes`. It is created at
    /// load, kept across scrub restarts, reopens and reloads, and dropped by `stop()` and the next
    /// `load()`; a background teardown empties it. If the source's length or validators (a strong `ETag`,
    /// `Last-Modified`) change mid-session, the store empties and stays off for the session.
    ///
    /// With `heldSourceConnection` or `sequentialOrigin` the playback reader's one request writes into
    /// the store and the side readers read only from it, never sending a request of their own: they
    /// wait for bytes the playback reader will bring and read end of file where it will not.
    ///
    /// Ignored for live sources, custom readers and `nativeRemoteHLS`. Names the session rather than
    /// tuning it, so a reload cannot change it. Default false, which leaves every request exactly as
    /// before.
    public var sharesSourceBytes: Bool = false

    /// The memory the `sharesSourceBytes` store may hold, in bytes. nil uses the platform budget:
    /// 64 MiB on iOS, tvOS and visionOS and 256 MiB on macOS. Values below one 4 MiB block are
    /// raised to one block. No effect without `sharesSourceBytes`. Default nil.
    public var sourceByteStoreMemoryBytes: Int? = nil

    /// Trusted media duration in seconds, overriding the container/estimate-derived value (same
    /// trust family as the disc MPLS/IFO override, AE#105). Required alongside
    /// `sequentialOrigin` for VOD sources: with the tail read gone the demuxer resolves no
    /// duration, and the caller usually knows the real one (an IPTV catch-up request names its
    /// window length outright). nil keeps the demuxer's own value. Default nil.
    public var declaredDurationSeconds: Double? = nil

    /// Caller-bounded demux probe budget in bytes, mapped to `AVFormatContext.probesize` for the main playback open. nil keeps the engine default (50 MB). A smaller value speeds `find_stream_info` on slow remote sources whose sparse streams (PGS, mjpeg cover art) would otherwise read to the full budget. An over-tight budget fails OPEN only while some stream resolves inside it: `find_stream_info` then returns success with a logged warning, and the session loads with late-resolving tracks silently missing. When NO stream resolves inside the budget it returns an error (`-1`, rendered "Operation not permitted") and the load throws. `[Demuxer] open timings` prints the connect / open_input / find_stream_info split of every open, which is the measurement to take before and after tightening it (AE#678). The value is written to the context verbatim (FFmpeg's AVOption floor of 32 is bypassed), so validate track presence after load if you set this aggressively. The routing `probe(url:)` API and still extraction keep the full budget; the embedded subtitle side-demuxer caps its own probe (it only needs codec ids, not resolved sparse tracks) and tightens to this value when it is smaller (#76). Default nil (#68).
    public var probesize: Int64?

    /// Caller-bounded demux probe budget in microseconds, mapped to `AVFormatContext.max_analyze_duration` for the main playback open. nil keeps the engine default (60 s). Pass a positive value to set an explicit cap; do NOT pass `0` expecting "no cap": FFmpeg maps `0` to a container-dependent heuristic (~5-7 s for MPEG-TS, longer elsewhere) that is SHORTER than the engine's 60 s default. Same scope and fail-open trade-off as `probesize`. Default nil (#68).
    public var maxAnalyzeDuration: Int64?

    /// Never read a Matroska source's attached files (AE#956). Matroska carries the fonts of its ASS
    /// subtitles as attachments, tens of megabytes on anime releases. By default the engine reads them
    /// after the first frame on a second reader (AE#1129); with this on it does not read them at all:
    /// `fontAttachments` stays empty and a Matroska cover image is not reported in `metadata`. Tracks,
    /// their indices and every packet are unchanged. For a host that renders text subtitles itself or
    /// does without the embedded fonts. Other containers are unaffected. Default false.
    public var skipsContainerAttachments: Bool = false

    /// Read a Matroska source's attached files while it opens, before the first frame, as the engine
    /// did before AE#1129. By default the session's open passes over them and a second reader fetches
    /// them once the first frame is up, so `fontAttachments` and a Matroska cover in `metadata` arrive
    /// a moment after `load()` returns (observe `$fontAttachments` / `$metadata`). Turn this on for a
    /// host that reads `fontAttachments` once at load and cannot wait for it. The engine also reads
    /// them at open on its own where a second reader is not possible: live sources, a custom reader
    /// that cannot hand out an independent cursor, `sequentialOrigin`, `heldSourceConnection`, and an
    /// origin limited to one request at a time. Ignored when `skipsContainerAttachments` is on.
    /// Default false.
    public var readsContainerAttachmentsAtOpen: Bool = false

    /// Start the deferred read of a Matroska source's attached files as soon as the first frame is up.
    /// By default the second reader also waits until playback holds 15 s ahead
    /// (`deferredAttachmentBufferSeconds`), and gives up waiting after 10 s. That keeps the read's bytes
    /// away from the thinnest part of the startup. On a fast link the buffer gets there within a second
    /// or so, but on a link near the stream's bitrate the fonts arrive up to 10 s after the first frame,
    /// and every sign in those seconds is drawn in a fallback font and then redrawn. With this on, the
    /// read starts right after the first frame and shares the link with the start of playback. The
    /// first frame is not delayed, because the session's own open still passes over the attachments.
    /// No effect where the engine reads at open (`readsContainerAttachmentsAtOpen` and the cases listed
    /// there) or not at all (`skipsContainerAttachments`). Default false.
    public var readsContainerAttachmentsAtFirstFrame: Bool = false

    /// Ordered audio-language preference (ISO 639-1 / 639-2 codes or English names, e.g. `["en", "de"]`). When non-empty and no explicit `audioSourceStreamIndex` is passed to `load`, the engine resolves the first-frame audio track from its single internal probe: the first track whose language matches an entry (preferences scanned in order, case-insensitive, ISO 639-1/2 B+T and English-name synonyms), falling back to the container default when none match. Within a language the programme mix beats commentary and audio description, and under `audioBridgeMode == .lossless` a lossless track beats a lossy one with no more channels than it (AE#1303). This lets a host honor a saved language preference on the first frame from one open, instead of probing separately or reloading via `selectAudioTrack` after load (#72). An explicit `audioSourceStreamIndex` still wins. Default empty.
    public var preferredAudioLanguages: [String]

    /// Ordered subtitle-language preference (ISO 639-1 / 639-2 codes or English names, e.g. `["en", "de"]`).
    /// When non-empty, at the end of a successful load the engine activates the best subtitle track whose
    /// language matches a preference (preferences scanned in order, case-insensitive, ISO 639-1/2 B+T and
    /// English-name synonyms; within the matched preference, full subtitles rank over SDH / forced /
    /// commentary and text over bitmap, from container dispositions); no match leaves subtitles OFF (the
    /// default). This drives the host-overlay
    /// path (`subtitleCues`, equivalent to a `selectSubtitleTrack` call) and publishes the resolved track
    /// via `activeSubtitleTrackIndex`. Where `preferredAudioLanguages` saves a real cost (its track is muxed
    /// into the loopback HLS at the first frame, so a late pick forces a pre-probe or reload), this is pure
    /// convenience: subtitles are activated post-load by a side demuxer at no reload or pre-probe cost, so it
    /// only spares a host from language-matching `subtitleTracks` itself. A later host `selectSubtitleTrack`
    /// / `clearSubtitle` overrides
    /// it. Independent of `prepareNativeSubtitles`, whose default selection stays host-driven via
    /// `setNativeSubtitleSelected`. Default empty (#73).
    public var preferredSubtitleLanguages: [String]

    /// External subtitle files to register at load (AetherEngine#88). Each appears in
    /// `subtitleTracks` (id = `externalSubtitleTrackIDBase` + array index, `isExternal == true`),
    /// participates in `preferredSubtitleLanguages` ranking, and, with `prepareNativeSubtitles`,
    /// joins the native WebVTT rendition (PiP). Tracks added later via `addExternalSubtitleTrack`
    /// are overlay-only until the next load. Default empty.
    public var externalSubtitles: [ExternalSubtitleTrack]

    /// The subtitle track to activate at the end of a successful load, named by `TrackInfo.id`: the
    /// container's stream index for an embedded track, or `externalSubtitleTrackIDBase` plus the
    /// array index for an entry of `externalSubtitles`. For a host that already knows which track it
    /// wants (a server's default subtitle index, a saved per-title choice) and so has no language to
    /// rank by. It wins over `preferredSubtitleLanguages`. An id that names no subtitle track falls
    /// through to the language preference, so a stale id never fails the load. A later host
    /// `selectSubtitleTrack` / `clearSubtitle` overrides it, as it does the language preference.
    /// Stream indices belong to one title, so a disc `selectTitle` drops the id for the reload and the
    /// language preference decides on the new title; a same-content reload (audio switch, reroute)
    /// keeps it. A track added later with `addExternalSubtitleTrack` whose id matches activates too,
    /// while nothing is active and the host has made no choice.
    /// nil (the default) leaves the choice to `preferredSubtitleLanguages`, else subtitles stay off.
    public var initialSubtitleTrackID: Int? = nil

    /// Forward-buffer window of the loopback HLS session, in segments (one segment ~ 4 s): how far the
    /// producer may race ahead of the playhead AND how many forward segments the on-disk cache keeps
    /// resident (the two are coupled by construction, see `SegmentCache`). Larger values buffer more of
    /// the source up front (network-dropout robustness) at the cost of disk (segments are disk-backed,
    /// mmap reads) and ahead-of-time demux work: 4K HEVC runs ~ 10 MB per segment, so 150 segments can
    /// occupy ~ 1.5 GB on disk. The engine clamps to 4...2700 (below 4 AVPlayer's own ~ 5-7-segment
    /// prefetch would starve, see `LiveWindowSizing.minSafeSegments`; 2700 ~ 3 h is a sanity bound that
    /// covers a whole feature film, so a host's "buffer without limit" option can pass `Int.max`).
    /// Beyond the historical 150 the real bound is bytes, not segments: the prefetch runs until it
    /// fills the session retention budget (a quarter of the tmp volume's free space, see
    /// `HLSVideoEngine.sessionRetentionBudgetBytes`) and then tracks the playhead, so a large window
    /// buffers as much of the source as safely fits rather than a fixed count (#207). nil keeps the
    /// historical default of 10 (~ 40 s). Ignored for `nativeRemoteHLS`, where AVPlayer talks to the
    /// remote server directly.
    public var forwardBufferSegments: Int?

    /// How long the native loopback cuts a VOD segment, in seconds. nil (the default) keeps 4 s; a value
    /// is clamped to 1...4 (`VODSegmentCut`).
    ///
    /// A start and a seek outside the buffer wait for whole segments, so on a high-bitrate source a
    /// shorter cut is a shorter wait. It costs more segments and more loopback requests. A segment is
    /// still never shorter than the source's keyframe interval, so a source cut on a longer GOP gains
    /// nothing. Only a plan cut on the container's own keyframe index follows it: live, a source without
    /// a usable index (the 4 s grid), an HLS or DASH source (its own boundaries) and a video transcode
    /// keep their cut. The default `forwardBufferSegments` window grows with the shorter cut, so it
    /// covers the same seconds; a count the host sets stays the count it set.
    /// Ignored for `nativeRemoteHLS` and on the software path.
    /// A non-finite value is stored as nil, since NaN would make two equal option sets compare unequal.
    public var vodSegmentDuration: Double? = nil {
        didSet { if let v = vodSegmentDuration, !v.isFinite { vodSegmentDuration = nil } }
    }

    /// Start a native VOD session, and continue after a seek, as soon as the buffer ahead is deep enough
    /// and has filled faster than it plays, instead of waiting out AVPlayer's own estimate. Default
    /// false.
    ///
    /// AVPlayer shows the first frame and then holds it until it trusts the link. This ends that hold
    /// once 1.5 s is buffered and the landing has filled at 1.5 times the playing rate or faster
    /// (`VODPromptStart`). A source that cannot keep that rate is left to AVPlayer, and so is a stall
    /// later in playback. It never starts a session that is paused. The cost: a source that delivers
    /// fast and then collapses within the first seconds stalls where it would have started later.
    /// Loopback VOD only: ignored for live (`liveJoinStartsImmediately` is its counterpart),
    /// `nativeRemoteHLS` and the software path.
    public var vodStartsPromptly: Bool = false

    /// Start a native VOD resume at the keyframe that opens its segment, when that keyframe is at most
    /// this many seconds before the resume position. nil, the default, resumes at the exact position.
    ///
    /// An exact resume shows nothing until AVPlayer has fetched and decoded every frame from that
    /// keyframe up to the position, which on a long GOP is tens of megabytes before the first frame.
    /// Starting on the keyframe shows it at once. The cost is replaying up to this many seconds.
    /// Only a plan cut on the container's own keyframe index snaps; the uniform grid, live,
    /// `nativeRemoteHLS`, video transcodes, a sequential origin and the software path keep the exact
    /// position. Seeks and the engine's own rebuilds are never snapped. A non-finite value is nil,
    /// since NaN would make two equal option sets compare unequal.
    public var resumeSnapBackSeconds: Double? = nil {
        didSet { if let v = resumeSnapBackSeconds, !v.isFinite { resumeSnapBackSeconds = nil } }
    }

    /// Optional temporary session-cache budget. Nil retains automatic sizing; zero keeps only the working window.
    public var sessionCacheByteBudget: Int? = nil
    /// Opt-in hard total for resident AND in-flight fMP4 bytes. Unlike retention, this is not raised to the old hard window.
    public var sessionCacheHardLimitBytes: Int? = nil
    /// Free volume headroom preserved before every admitted disk write.
    public var sessionCacheFreeReserveBytes: Int = 0
    /// Compressed-packet storage for seekable software VOD; automatic retains platform defaults.
    public var softwarePacketCacheStorage: SoftwarePacketCacheStorage = .automatic

    /// Keep this session's segment cache after `stop()` and reuse it when the same source loads again
    /// (AE#1095). Built for the viewer who leaves to a detail page and presses Resume: the reopen
    /// serves what the last session already fetched from disk and fetches only what is missing.
    ///
    /// One stopped session is kept per process, as long as the process lives, in the same disk budget
    /// it had while playing. It is reused only when the next `load()` names the exact same URL with
    /// options that are equal apart from `sourceDiagnosticsContext`, `progressiveSegmentDelivery` and `autoplay`, the engine derives the same
    /// output (display, audio stream, Dolby Vision handling) and the source yields the same segment
    /// plan. Any other load deletes it, so does the end of the process, and so does a crash or kill
    /// after the next session's stale sweep (one hour). `AetherEngine.discardRetainedSessionCache()`
    /// deletes it on demand.
    ///
    /// Only the host's own `stop()` keeps a session: an internal reload, a reroute, an audio switch,
    /// a failed session and the next `load()` while playing all delete the cache as before. Native
    /// loopback VOD over a URL only; ignored for live, custom IO, `sequentialOrigin`,
    /// `nativeRemoteHLS` and the software path. Default false, which changes nothing.
    public var retainsSessionCacheAfterStop: Bool = false

    /// The options a parked session is matched on: everything but the diagnostics label, which every
    /// load carries a fresh one of, the fragment cadence (`progressiveSegmentDelivery`), which
    /// changes how a segment reaches AVPlayer but not which bytes it holds, and `autoplay`, which only
    /// says whether the mount ends playing or paused. A host that restores paused after the
    /// background and resumes with a playing start would otherwise never reuse its own segments
    /// (AE#1143 retest).
    var normalizedForSessionParking: LoadOptions {
        var copy = self
        copy.sourceDiagnosticsContext = nil
        copy.progressiveSegmentDelivery = true
        copy.autoplay = true
        // None of these changes a byte of a segment. `vodSegmentDuration` does, and stays in the key.
        // So does `embeddedClosedCaptionPreference`: the parked captions hold only the formats it read.
        copy.vodStartsPromptly = false
        copy.resumeSnapBackSeconds = nil
        copy.sourceTailPrefetchBytes = nil
        copy.boundsResumedHeadFetch = false
        copy.sharesSourceBytes = false
        copy.sourceByteStoreMemoryBytes = nil
        return copy
    }

    /// Serve each VOD loopback segment while it is being written instead of after its cut. The
    /// muxer flushes a fragment about every half second and the loopback server sends each one as
    /// it lands, so AVPlayer can show and start on the first fragments of a segment rather than
    /// waiting for all of it. On a fast or local source a segment is cut long before AVPlayer asks
    /// for it and nothing changes; on a slow link it is the difference between waiting for a whole
    /// segment (seconds of a long GOP at the link's rate) and waiting for its first fragment.
    /// Default true since AE#1129: a source whose first keyframe interval is 10.7 s made every start
    /// wait for that whole first segment. At 25 Mbit/s playback began after 5.8 s, and after 2.8 s
    /// with this on.
    /// Set false to serve each segment only once it is cut. VOD only: live keeps its own window and
    /// blocking-reload contracts. Ignored for `nativeRemoteHLS` and on the software path, which
    /// serve no loopback segments.
    public var progressiveSegmentDelivery: Bool = true

    /// Autostart at load completion. Default `true`: every load path ends in `host.play()` and a
    /// `.playing` state (current behavior, byte-identical). Set `false` to mount PAUSED: a host that
    /// holds a pause at mount (synchronized-start lobby that loads several devices and starts them on
    /// a signal, or a hold-at-mount / resume prompt) no longer eats an engine-initiated resume it has
    /// to claw back. With `false` the load skips the terminal `host.play()` (and, on the native VOD
    /// path, the SDR->HDR cold-start readiness gate, which is an autostart-path recovery), leaves
    /// `playIntent` false, and settles `.loading -> .paused` via the existing `host.$isReady`
    /// waypoint; the host resumes later with `play()`. Same declared-vs-real family as #122/#123 (#124).
    public var autoplay: Bool = true

    /// AE#464: audio presentation offset for this session, in seconds. Positive presents audio
    /// LATER relative to video, negative earlier. Default 0.
    ///
    /// A lip-sync correction belongs to the viewer's chain, not to the file, so this is the value a
    /// host sets once per setup and the engine honours for the session (and across the rebuilds a
    /// session makes on its own). Applied on `.loopback` and `.software`; on `.remoteBypass` and
    /// audio-only sessions the engine does not hold the timestamps and says so rather than pretending.
    /// Clamped to `AudioDelayPolicy.maxAbsSeconds`. Correct it mid-session with
    /// `AetherEngine.setAudioDelay(_:)`, which is the same value seen from the other end.
    public var audioDelaySeconds: Double = 0

    /// AE#923: shape the session's audio before it reaches the output (a channel cap, a dialogue
    /// lift, night-mode compression). The default shapes nothing and leaves every route as it was.
    /// Active shaping needs PCM, so a stream-copied track is bridged while it is on and the session
    /// trades Atmos and bitstream passthrough for it; `AetherEngine.audioShapingState` says whether
    /// it is carried. Change it mid-session with `AetherEngine.setAudioShaping(_:)`.
    public var audioShaping: AudioShaping = AudioShaping()

    /// Sodalite#242: a loudness correction for an `audioOnly` session, in dB (clamped to
    /// `NormalizationGainReport.gainRange`); nil (default) is none. Meant for a track's ReplayGain or
    /// a server's measured normalization gain. Unlike `volume` it can lift: the engine applies it
    /// with a -1 dBFS limiter behind it, inside the AVPlayer item through an audio tap on the native
    /// audio host and in the decoder on the FFmpeg one, so the track stays on its host.
    /// `AetherEngine.normalizationGainReport` says what was applied. Video sessions ignore it.
    /// Change it mid-track with `AetherEngine.setNormalizationGain(_:)`.
    public var normalizationGainDB: Double? = nil

    /// Teletext caption page for `dvb_teletext` subtitle decode. nil (default) = libzvbi auto-detect
    /// (`txt_page=subtitle`); an explicit page (e.g. 801 for AU) targets channels whose caption page
    /// libzvbi does not flag as a subtitle page. Only affects teletext streams (#107).
    public var teletextPage: Int? = nil

    /// Which closed-caption format to read from captions embedded in the video: CEA-608, CEA-708 with
    /// 608 as fallback, or both as separate tracks. See `EmbeddedClosedCaptionPreference`. Default
    /// `.prefer708` (`EmbeddedClosedCaptionPreference.engineDefault`). A caption track of its own in
    /// the container (QuickTime `c608`) carries 608 only and is not affected.
    public var embeddedClosedCaptionPreference: EmbeddedClosedCaptionPreference = .engineDefault

    /// Deinterlacer for the software-decode path: `.auto` (default) tries the Metal/VideoToolbox
    /// hardware graph and falls back to software bwdif; `.software` forces the CPU path. See
    /// `DeinterlaceMode`.
    public var deinterlaceMode: DeinterlaceMode = .auto

    /// Cadence of the hardware deinterlacer: `.field` (default) doubles output to field rate
    /// (50/60 fps), `.frame` keeps frame rate. Ignored by the software fallback (always frame
    /// rate). See `DeinterlaceFieldRate`.
    public var deinterlaceFieldRate: DeinterlaceFieldRate = .field

    /// AE#1230, opt-in: the hardware deinterlacer is `bwdecomb_videotoolbox` instead of
    /// `bwdif_videotoolbox`. It is bwdif plus a per-block check that weaves a block's two fields
    /// back together where they come from one picture (30p shows and progressive series sent as
    /// 1080i or 480i, film with offset field pairs), so those keep their full vertical detail in
    /// motion. True interlace gets bwdif's output. The output rate does not change.
    ///
    /// Off (default) changes nothing. On, it applies wherever `bwdif_videotoolbox` runs except under
    /// inverse telecine, which keeps `bwdif_videotoolbox`, and only on an Apple7 (A14 and later) or Mac2
    /// GPU. Without the filter in the linked FFmpeg build, on an older GPU, or when it fails to build
    /// or errors, the session runs `bwdif_videotoolbox` as before.
    /// It takes about twice `bwdif_videotoolbox`'s wall time per 1080i frame on an M1 Max and has
    /// not been timed on an Apple TV yet. `VideoDeinterlace.filter` names the filter that runs.
    public var deinterlaceDecomb: Bool = false

    /// Inverse telecine for hard-telecined film on the software path (#853): `.auto` (default)
    /// decides from a load-time sample, `.off` always deinterlaces, `.force` always matches fields.
    /// While it runs the output is 23.976 fps whatever `deinterlaceFieldRate` says. See
    /// `InverseTelecineMode`.
    public var inverseTelecine: InverseTelecineMode = .auto

    /// H.264 and HEVC that play on the software path decode through libavcodec's VideoToolbox hwaccel
    /// instead of on the CPU. libavcodec keeps parsing the stream, so A53 captions, timestamps and the
    /// deinterlacer work as before; a stream VideoToolbox refuses is decoded in software. Default false.
    /// A session that only the upscaler, the picture processing or the 8-bit PQ rule on tvOS moved to
    /// the software path decodes through VideoToolbox without it (Sodalite#276).
    public var softwarePathHardwareDecode: Bool = false

    /// AE#461: which decode path this session runs on when the host needs to overrule the engine's
    /// own routing. `.automatic` (default) leaves the routing alone. `.software` serves the source
    /// through `SoftwarePlaybackHost` (libavcodec / dav1d) whatever the routing concluded, scoped to
    /// this session, and without costing the source anything: seeks, the mid-session audio switch and
    /// the title switch all still work, unlike the forward-only reader that was previously the only
    /// way onto that host.
    ///
    /// The lever exists because `VTCapabilityProbe.canHardwareDecode` FAILS OPEN by design (four
    /// classes it cannot classify keep the native path), which is the right default and occasionally
    /// wrong: if VideoToolbox then cannot build a decoder for what arrives, the item reaches
    /// `readyToPlay` and renders nothing. In-band parameter sets (`hev1` / `avc1` with an empty
    /// config record) are the class where the deciding evidence genuinely is not present at load
    /// time, and a stream whose parameter sets turn undecodable mid-play has no other in-place
    /// answer. Pair with `reloadAtCurrentPosition(applying:)` (#460) to correct a running session.
    ///
    /// One-way on purpose: there is no `.native`. Every route the engine sends to software it sends
    /// there because the native path cannot serve it (AV1 without hardware decode, VP9, a
    /// forward-only source, MVC carriage), so forcing native past those buys a black screen.
    ///
    /// `.software` does not suspend the guards downstream of the routing decision, and must not: a
    /// Dolby Vision Profile 5 VideoToolbox cannot open there (or Profile 20, 3D) still fails the load
    /// with `dolbyVisionUnplayableOnSoftwarePath` rather than decoding as YCbCr and rendering
    /// green/purple, and a demuxed-audio live source still fails rather than playing silent.
    /// `nativeRemoteHLS` is a different route entirely (AVPlayer plays the remote playlist, nothing
    /// is demuxed), so this has nothing to act on there and the engine says so in the log. The one
    /// exception is an unencrypted MPEG-TS playlist: a finite one (AE#990) or a growing
    /// `#EXT-X-PLAYLIST-TYPE:EVENT` one, a recording still being written (AE#1249), moves onto the
    /// engine's TS ingest and decodes in software. A growing recording loads with `isLive: false`; its
    /// `duration` grows until the playlist carries `EXT-X-ENDLIST`, and a seek reaches what is recorded.
    ///
    /// On an `audioOnly` session `.software` sends a codec AVPlayer could play to the FFmpeg host
    /// (`AudioPlaybackHost`) instead of `AudioAVPlayerHost`.
    public var preferredDecodePath: DecodePath = .automatic

    /// iOS: let a source an AirPlay video receiver cannot be handed as it is reach the receiver as a
    /// transcode. Default `false`.
    ///
    /// The software host draws on this device, so a wireless receiver gets its sound alone
    /// (`airPlayPictureStaysLocal`). With this on, while a wireless AirPlay output holds the route and
    /// the host reports that it shows video (`setAirPlayReceiverShowsVideo(_:)`), such a source loads
    /// on the native route instead: its video is decoded here, encoded by the hardware encoder (HEVC,
    /// Main10 for a 10-bit or HDR source, H.264 for an SDR source the receiver refused as HEVC) and
    /// served to AVPlayer like any native session, so the receiver shows it. That covers what the
    /// routing sends to the software host for its codec (VP9, AV1 without a hardware decoder, MPEG-2,
    /// VC-1, MPEG-4 Part 2 and the rest), interlaced H.264, which is deinterlaced here instead of
    /// handed over combed (it replaces the AE#1070 route for a load with this on), and AV1 this device
    /// decodes in hardware, because an Apple TV does not (AE#1144) and nothing reports what another
    /// receiver decodes. Audio, subtitles, seeks and track switches are the native route's.
    ///
    /// Not taken for a live source, a forward-only source, a `preferredDecodePath = .software` load,
    /// the dual-layer, upscale and picture-processing routes, a Dolby Vision source without a base
    /// layer, or a device without a hardware encoder for the format; those keep today's behaviour and
    /// the log names the reason. `videoTranscode` says when the route is in use.
    ///
    /// The session follows the receiver the way AE#1070's does: a URL source reloads at its position
    /// when a video receiver takes or leaves the route, a custom source raises `airPlayRouteAwaitsLoad`
    /// for the host to load it again. A tuning field: `reloadAtCurrentPosition(applying:)` carries it.
    public var transcodesVideoForAirPlayReceiver: Bool = false

    /// Whether a native session AVPlayer refuses on its merits may be rebuilt on the software path
    /// (AE#561). Default `true`.
    ///
    /// When AVPlayer fails the item with a verdict on the MEDIA (`CoreMediaErrorDomain`), every native
    /// recovery answers the same bytes again, so the engine spends one rebuild per session on
    /// `SoftwarePlaybackHost`, whose libavcodec skips the frame Apple's parser refused. `false`
    /// declines that rung: the failure surfaces as `.error` with `PlaybackErrorKind.nativeItemFailed`,
    /// the way it did before 7.9.0, for a host that re-plans a failing title with a ladder of its own
    /// (AE#629). Either way `softwarePathEscalations` says when the rung is taken.
    ///
    /// A tuning field: correctable on a playing session through `reloadAtCurrentPosition(applying:)`.
    public var escalatesToSoftwarePath: Bool = true

    /// Sodalite#175: `.secondary` for an engine running beside the one that owns the panel. Default `.primary`.
    public var sharedOutputRole: SharedOutputRole

    /// ENGINE-INTERNAL: marks this load as a live REJOIN (`reloadAtCurrentPosition`). Not settable from the public initializer. When true, the native load path skips its explicit initial seek so AVPlayer picks edge-minus-holdback (see `LiveReloadPolicy`); without it the reloaded item can wedge in `waitingToPlay` against Jellyfin's re-served backlog. Meaningful only when `isLive` is true.
    var isLiveRejoin: Bool = false

    /// ENGINE-INTERNAL (#170): subtitle session state a session-preserving reload
    /// (`reloadAtCurrentPosition`) carries into this load. Not settable from the public
    /// initializer. When present, the #88 registration point seeds the previous session's
    /// external registry id-exactly instead of re-registering `externalSubtitles`, and the
    /// host's subtitle authority flag carries over. Consumed by the load; never persisted.
    var subtitleSessionCarryover: SubtitleSessionCarryover? = nil

    /// ENGINE-INTERNAL: the engine read this URL's body and found an HLS playlist (the AE#154 / AE#246
    /// reroute), which is why the session runs on the `nativeRemoteHLS` bypass. Not settable from the
    /// public initializer. The bypass then declares the HLS MIME type on the asset, because AVFoundation
    /// types a URL by its path extension and `Content-Type` and never by its body. Rides `loadedOptions`,
    /// so every rebuild of a rerouted session keeps the declaration.
    var hlsPlaylistProvenByBody: Bool = false

    /// ENGINE-INTERNAL: the inverse telecine decision (#853) of the session a session-preserving reload
    /// (`reloadAtCurrentPosition`) rebuilds. Not settable from the public initializer. When present the
    /// load takes it instead of sampling again, so a rebuild never pays the sample twice and never moves
    /// the display rate the first load chose. Consumed by the load; never persisted.
    var inverseTelecineCarryover: Bool? = nil

    public init(
        omitCriteriaColorExtensions: Bool = false,
        suppressDisplayCriteria: Bool = false,
        displayCriteriaOwner: DisplayCriteriaOwner = .engine,
        httpHeaders: [String: String] = [:],
        decryption: ClearKeyDecryption? = nil,
        keepDvh1TagWithoutDV: Bool = false,
        forceDolbyVisionOnNonDVDisplay: Bool = false,
        preferHDR10PlusOverForcedDolbyVision: Bool = false,
        dolbyVisionHandling: DolbyVisionHandling = .automatic,
        hdr10PlusHandling: HDR10PlusHandling = .keep,
        untaggedVideoColor: UntaggedVideoColor = .standard,
        preferDualLayerDolbyVision: Bool = false,
        dualLayerRoute: DualLayerRoute = .softwareHost,
        foldsDolbyVisionFEL: Bool = true,
        upscalesLowResolutionVideo: Bool = false,
        upscaleScaler: UpscaleScaler = .automatic,
        upscalesFullHDVideo: Bool = false,
        ewaLanczos: EWALanczosSettings? = nil,
        upscaleYieldsToAtmos: Bool = false,
        lineArt: LineArtSettings = LineArtSettings(),
        videoProcessing: VideoProcessingOptions? = nil,
        convertsHDR10PlusToDolbyVision: Bool = false,
        matchContentEnabled: Bool = true,
        panelIsInHDRMode: Bool = false,
        attemptsHDRMasterOnUnprovenPanel: Bool = true,
        panelPresentsDolbyVision: Bool = false,
        audioBridgeMode: AudioBridgeMode = .surroundCompat,
        objectAudioRendering: ObjectAudioRendering = .off,
        rendersDTSXObjectAudio: Bool = true,
        stereoPresentation: StereoPresentation = .automatic,
        declaredPictureArea: CGRect? = nil,
        declaresDetectedPictureArea: Bool = false,
        pictureAreaDetectionBudgetSeconds: Double = 3,
        isLive: Bool = false,
        audioOnly: Bool = false,
        dvrWindowSeconds: Double? = nil,
        liveBlockingReload: Bool? = nil,
        liveJoinProfile: LiveJoinProfile = .fastZap,
        sourceOpenPolicy: SourceOpenPolicy = .init(),
        detourBlockBudgetSeconds: TimeInterval? = nil,
        sourceTailPrefetchBytes: Int? = nil,
        boundsResumedHeadFetch: Bool = false,
        liveStartupGraceSeconds: Double? = nil,
        liveStartupSingleSegmentMinimumSeconds: Double? = nil,
        liveEdgeCushionSeconds: Double? = nil,
        recordingLookbackSeconds: Double = 0,
        liveJoinStartsImmediately: Bool = true,
        liveRebufferResumeSeconds: Double? = nil,
        rejoinsLiveEdgeAfterStall: Bool = true,
        liveJoinsAtPlaylistStart: Bool = false,
        liveStartAudioLeadSeconds: Double? = nil,
        clampsLiveResumeToWindow: Bool = true,
        nativeRemoteHLS: Bool = false,
        nativeRemoteHLSIngestFallback: Bool = true,
        nativeRemoteHLSReadinessBudgetSeconds: Double? = nil,
        timelineOrigin: Double? = nil,
        preserveASSMarkup: Bool = false,
        prepareNativeSubtitles: Bool = false,
        recognizesBitmapSubtitleText: Bool = false,
        eagerNativeSubtitleReaders: Bool = false,
        nativeAudioTrackMenu: Bool = false,
        serveIFramePlaylist: Bool = false,
        generatesBackgroundScrubPreviews: Bool = true,
        confirmAtmos: Bool = false,
        nativeSubtitlePreferredLanguages: [String] = [],
        sequentialOrigin: Bool = false,
        maxConcurrentSourceRequests: Int? = nil,
        heldSourceConnection: Bool = false,
        declaredDurationSeconds: Double? = nil,
        probesize: Int64? = nil,
        maxAnalyzeDuration: Int64? = nil,
        skipsContainerAttachments: Bool = false,
        readsContainerAttachmentsAtOpen: Bool = false,
        readsContainerAttachmentsAtFirstFrame: Bool = false,
        preferredAudioLanguages: [String] = [],
        preferredSubtitleLanguages: [String] = [],
        externalSubtitles: [ExternalSubtitleTrack] = [],
        initialSubtitleTrackID: Int? = nil,
        forwardBufferSegments: Int? = nil,
        vodSegmentDuration: Double? = nil,
        vodStartsPromptly: Bool = false,
        resumeSnapBackSeconds: Double? = nil,
        sessionCacheByteBudget: Int? = nil,
        sessionCacheHardLimitBytes: Int? = nil,
        sessionCacheFreeReserveBytes: Int = 0,
        softwarePacketCacheStorage: SoftwarePacketCacheStorage = .automatic,
        retainsSessionCacheAfterStop: Bool = false,
        progressiveSegmentDelivery: Bool = true,
        autoplay: Bool = true,
        teletextPage: Int? = nil,
        embeddedClosedCaptionPreference: EmbeddedClosedCaptionPreference = .engineDefault,
        audioDelaySeconds: Double = 0,
        audioShaping: AudioShaping = AudioShaping(),
        normalizationGainDB: Double? = nil,
        deinterlaceMode: DeinterlaceMode = .auto,
        deinterlaceFieldRate: DeinterlaceFieldRate = .field,
        deinterlaceDecomb: Bool = false,
        inverseTelecine: InverseTelecineMode = .auto,
        preferredDecodePath: DecodePath = .automatic,
        transcodesVideoForAirPlayReceiver: Bool = false,
        escalatesToSoftwarePath: Bool = true,
        sharedOutputRole: SharedOutputRole = .primary,
        nativeVideoFrameDiagnostics: Bool = false,
        nativeVideoFrameRecovery: Bool = false,
        hostRetriesExhaustedLiveReplay: Bool = false
    ) {
        self.omitCriteriaColorExtensions = omitCriteriaColorExtensions
        self.suppressDisplayCriteria = suppressDisplayCriteria
        self.displayCriteriaOwner = displayCriteriaOwner
        self.httpHeaders = httpHeaders
        self.decryption = decryption
        self.keepDvh1TagWithoutDV = keepDvh1TagWithoutDV
        self.forceDolbyVisionOnNonDVDisplay = forceDolbyVisionOnNonDVDisplay
        self.preferHDR10PlusOverForcedDolbyVision = preferHDR10PlusOverForcedDolbyVision
        self.dolbyVisionHandling = dolbyVisionHandling
        self.hdr10PlusHandling = hdr10PlusHandling
        self.untaggedVideoColor = untaggedVideoColor
        self.preferDualLayerDolbyVision = preferDualLayerDolbyVision
        self.dualLayerRoute = dualLayerRoute
        self.foldsDolbyVisionFEL = foldsDolbyVisionFEL
        self.upscalesLowResolutionVideo = upscalesLowResolutionVideo
        self.upscaleScaler = upscaleScaler
        self.lineArt = lineArt
        self.upscalesFullHDVideo = upscalesFullHDVideo
        self.ewaLanczos = ewaLanczos
        self.upscaleYieldsToAtmos = upscaleYieldsToAtmos
        self.videoProcessing = videoProcessing
        self.convertsHDR10PlusToDolbyVision = convertsHDR10PlusToDolbyVision
        self.matchContentEnabled = matchContentEnabled
        self.panelIsInHDRMode = panelIsInHDRMode
        self.attemptsHDRMasterOnUnprovenPanel = attemptsHDRMasterOnUnprovenPanel
        self.panelPresentsDolbyVision = panelPresentsDolbyVision
        self.audioBridgeMode = audioBridgeMode
        self.objectAudioRendering = objectAudioRendering
        self.rendersDTSXObjectAudio = rendersDTSXObjectAudio
        self.stereoPresentation = stereoPresentation
        self.declaredPictureArea = declaredPictureArea
        self.declaresDetectedPictureArea = declaresDetectedPictureArea
        self.pictureAreaDetectionBudgetSeconds = pictureAreaDetectionBudgetSeconds
        self.isLive = isLive
        self.audioOnly = audioOnly
        self.dvrWindowSeconds = dvrWindowSeconds
        self.liveBlockingReload = liveBlockingReload
        self.liveJoinProfile = liveJoinProfile
        self.sourceOpenPolicy = sourceOpenPolicy
        self.detourBlockBudgetSeconds = detourBlockBudgetSeconds.flatMap { $0.isFinite ? $0 : nil }
        self.sourceTailPrefetchBytes = sourceTailPrefetchBytes
        self.boundsResumedHeadFetch = boundsResumedHeadFetch
        self.liveStartupGraceSeconds = liveStartupGraceSeconds
        self.liveStartupSingleSegmentMinimumSeconds = liveStartupSingleSegmentMinimumSeconds
        self.liveEdgeCushionSeconds = liveEdgeCushionSeconds
        self.recordingLookbackSeconds = recordingLookbackSeconds
        self.liveJoinStartsImmediately = liveJoinStartsImmediately
        self.liveRebufferResumeSeconds = liveRebufferResumeSeconds
        self.rejoinsLiveEdgeAfterStall = rejoinsLiveEdgeAfterStall
        self.liveJoinsAtPlaylistStart = liveJoinsAtPlaylistStart
        self.liveStartAudioLeadSeconds = liveStartAudioLeadSeconds
        self.clampsLiveResumeToWindow = clampsLiveResumeToWindow
        self.nativeRemoteHLS = nativeRemoteHLS
        self.nativeRemoteHLSIngestFallback = nativeRemoteHLSIngestFallback
        self.nativeRemoteHLSReadinessBudgetSeconds = nativeRemoteHLSReadinessBudgetSeconds
        self.timelineOrigin = timelineOrigin
        self.preserveASSMarkup = preserveASSMarkup
        self.prepareNativeSubtitles = prepareNativeSubtitles
        self.recognizesBitmapSubtitleText = recognizesBitmapSubtitleText
        self.eagerNativeSubtitleReaders = eagerNativeSubtitleReaders
        self.nativeAudioTrackMenu = nativeAudioTrackMenu
        self.serveIFramePlaylist = serveIFramePlaylist
        self.generatesBackgroundScrubPreviews = generatesBackgroundScrubPreviews
        self.confirmAtmos = confirmAtmos
        self.nativeSubtitlePreferredLanguages = nativeSubtitlePreferredLanguages
        self.sequentialOrigin = sequentialOrigin
        self.maxConcurrentSourceRequests = maxConcurrentSourceRequests
        self.heldSourceConnection = heldSourceConnection
        self.declaredDurationSeconds = declaredDurationSeconds
        self.probesize = probesize
        self.maxAnalyzeDuration = maxAnalyzeDuration
        self.skipsContainerAttachments = skipsContainerAttachments
        self.readsContainerAttachmentsAtOpen = readsContainerAttachmentsAtOpen
        self.readsContainerAttachmentsAtFirstFrame = readsContainerAttachmentsAtFirstFrame
        self.preferredAudioLanguages = preferredAudioLanguages
        self.preferredSubtitleLanguages = preferredSubtitleLanguages
        self.externalSubtitles = externalSubtitles
        self.initialSubtitleTrackID = initialSubtitleTrackID
        self.forwardBufferSegments = forwardBufferSegments
        self.vodSegmentDuration = vodSegmentDuration.flatMap { $0.isFinite ? $0 : nil }
        self.vodStartsPromptly = vodStartsPromptly
        self.resumeSnapBackSeconds = resumeSnapBackSeconds.flatMap { $0.isFinite ? $0 : nil }
        self.sessionCacheByteBudget = sessionCacheByteBudget
        self.sessionCacheHardLimitBytes = sessionCacheHardLimitBytes
        self.sessionCacheFreeReserveBytes = max(0, sessionCacheFreeReserveBytes)
        self.softwarePacketCacheStorage = softwarePacketCacheStorage
        self.retainsSessionCacheAfterStop = retainsSessionCacheAfterStop
        self.progressiveSegmentDelivery = progressiveSegmentDelivery
        self.autoplay = autoplay
        self.teletextPage = teletextPage
        self.embeddedClosedCaptionPreference = embeddedClosedCaptionPreference
        self.audioDelaySeconds = audioDelaySeconds
        self.audioShaping = audioShaping.clamped
        self.normalizationGainDB = normalizationGainDB.flatMap {
            $0.isFinite ? NormalizationGainProcessor.clampedGainDB($0) : nil }
        self.deinterlaceMode = deinterlaceMode
        self.deinterlaceFieldRate = deinterlaceFieldRate
        self.deinterlaceDecomb = deinterlaceDecomb
        self.inverseTelecine = inverseTelecine
        self.preferredDecodePath = preferredDecodePath
        self.transcodesVideoForAirPlayReceiver = transcodesVideoForAirPlayReceiver
        self.escalatesToSoftwarePath = escalatesToSoftwarePath
        self.sharedOutputRole = sharedOutputRole
        self.nativeVideoFrameRecovery = nativeVideoFrameRecovery
        self.nativeVideoFrameDiagnostics = nativeVideoFrameDiagnostics
        self.hostRetriesExhaustedLiveReplay = hostRetriesExhaustedLiveReplay
    }
}

/// Detected video dynamic range format. `hdr10Plus` shares the HDR10 base layer with `hdr10`; the distinction is the per-frame ST 2094-40 metadata forwarded via `kCMSampleAttachmentKey_HDR10PlusPerFrameData`. Both map to PQ + BT.2020 in AVDisplayCriteria; the split is for badge accuracy.
public enum VideoFormat: Sendable, Equatable {
    case sdr
    case hdr10
    case hdr10Plus
    case dolbyVision
    case hlg
}

/// The dynamic range the mounted video route puts on the display (`AetherEngine.dynamicRangeState`), and
/// whether the display has confirmed it. Meant for host overlays that have to match the picture, such as
/// subtitle brightness.
///
/// `.confirmed` is what the display presents. `.unconfirmedSent` is an HDR or Dolby Vision signal the
/// engine has sent to a panel that has not yet proven it presents it (tvOS with a Match Dynamic Range
/// panel whose readout is still pending); the panel either confirms it later, which moves the state to
/// `.confirmed`, or refuses the master, which moves it to `.confirmed(.sdr)`.
public enum VideoDynamicRangeState: Equatable, Sendable {
    case confirmed(VideoFormat)
    case unconfirmedSent(VideoFormat)

    /// The format either case carries.
    public var videoFormat: VideoFormat {
        switch self {
        case .confirmed(let format), .unconfirmedSent(let format):
            return format
        }
    }
}

/// A Dolby Vision profile rewrite the engine applies to the served stream (`AetherEngine.dolbyVisionConversion`).
public enum DolbyVisionConversion: Sendable, Equatable {
    /// Dual-layer Profile 7 rewritten per packet to single-layer Profile 8.1, on every display (a display
    /// without Dolby Vision gets the RPU-driven tone map a Profile 8.1 gets). The enhancement layer is
    /// discarded: a MEL carries next to nothing, and a FEL played on this route loses its refinement (a FEL
    /// on the software dual-layer route keeps it).
    case profile7ToProfile81
    /// An HDR10 source with HDR10+ served as Dolby Vision Profile 8.1 on a display that presents Dolby
    /// Vision (`LoadOptions.convertsHDR10PlusToDolbyVision`): one RPU per picture, generated from its HDR10+.
    /// The base layer and its HDR10+ are unchanged; `sourceVideoFormat` keeps saying what the file carries.
    case hdr10PlusToProfile81
}

/// What the Profile 7 FEL curve fold does in the current session (`AetherEngine.dolbyVisionFoldState`, AE#1158).
///
/// Only `.active` changes the picture. Every other case serves the Profile 8.1 conversion with the stream's own
/// mapping, which is what a FEL looks like without the fold.
public enum DolbyVisionFoldState: Sendable, Equatable {
    /// The engine was built without the `DolbyVisionFelCurves` trait.
    case notBuilt
    /// The enhancement layer is not a FEL (a MEL, or no RPU), so there is nothing to fold.
    case notApplicable
    /// The fold was not armed for this session. Decided before the source is read, so a MEL reads this too.
    case off(OffReason)
    /// A FEL's enhancement layer is folded into the luma curve of every scene.
    case active
    /// Armed, but standing aside until the next keyframe after the reason clears.
    case paused(PauseReason)
    /// The fold could not run (its base-layer decoder did not open, or no video stream to sample), so every
    /// scene keeps the stream's mapping.
    case failed

    public enum OffReason: Sendable, Equatable {
        /// `LoadOptions.foldsDolbyVisionFEL` is false.
        case loadOption
        /// A live source has no GOP to hold back.
        case liveSource
        /// The enhancement-route tap needs the enhancement layer intact.
        case enhancementRouteTap
        /// The session merges audio from a second source, a path the fold does not run on.
        case separateAudioSource
    }

    public enum PauseReason: Sendable, Equatable {
        /// The panel presents HDR without Dolby Vision, so the RPU, and with it the fold, never reaches the
        /// picture (tvOS).
        case displayWithoutDolbyVision
    }
}

/// One-shot container + stream metadata from `AetherEngine.probe(url:options:)`. No HLS server, no decoders.
public struct SourceProbe: Sendable {
    public let url: URL
    /// 0 for live streams / pipes.
    public let durationSeconds: Double
    /// `.sdr` when no HDR signaling or no video track.
    ///
    /// Settable inside the module so the `.hdr10Plus` upgrade from `probe(url:detecting: .hdr10Plus)` lands
    /// here rather than rebuilding the struct field by field.
    public internal(set) var videoFormat: VideoFormat
    /// FFmpeg AVCodecID raw value; 0 (AV_CODEC_ID_NONE) when no video track.
    public let videoCodecID: Int32
    /// Codec name from libavcodec (e.g. "hevc", "h264", "av1"). nil when unavailable.
    public let videoCodecName: String?
    /// 0 when no video track.
    public let videoWidth: Int32
    /// 0 when no video track.
    public let videoHeight: Int32
    /// Snapped to a standard rate (23.976, 24, 25, ...). nil when not advertised.
    public let videoFrameRate: Double?
    public let isDolbyVision: Bool
    /// Dolby Vision profile number (5, 7, 8, 10) read from the dvcC/dvvC configuration record; nil when not DV.
    public let dvProfile: Int?
    /// Base-layer signal compatibility id from the same dvcC/dvvC record as `dvProfile` (AE#1032): 1 = HDR10
    /// base, 2 = SDR, 4 = HLG, 6 = Blu-ray HDR10 (Profile 7), 0 = no compatible base layer. nil without a
    /// record. The same value a loaded session publishes as `sourceDVBLCompatID`.
    public let dvBLCompatID: Int?
    /// Container libavformat opened ("matroska,webm", "mov,mp4,m4a,3gp,3g2,mj2", "mpegts"), read from what
    /// the bytes are, not from the file extension (AE#1032). The same string a loaded session publishes as
    /// `sourceContainerFormat`. nil when libavformat reports no name.
    public let containerFormat: String?
    /// Selectable titles of a disc image or disc folder, longest first so id 0 is the main feature
    /// (AE#1032). Empty for a source that is no disc. The same list a loaded session publishes as
    /// `discTitles`, so an id from here is valid for `load(..., discTitleID:)`.
    public let discTitles: [TitleInfo]
    /// The disc title this probe opened, whose stream the tracks and `durationSeconds` describe: the
    /// `discTitleID` passed to `probe`, or the main title (0) without one or for an id the disc does not
    /// have (AE#1172). Nil for a source that is no disc.
    public let selectedDiscTitleID: Int?
    /// The chapters of `selectedDiscTitleID`, title-relative like a loaded session's `discChapters`.
    /// Empty for a source that is no disc and for a title without chapter marks (AE#1172).
    public let discChapters: [ChapterInfo]
    /// Blu-ray: every playlist that is not in `discTitles`, with the reason, and whether the scan read
    /// the whole PLAYLIST directory (AE#1255). The same value a loaded session publishes as
    /// `discPlaylistInventory`. Nil for a DVD and for a source that is no disc.
    public let discPlaylistInventory: DiscPlaylistInventory?
    /// AE#658: pixel format, bit depth, colour description and profile of the video stream; nil when
    /// the source has no video.
    public let videoStreamFormat: VideoStreamFormat?
    /// HDR10+ (ST 2094-40) dynamic metadata was SEEN in this source's video.
    ///
    /// Always `false` unless the probe was asked for `.hdr10Plus` (the container carries no such declaration,
    /// so there is nothing to read without looking at packets). `false` therefore means "not asked, or not
    /// seen inside the scan budget", never "proven absent": a positive is evidence, a negative is not.
    ///
    /// Separate from `videoFormat == .hdr10Plus` because a Dolby Vision source can carry an HDR10+ layer too
    /// (Blu-ray Profile 7 and the 8.1 remuxes of it), and that source keeps reading `.dolbyVision`.
    public internal(set) var carriesHDR10PlusMetadata: Bool
    /// HDR Vivid (CUVA T/UWA 005.1) dynamic metadata was SEEN in this source's HEVC video (#699).
    ///
    /// Same contract as `carriesHDR10PlusMetadata`: always `false` unless the probe was asked for
    /// `.hdrVivid`, and `false` never means "proven absent". `videoFormat` does not move: HDR Vivid rides
    /// an HLG or PQ base layer, the display is switched for that base, and the label keeps saying
    /// `.hlg` / `.hdr10`. Apple platforms do not apply the dynamic metadata; the flag exists so a host can
    /// label the source.
    public internal(set) var carriesHDRVividMetadata: Bool
    /// The enhancement layer of a single-track Dolby Vision Profile 7 source, read from its first RPU
    /// (AE#1030). Always nil unless the probe was asked for `.dolbyVisionEnhancementLayer`, and nil also
    /// when `dvProfile` is not 7 or no RPU turned up inside the scan budget, so nil never means "MEL" or
    /// "no enhancement layer". An enhancement layer on its own track or PID is out of scope, as it is
    /// for `AetherEngine.probeDolbyVisionEnhancementLayer(url:options:)`.
    public internal(set) var dolbyVisionEnhancementLayer: DolbyVisionEnhancementLayer?
    /// Settable inside the module so `probeDetectingAtmos` can enrich one track without rebuilding the struct field by field.
    public internal(set) var audioTracks: [TrackInfo]
    /// Includes both text and bitmap (PGS / DVB) variants.
    public let subtitleTracks: [TrackInfo]
    public let metadata: MediaMetadata
    /// Heuristic: no duration + network scheme (http / https / udp / rtp / rtsp). False positives possible (VOD MKVs with broken duration). Hosts decide the final `LoadOptions.isLive`.
    public let isLive: Bool

    public init(
        url: URL,
        durationSeconds: Double,
        videoFormat: VideoFormat,
        videoCodecID: Int32,
        videoCodecName: String?,
        videoWidth: Int32,
        videoHeight: Int32,
        videoFrameRate: Double?,
        isDolbyVision: Bool,
        dvProfile: Int? = nil,
        dvBLCompatID: Int? = nil,
        containerFormat: String? = nil,
        discTitles: [TitleInfo] = [],
        selectedDiscTitleID: Int? = nil,
        discChapters: [ChapterInfo] = [],
        discPlaylistInventory: DiscPlaylistInventory? = nil,
        carriesHDR10PlusMetadata: Bool = false,
        carriesHDRVividMetadata: Bool = false,
        dolbyVisionEnhancementLayer: DolbyVisionEnhancementLayer? = nil,
        audioTracks: [TrackInfo],
        subtitleTracks: [TrackInfo],
        metadata: MediaMetadata = MediaMetadata(title: nil, artist: nil, album: nil, artworkData: nil),
        isLive: Bool = false,
        videoStreamFormat: VideoStreamFormat? = nil
    ) {
        self.videoStreamFormat = videoStreamFormat
        self.url = url
        self.durationSeconds = durationSeconds
        self.videoFormat = videoFormat
        self.videoCodecID = videoCodecID
        self.videoCodecName = videoCodecName
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.videoFrameRate = videoFrameRate
        self.isDolbyVision = isDolbyVision
        self.dvProfile = dvProfile
        self.dvBLCompatID = dvBLCompatID
        self.containerFormat = containerFormat
        self.discTitles = discTitles
        self.selectedDiscTitleID = selectedDiscTitleID
        self.discChapters = discChapters
        self.discPlaylistInventory = discPlaylistInventory
        self.carriesHDR10PlusMetadata = carriesHDR10PlusMetadata
        self.carriesHDRVividMetadata = carriesHDRVividMetadata
        self.dolbyVisionEnhancementLayer = dolbyVisionEnhancementLayer
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.metadata = metadata
        self.isLive = isLive
    }
}

/// Result of `AetherEngine.swDecodeProbe(url:)`. Distinguishes open-failure, open-but-no-frames, and healthy decode without a render layer.
public struct SoftwareDecodeProbeResult: Sendable {
    public let codecName: String
    public let codecID: Int32
    public let width: Int32
    public let height: Int32
    public let openSucceeded: Bool
    public let openError: String?
    public let packetsRead: Int
    public let packetsFedToDecoder: Int
    public let framesDecoded: Int
    public let firstFramePixelFormat: String?
    public let firstFrameWidth: Int
    public let firstFrameHeight: Int
    public let firstError: String?
    /// #407: presentation timestamps of the decoded pictures, in the order the decoder handed them
    /// out. A healthy reordering stream produces a strictly ascending, evenly spaced ladder here; a
    /// container that withheld its PTS and had one invented from decode order produces a sawtooth,
    /// which is the one shape no packet-level or renderer-level counter can see.
    public let frameTimesSeconds: [Double]
    /// AE#654: the colour tags the first picture reached the display layer with, as
    /// `primaries / transfer / matrix` in CoreVideo's names, `-` for a missing one. An untagged source
    /// reads `ITU_R_709_2` in all three here, the same as VideoToolbox's own output for it.
    public let firstFrameColor: String?

    public init(
        codecName: String,
        codecID: Int32,
        width: Int32,
        height: Int32,
        openSucceeded: Bool,
        openError: String?,
        packetsRead: Int,
        packetsFedToDecoder: Int,
        framesDecoded: Int,
        firstFramePixelFormat: String?,
        firstFrameWidth: Int,
        firstFrameHeight: Int,
        firstError: String?,
        frameTimesSeconds: [Double] = [],
        firstFrameColor: String? = nil
    ) {
        self.frameTimesSeconds = frameTimesSeconds
        self.firstFrameColor = firstFrameColor
        self.codecName = codecName
        self.codecID = codecID
        self.width = width
        self.height = height
        self.openSucceeded = openSucceeded
        self.openError = openError
        self.packetsRead = packetsRead
        self.packetsFedToDecoder = packetsFedToDecoder
        self.framesDecoded = framesDecoded
        self.firstFramePixelFormat = firstFramePixelFormat
        self.firstFrameWidth = firstFrameWidth
        self.firstFrameHeight = firstFrameHeight
        self.firstError = firstError
    }
}

/// Audio or subtitle track metadata.
/// AE#1035: a probe's answer to "is this TrueHD track Atmos", read from the track's own major sync rather
/// than from libavcodec's profile, which stays unknown for a track the header probe never decoded.
public enum TrueHDAtmosVerdict: Sendable, Equatable {
    /// The major sync declares the Atmos presentation (four substreams, the 16-channel presentation bit).
    case atmos
    /// A major sync was read and declares no Atmos presentation.
    case noAtmos
    /// No major sync of the track turned up within `AtmosDetectionOptions`, or the source could not be read
    /// there. Says nothing either way.
    case unsettled
}

public struct TrackInfo: Identifiable, Sendable, Equatable {
    /// FFmpeg AVStream index.
    public let id: Int
    public let name: String
    /// Lower-case name of the libavcodec decoder ("aac", "ac3", "srt", "pgssub"), or of the codec where no decoder is built ("eia_608").
    public let codec: String
    public let language: String?
    /// 2=stereo, 6=5.1, 8=7.1. 0 for non-audio.
    public let channels: Int
    /// Declared stream bitrate in bits per second from `codecpar.bit_rate`, or 0 when the container
    /// leaves it unset (common for lossless VBR audio and many MKV audio tracks). For Stats-for-Nerds.
    public let bitrate: Int64
    public let isDefault: Bool
    /// Container disposition `FORCED` (subtitles meant to show without the user enabling subtitles, e.g.
    /// foreign-dialogue or signs tracks). Drives the subtitle-language ranking in `selectSubtitleIndex`.
    public let isForced: Bool
    /// Container disposition `HEARING_IMPAIRED` (SDH / closed-caption tracks with sound descriptions).
    public let isHearingImpaired: Bool
    /// Container disposition `COMMENT` (director / cast commentary tracks). Applies to audio and subtitle.
    public let isCommentary: Bool
    /// Container disposition `VISUAL_IMPAIRED` (audio description: narration of what happens on screen,
    /// for blind and low-vision viewers). Set by MKV `FlagVisualImpaired`, MP4 and MPEG-TS (AE#919).
    public let isVisualImpaired: Bool
    /// EAC3 with JOC profile (Dolby Atmos). Lets the UI surface "Atmos" instead of the bed channel count (typically 5.1).
    /// Settable inside the module so `probeDetectingAtmos` can confirm it post-decode without rebuilding the struct field by field.
    public internal(set) var isAtmos: Bool

    /// DTS:X. True from the probe when libavcodec labels the profile DTS:X, and set during playback when
    /// the DTS:X decoder confirms a track the probe labelled plain DTS-HD MA (the label rests on the
    /// frames the probe read). Never cleared once set for a session's source, so a confirmed track keeps its name in a
    /// track menu after a switch away from it.
    public internal(set) var isDTSX: Bool

    /// ASS / SSA tracks only: `[Script Info]` + `[V4+ Styles]` + `[Events]` format line from codec extradata. Hosts rendering ASS styling themselves (see `LoadOptions.preserveASSMarkup`) need it to resolve style references. nil for all other track kinds.
    /// `Dialogue:` lines a muxer left in the extradata are not part of it; they reach the host as cues (AE#1127).
    public let assHeader: String?

    /// True for host-registered external subtitle tracks (AetherEngine#88); their `id` is synthetic
    /// (`AetherEngine.externalSubtitleTrackIDBase` + ordinal), not an AVStream index.
    public let isExternal: Bool
    /// True when the playback backend, rather than `subtitleCues`, renders this
    /// track. Hosts can avoid presenting overlay controls that cannot affect it.
    public let isNativelyRenderedSubtitle: Bool

    /// AE#658, audio only: sample rate in Hz, 0 when undeclared.
    public let sampleRate: Int
    /// AE#658, audio only: bits per sample the stream carries (`bits_per_raw_sample`), 0 where the codec
    /// has no fixed depth (AAC, AC-3, E-AC-3, Opus decode to float and have none to report).
    public let bitsPerSample: Int
    /// AE#658, audio only: the decoder's output sample format in libav's names ("fltp", "s32p", "s16"),
    /// nil when the probe had no decoder for the stream.
    public let sampleFormat: String?
    /// AE#658, audio only: the channel layout as libav describes it ("stereo", "5.1(side)", "7.1").
    public let channelLayout: String?
    /// AE#658: codec profile as libavcodec names it ("LC", "DTS-HD MA + DTS:X", "Dolby TrueHD + Dolby Atmos"),
    /// nil when undeclared. This is where DTS:X and TrueHD Atmos show up; `isAtmos` covers E-AC-3 JOC only.
    /// Settable inside the module so a probe's `.atmos` pass can name TrueHD Atmos it read from the major sync.
    public internal(set) var profile: String?

    /// AE#1035, TrueHD only: what a probe's `.atmos` pass read from the track's first major sync. nil when
    /// that pass did not run for this track (not requested, not the targeted track, not TrueHD, or a session's
    /// track list). `.atmos` also sets `profile` to "Dolby TrueHD + Dolby Atmos".
    public internal(set) var trueHDAtmos: TrueHDAtmosVerdict?

    /// AE#1050: the title the container or the host gave the track, nil when `name` is the engine's own
    /// fallback ("ENG (subrip)", "Track 3 (subrip)"). Native subtitle renditions name themselves from it.
    var sourceTitle: String? = nil
    /// AE#1127: the events this track's muxer wrote into the header instead of into blocks.
    var headerEvents: [ASSHeaderEvent] = []

    public init(id: Int, name: String, codec: String, language: String?, channels: Int = 0, bitrate: Int64 = 0, isDefault: Bool, isForced: Bool = false, isHearingImpaired: Bool = false, isCommentary: Bool = false, isVisualImpaired: Bool = false, isAtmos: Bool = false, assHeader: String? = nil, isExternal: Bool = false, isNativelyRenderedSubtitle: Bool = false, sampleRate: Int = 0, bitsPerSample: Int = 0, sampleFormat: String? = nil, channelLayout: String? = nil, profile: String? = nil, isDTSX: Bool = false) {
        self.sampleRate = sampleRate
        self.bitsPerSample = bitsPerSample
        self.sampleFormat = sampleFormat
        self.channelLayout = channelLayout
        self.profile = profile
        self.id = id
        self.name = name
        self.codec = codec
        self.language = language
        self.channels = channels
        self.bitrate = bitrate
        self.isDefault = isDefault
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
        self.isCommentary = isCommentary
        self.isVisualImpaired = isVisualImpaired
        self.isAtmos = isAtmos
        self.isDTSX = isDTSX || Self.profileNamesDTSX(codec: codec, profile: profile)
        self.assHeader = assHeader
        self.isExternal = isExternal
        self.isNativelyRenderedSubtitle = isNativelyRenderedSubtitle
    }

    /// libavcodec's DTS:X profiles, "DTS-HD MA + DTS:X" and "DTS-HD MA + DTS:X IMAX". `dca` is the
    /// decoder's name, `dts` the codec's, which a build without the decoder reports.
    static func profileNamesDTSX(codec: String, profile: String?) -> Bool {
        ["dca", "dts"].contains(codec.lowercased()) && (profile?.contains("DTS:X") ?? false)
    }
}

/// MKV attachment filtered to font payloads. Anime releases embed TTF/OTF fonts for their ASS styles; pass to the renderer's font directory (AetherEngine#30).
public struct FontAttachment: Sendable, Equatable {
    public let filename: String
    /// Empty when the container does not carry a MIME type.
    public let mimeType: String
    public let data: Data

    public init(filename: String, mimeType: String, data: Data) {
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
    }

    private static let fontMIMEs: Set<String> = [
        "font/ttf", "font/otf", "font/sfnt", "font/collection",
        "application/x-truetype-font", "application/vnd.ms-opentype",
        "application/font-sfnt", "application/x-font-ttf",
        "application/x-font-otf",
    ]

    private static let fontExtensions: Set<String> = ["ttf", "otf", "ttc"]

    /// True when MIME type or (as fallback for absent / generic MIME) filename extension identifies a font.
    static func isFontPayload(mimeType: String?, filename: String?) -> Bool {
        if let mime = mimeType?.lowercased(), fontMIMEs.contains(mime) {
            return true
        }
        if let ext = filename.flatMap({ ($0 as NSString).pathExtension.lowercased() }),
           fontExtensions.contains(ext) {
            let mime = mimeType?.lowercased() ?? ""  // A declared non-font MIME wins over the extension.
            return mime.isEmpty || mime == "application/octet-stream"
        }
        return false
    }
}

/// Container-level tags + embedded cover art. Fields are optional; video files usually have none. `from(...)` applies album-artist fallback and drops empty strings.
public struct MediaMetadata: Sendable, Equatable {
    public let title: String?
    public let artist: String?
    public let album: String?
    /// Raw cover-art bytes (typically JPEG or PNG); no format validation.
    public let artworkData: Data?

    public init(title: String?, artist: String?, album: String?, artworkData: Data?) {
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkData = artworkData
    }

    /// True when at least one text field is present; lets hosts decide between a metadata layout and a filename fallback.
    public var hasDisplayMetadata: Bool {
        title != nil || artist != nil || album != nil
    }

    /// Trim whitespace, map empty to nil, fall back to `albumArtist` when `artist` is absent.
    public static func from(
        title: String?, artist: String?, album: String?,
        albumArtist: String?, artworkData: Data?
    ) -> MediaMetadata {
        func clean(_ s: String?) -> String? {
            guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !t.isEmpty else { return nil }
            return t
        }
        return MediaMetadata(
            title: clean(title),
            artist: clean(artist) ?? clean(albumArtist),
            album: clean(album),
            artworkData: artworkData
        )
    }
}

/// Straight (non-premultiplied) RGB for a coloured subtitle run. Reusable for teletext (#107)
/// and future ASS colour work. nil on a run means "inherit the host's foreground preference".
public struct SubtitleColor: Sendable, Equatable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8
    public init(r: UInt8, g: UInt8, b: UInt8) { self.r = r; self.g = g; self.b = b }
}

/// One contiguous same-styling span of a rich-text cue.
///
/// #233: libavcodec converts every text subtitle format to an ASS event line before the engine
/// sees it, so SRT (`<b>`, `<font color/size/face>`), WebVTT (`<i>/<b>/<u>`), teletext and ASS
/// itself all arrive carrying the same override tags and populate the same fields here. A run
/// with no attribute set is plain text; those cues stay `.text` rather than becoming `.richText`.
public struct SubtitleTextRun: Sendable, Equatable {
    public let text: String
    public let color: SubtitleColor?
    public let isBold: Bool
    public let isItalic: Bool
    public let isUnderlined: Bool
    public let isStruckThrough: Bool
    /// Face requested by `\fn` (SRT `<font face=>`); nil means the host's default.
    public let fontName: String?
    /// Size requested by `\fs` (SRT `<font size=>`), in ASS play-resolution points, so it is a
    /// relative hint rather than a pixel size; nil means the host's default.
    public let fontSize: Int?

    public init(text: String, color: SubtitleColor?,
                isBold: Bool = false, isItalic: Bool = false,
                isUnderlined: Bool = false, isStruckThrough: Bool = false,
                fontName: String? = nil, fontSize: Int? = nil) {
        self.text = text
        self.color = color
        self.isBold = isBold
        self.isItalic = isItalic
        self.isUnderlined = isUnderlined
        self.isStruckThrough = isStruckThrough
        self.fontName = fontName
        self.fontSize = fontSize
    }

    /// True when the run asks for anything beyond plain text. Drives the `.text` / `.richText`
    /// choice, so an unstyled track keeps the body it has always had.
    public var isStyled: Bool {
        color != nil || isBold || isItalic || isUnderlined || isStruckThrough
            || fontName != nil || fontSize != nil
    }
}

/// Where a text cue asks to be drawn, from the ASS `\an` / `\pos` overrides (#233).
///
/// Bitmap cues carry their own geometry on `SubtitleImage`; this is the text equivalent and is nil
/// for the overwhelming majority of cues, which simply want the host's default placement.
public struct SubtitleTextPlacement: Sendable, Equatable {
    /// ASS numpad alignment from `\an`: 1 bottom-left through 9 top-right, 5 centred.
    public let alignment: Int?
    /// Anchor from `\pos`, normalized against the script's declared play resolution the same way
    /// `SubtitleImage.position` is, with y measured from the top. Usually in [0, 1], but not
    /// guaranteed: a script may anchor outside the frame on purpose, so a host that cannot draw
    /// off-picture should decide for itself what to do with such a cue rather than assume the
    /// range (#261).
    public let position: CGPoint?

    public init(alignment: Int?, position: CGPoint?) {
        self.alignment = alignment
        self.position = position
    }
}

/// Decoded subtitle cue (start/end in container seconds). Payload is plain text (SubRip / ASS / SSA / WebVTT / mov_text), coloured rich text (teletext / ASS colour tags), or a rendered bitmap (PGS / DVB / HDMV) with position normalized against the source video frame.
/// Both paths land in the same `subtitleCues` array, so the host renders
/// them with one switch in the overlay view.
public struct SubtitleCue: Identifiable, Sendable {
    public let id: Int
    public let startTime: Double
    public let endTime: Double
    public let body: Body
    /// #233: placement the source asked for, from ASS `\an` / `\pos`. nil means the host places the
    /// cue itself, which is the case for nearly every cue. Text cues only; a bitmap cue carries its
    /// geometry on `SubtitleImage`.
    public let placement: SubtitleTextPlacement?

    public enum Body: Sendable {
        case text(String)
        case image(SubtitleImage)
        case richText([SubtitleTextRun])
    }

    public init(id: Int, startTime: Double, endTime: Double, body: Body,
                placement: SubtitleTextPlacement? = nil) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.body = body
        self.placement = placement
    }

    /// AE#879: decoded bytes a bitmap cue holds; 0 for text cues.
    var bitmapBytes: Int {
        guard case .image(let image) = body else { return 0 }
        return image.cgImage.bytesPerRow * image.cgImage.height
    }

    /// AE#1114: the recognized text of a bitmap cue, nil for text cues and for a picture not read.
    /// Part of the equality above, so a cue republished with its text reads as changed.
    public var recognizedText: SubtitleRecognizedText? {
        guard case .image(let image) = body else { return nil }
        return image.recognizedText
    }

    /// Plain text for text and rich-text cues (rich runs concatenated); nil for bitmap cues.
    public var text: String? {
        switch body {
        case .text(let s): return s
        case .richText(let runs): return runs.map(\.text).joined()
        case .image: return nil
        }
    }

    /// True for a bitmap cue the disc flags as forced (PGS/DVD forced captions: signs, foreign
    /// dialogue). Per cue, so a display set mixing a forced sign with regular dialogue is
    /// distinguishable (#146); track-level forcedness stays on `TrackInfo.isForced`.
    public var isForced: Bool {
        if case .image(let image) = body { return image.isForced }
        return false
    }
}

extension SubtitleCue {
    /// Copy of this cue with only the named fields changed; everything else is carried across.
    ///
    /// #233 follow-up (tresby): the store operations rebuild a cue to change one field, and every
    /// one of them did it by calling the memberwise initializer with the fields it happened to know
    /// about. `placement` is defaulted there for source compatibility, so each of those call sites
    /// dropped it and still compiled, and `insertCueSorted` stamps every cue entering the retained
    /// store, which meant no embedded track could ever deliver a placement to a host. Rebuilding
    /// through here instead makes the carry-over the default and the drop impossible to write by
    /// accident, including for whatever field is added to the cue next.
    func with(id: Int? = nil, endTime: Double? = nil, body: Body? = nil) -> SubtitleCue {
        SubtitleCue(id: id ?? self.id,
                    startTime: startTime,
                    endTime: endTime ?? self.endTime,
                    body: body ?? self.body,
                    placement: placement)
    }
}

extension SubtitleCue: Equatable {
    public static func == (lhs: SubtitleCue, rhs: SubtitleCue) -> Bool {
        // ID monotonic per session; sufficient for SwiftUI diffing without comparing CGImage refs.
        lhs.id == rhs.id
            && lhs.startTime == rhs.startTime
            && lhs.endTime == rhs.endTime
            && lhs.recognizedText == rhs.recognizedText
    }
}

/// Decoded PGS / HDMV PGS / DVB / DVD bitmap subtitle. CGImage is fully rendered (RGBA, premultiplied alpha). Position is [0, 1] against the source video frame; multiply by the on-screen video rect to place it.
public struct SubtitleImage: @unchecked Sendable {
    public let cgImage: CGImage
    public let position: CGRect
    /// Coded pixel size of the subtitle canvas `position` is normalized against (PGS/DVB
    /// composition canvas, e.g. 1920x1080). A cropped-video rip can have a canvas taller
    /// than the coded video; hosts map the canvas width-aligned and center-anchored onto
    /// the video rect so cues land where the disc authored them (incl. the lower bar).
    /// .zero when unknown (pre-canvas cues): hosts fall back to treating canvas == video.
    /// DVB reports the video frame here (AE#971): its display covers the whole picture, and a
    /// 720x576 plane on HD video has non-square pixels, so `position` is normalized against the
    /// plane while this carries the shape to map onto. DVD does the same on a rescaled encode
    /// (AE#993, a 720x480 plane on 1280x720 video), and reports the 16:9 frame at the video's width
    /// when the video is wider than 16:9 (cropped before scaling).
    /// The size is in the video's CODED pixels. On anamorphic video (1440x1080, or 720x576 at 16:9)
    /// the displayed picture is wider than the coded frame, so map the canvas onto the coded frame
    /// first (width-aligned, center-anchored), then scale that rect onto the displayed picture rect
    /// per axis. Mapping width-aligned onto the displayed rect directly makes the canvas too tall.
    public let canvasSize: CGSize
    /// AV_SUBTITLE_FLAG_FORCED from the decoded rect (#146): the disc authored this object as a
    /// forced caption (sign / foreign-dialogue overlay shown even with subtitles off).
    public let isForced: Bool
    /// AE#1114: what on-device text recognition read in this picture, when the host asked for it
    /// with `LoadOptions.recognizesBitmapSubtitleText`. nil means not read (yet): the cue is
    /// republished with the text once recognition finishes, usually well before it is due. A value
    /// with no lines means the picture was read and held nothing readable, so keep the image.
    public let recognizedText: SubtitleRecognizedText?

    public init(cgImage: CGImage, position: CGRect, canvasSize: CGSize = .zero, isForced: Bool = false,
                recognizedText: SubtitleRecognizedText? = nil) {
        self.cgImage = cgImage
        self.position = position
        self.canvasSize = canvasSize
        self.isForced = isForced
        self.recognizedText = recognizedText
    }

    /// #146: within one start, the object a re-decode produces again has the same position and pixel
    /// size (the alpha-bounding-box crop is deterministic), and sibling objects of one display set
    /// differ in both. The store's replace and AE#1114's write-back must agree on this, so it is here.
    func isSameComposition(as other: SubtitleImage) -> Bool {
        position == other.position
            && cgImage.width == other.cgImage.width
            && cgImage.height == other.cgImage.height
    }

    func with(recognizedText: SubtitleRecognizedText?) -> SubtitleImage {
        SubtitleImage(cgImage: cgImage, position: position, canvasSize: canvasSize,
                      isForced: isForced, recognizedText: recognizedText)
    }
}

/// AE#1114: the text Vision read in a bitmap subtitle (`SubtitleImage.recognizedText`), for a host
/// that draws picture subtitles in its own caption style.
public struct SubtitleRecognizedText: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public let text: String
        /// Vision's confidence for this line, 0...1. Coarse in practice: the recognizer tends to answer
        /// a few fixed values (0.3, 0.5, 1.0 are common), so treat it as a grade, not a probability.
        public let confidence: Float
        /// Where the line sits in the cue's picture, normalized to it with a top-left origin, so it
        /// composes with `SubtitleImage.position` the same way the picture does.
        public let boundingBox: CGRect

        public init(text: String, confidence: Float, boundingBox: CGRect) {
            self.text = text
            self.confidence = confidence
            self.boundingBox = boundingBox
        }
    }

    public enum Level: Sendable, Equatable {
        /// Vision's accurate model, the default.
        case accurate
        /// Vision's fast model. Used for the rest of the process once the accurate one failed (#552).
        case fast
    }

    /// Top line first. Blank lines are dropped; empty when nothing readable was found.
    public let lines: [Line]
    /// The recognition language the engine pinned (BCP-47 primary code such as "de"), nil when it
    /// ran unpinned: the track has no language, or the model that ran does not support it.
    public let language: String?
    public let level: Level

    public init(lines: [Line], language: String?, level: Level) {
        self.lines = lines
        self.language = language
        self.level = level
    }

    /// The lines joined top to bottom, nil when there are none.
    public var text: String? {
        lines.isEmpty ? nil : lines.map(\.text).joined(separator: "\n")
    }
}

// MARK: - Audio Utilities

import CoreAudio
import AetherLibavutil

/// #401: this tag has to describe the channel order the RESAMPLER writes, or the renderer places
/// the audio somewhere the decoder never put it. It is one buffer with two descriptions of it,
/// and the two must not drift, which is why `makeResamplerOutputLayout` sits directly below.
///
/// The old table agreed only for 5.0 and 5.1, which is most likely why it survived: 5.1 is the
/// common multichannel case. Measured per channel against a layout built from the resampler's own
/// order, on 7.1 EVERY channel moved and the LFE, a bass-only channel, was placed hard left at
/// full gain; on 4.0 the centre, which carries dialogue, went hard left; on 2.1 the LFE was mixed
/// into both channels at -3 dB instead of being dropped.
///
/// 7.1 is also where the mistake came from: the old comment here called `AAC_7_1` "MPEG_7_1_C,
/// Hollywood L R C LFE Ls Rs Lsr Rsr", but those are two different layouts. The Hollywood order IS
/// MPEG_7_1_C; `AAC_7_1` is FC FLc FRc FL FR BL BR LFE. The tag never matched the prose.
///
/// The tests compare these tags with the resampler's order. 7.1 needs an eight-channel check
/// because a stereo downmix folds the side and rear pairs together.
func audioChannelLayoutTag(for channels: Int32) -> AudioChannelLayoutTag {
    switch channels {
    case 1:  return kAudioChannelLayoutTag_Mono            // FC, and a mono track is not a centre
    case 2:  return kAudioChannelLayoutTag_Stereo          // FL FR
    case 3:  return kAudioChannelLayoutTag_WAVE_2_1        // FL FR LFE
    case 4:  return kAudioChannelLayoutTag_MPEG_4_0_A      // FL FR FC BC
    case 5:  return kAudioChannelLayoutTag_MPEG_5_0_A      // FL FR FC BL BR
    case 6:  return kAudioChannelLayoutTag_MPEG_5_1_A      // FL FR FC LFE BL BR
    case 7:  return kAudioChannelLayoutTag_MPEG_6_1_A      // FL FR FC LFE BL BR BC
    case 8:  return kAudioChannelLayoutTag_WAVE_7_1        // FL FR FC LFE BL BR SL SR
    default: return kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
    }
}

/// The layout `AudioDecoder` resamples INTO, i.e. the order the bytes are actually in. The
/// counterpart of `audioChannelLayoutTag` above; a test holds the two against each other.
///
/// Everything is FFmpeg's own default except 7 channels: 6.1's default order (FL FR FC LFE BC SL
/// SR) is the one count no CoreAudio tag describes, so the resampler is pointed at 6.1(back)
/// instead, which MPEG_6_1_A does describe. Cheaper and safer than a UseChannelDescriptions
/// layout, which would leave the well-trodden tags behind on tvOS.
func makeResamplerOutputLayout(_ channels: Int32, into layout: inout AVChannelLayout) {
    if channels == 7, av_channel_layout_from_string(&layout, "6.1(back)") >= 0 { return }
    if channels == 7 {
        EngineLog.emit("[AudioDecoder] no 6.1(back) layout; 7ch falls back to the default order, "
                       + "which no CoreAudio tag matches (#401)", category: .swPlayback)
    }
    av_channel_layout_default(&layout, channels)
}

/// The scaler the upscale stage runs (`LoadOptions.upscaleScaler`, AE#1039).
public enum UpscaleScaler: Sendable, Hashable {
    /// Below 1080p, by size: SD (at most 1024x576) gets VideoToolbox low-latency super resolution where the
    /// device and frame size allow it, then Lanczos-3 to the target (SDR 8-bit), and `.lanczos` alone where
    /// no super-resolution factor fits; anything larger gets `.lanczos` (SDR 8 or 10-bit, AE#1229).
    /// `UpscaleStatus.scaler` names the one that runs.
    case automatic
    /// A 2x line-art network for animation (Anime4K, half precision; `LoadOptions.lineArt` picks the mode
    /// and size), then a bilinear resample to the target where 2x does not land on it. SDR 8 or 10-bit
    /// 4:2:0 up to 1920x1080.
    case lineArt
    /// Lanczos-3 on the Y'CbCr planes, no network and no RGB round trip: a separable pass along the rows,
    /// then along the columns, straight to the target. SDR 8 or 10-bit 4:2:0 up to 1920x1080. What
    /// `LoadOptions.upscalesFullHDVideo` runs, and what a 1080p line-art stage falls back to when it
    /// overruns.
    case lanczos
}

/// What the line-art scaler runs (`LoadOptions.lineArt`, AE#1317): one of Anime4K's modes in one of its
/// network sizes, ported to Metal with the weights unchanged. Anime4K's own advice is that "the correct mode
/// is the one that looks best"; the notes on each mode are its documentation's.
///
/// **Cost.** Per source pixel, relative to the small upscale alone: `.restore` and `.restoreSoft` about 1.9x
/// small, 4.2x medium, 8.6x large; `.denoise` and `.upscaleOnly` 1x, 2.1x and 4.4x. On an A15 Apple TV the
/// small upscale alone takes 8.6 ms for 1080p to 2160p, and mode A small 15.6 ms.
///
/// **Stepping down.** A rung that overruns the frame budget gives way to the next one down: one size
/// smaller in the same mode, then, from small, the bare upscale (for a mode with a restore network), then
/// the automatic route or Lanczos (`UpscaleScaler.lineArt`). `UpscaleStatus.lineArt` says which rung runs.
public struct LineArtSettings: Sendable, Hashable {
    public enum Mode: String, Sendable, Hashable, CaseIterable {
        /// Mode A: Clamp_Highlights, Restore CNN, then Upscale CNN x2. For most 1080p anime and older 720p
        /// and SD anime: blur, resampling artifacts, compression smear. Reconstructs lines and darkens
        /// them; can smooth grain and painted texture away.
        case restore
        /// Mode B: Clamp_Highlights, Restore CNN Soft, then Upscale CNN x2. For most 720p anime and 1080p
        /// downscaled to 720p: little blur, some ringing. Gentler than `.restore`.
        case restoreSoft
        /// Mode C: Clamp_Highlights, then Upscale Denoise CNN x2, no restore network. For clean sources with
        /// no degradation; reduces noise, can amplify ringing that is already there. Costs what
        /// `.upscaleOnly` does.
        case denoise
        /// Upscale CNN x2 alone: keeps grain and texture as they are, only sharper than Lanczos. The cheapest,
        /// and the rung every mode with a restore network steps down to last.
        case upscaleOnly
    }

    /// Anime4K's network sizes. VL and UL are left out: VL alone took 96 ms a frame for 1080p on an A15.
    public enum Size: Int, Sendable, Hashable, CaseIterable, Comparable {
        case small
        case medium
        case large

        public static func < (lhs: Size, rhs: Size) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public var mode: Mode
    public var size: Size

    public init(mode: Mode = .restore, size: Size = .small) {
        self.mode = mode
        self.size = size
    }
}

/// libplacebo's EWA ("elliptical weighted average") Lanczos, as `LoadOptions.ewaLanczos` runs it in place
/// of the separable Lanczos-3. The defaults are libplacebo's: `ewa_lanczos`, the filter's own anti-ringing,
/// no sigmoid (libplacebo's renderer sigmoidizes RGB; here it is an option on the luma plane).
public struct EWALanczosSettings: Sendable, Hashable {
    /// libplacebo's three EWA Lanczos presets: a jinc windowed by a jinc, cut where it falls below 1e-3.
    public enum Filter: String, Sendable, Hashable, CaseIterable {
        /// `ewa_lanczos`: radius 3.2383 (the third zero of jinc), no blur.
        case ewaLanczos
        /// `ewa_lanczossharp`: as `ewaLanczos`, blur 0.98125 (sharper). libplacebo's `high_quality` upscaler.
        case ewaLanczosSharp
        /// `ewa_lanczos4sharpest`: radius 4.2411, blur 0.88451, its own anti-ringing 0.8. The slowest.
        case ewaLanczos4Sharpest
    }

    public var filter: Filter
    /// Anti-ringing strength, 0 to 1: a soft clamp of each output to the range of the taps inside the
    /// kernel's first zero. nil (the default) is the filter's own value (0, 0, 0.8), as in libplacebo.
    public var antiringing: Float?
    /// Sigmoidizes the luma plane around the scaling (libplacebo's center 0.75, slope 6.5), which softens
    /// the dark halos beside bright edges. Default false.
    public var sigmoid: Bool

    public init(filter: Filter = .ewaLanczos, antiringing: Float? = nil, sigmoid: Bool = false) {
        self.filter = filter
        self.antiringing = antiringing
        self.sigmoid = sigmoid
    }
}

/// What the low-resolution upscale stage is doing for the current session (#846), published as
/// `AetherEngine.activeUpscale` once the first upscaled frame is delivered, nil otherwise.
public struct UpscaleStatus: Sendable, Equatable {
    /// The decoded (coded) size the stage receives.
    public let sourceSize: CGSize
    /// The VideoToolbox super-resolution factor, nil when no VideoToolbox pass runs (line art, Lanczos;
    /// `scaler` says which).
    public let mlScale: Float?
    /// The size the stage delivers: the source's display aspect fitted into the display.
    public let targetSize: CGSize
    /// Set when the stage switched itself off mid-session (repeated failures or a sustained overrun of
    /// the frame budget); frames are then delivered as decoded.
    public let disabledReason: String?
    /// True once the stage dropped a step: the VideoToolbox pass after a sustained overrun or after it kept
    /// failing (Lanczos alone to the same target, `scaler` `.lanczos`, `mlScale` nil), a line-art rung, or
    /// EWA. Kept when it later disables.
    public let degraded: Bool
    /// The scaler the stage runs (`LoadOptions.upscaleScaler`).
    public let scaler: UpscaleScaler
    /// The EWA settings a `.lanczos` stage runs (`LoadOptions.ewaLanczos`), nil for the separable Lanczos-3
    /// and every other scaler. nil again after EWA overran and fell back.
    public let ewaLanczos: EWALanczosSettings?
    /// The rung a `.lineArt` stage runs (`LoadOptions.lineArt`), nil for every other scaler. Below the
    /// requested one after an overrun stepped down, with `degraded` true.
    public let lineArt: LineArtSettings?
    /// Set while the picture is zoomed (`AetherEngine.setFillPictureArea`) and the stage scales only the
    /// visible part of it, normalized to the source picture, in one Lanczos-3 pass to the screen pixels it
    /// covers. `scaler` then reads `.lanczos` (with `ewaLanczos` nil) and `targetSize` is that part's size on
    /// screen; both come back when the zoom ends. nil for the whole frame, which line art and the ML pass
    /// keep under a zoom.
    public let window: CGRect?

    init(plan: UpscalePlan, degraded: Bool = false, disabledReason: String? = nil) {
        sourceSize = CGSize(width: plan.sourceWidth, height: plan.sourceHeight)
        scaler = plan.scaler
        ewaLanczos = plan.ewa
        lineArt = plan.scaler == .lineArt ? plan.lineArt : nil
        window = plan.window?.normalized(toWidth: plan.sourceWidth, height: plan.sourceHeight)
        mlScale = plan.mlScale
        targetSize = CGSize(width: plan.targetWidth, height: plan.targetHeight)
        self.degraded = degraded
        self.disabledReason = disabledReason
    }

    /// An upscaled frame of a new plan (first frame, rebuild, degrade) publishes it, unless a disable
    /// was already published.
    static func afterFirstFrame(_ plan: UpscalePlan, degraded: Bool = false, current: UpscaleStatus?) -> UpscaleStatus {
        if let current, current.disabledReason != nil { return current }
        return UpscaleStatus(plan: plan, degraded: degraded)
    }

    /// A disable keeps what was published and adds the reason; `plan` stands in when nothing was.
    static func afterDisable(reason: String, current: UpscaleStatus?, plan: UpscalePlan) -> UpscaleStatus {
        UpscaleStatus(sourceSize: current?.sourceSize ?? CGSize(width: plan.sourceWidth, height: plan.sourceHeight),
                      mlScale: current.map(\.mlScale) ?? plan.mlScale,
                      targetSize: current?.targetSize ?? CGSize(width: plan.targetWidth, height: plan.targetHeight),
                      degraded: current?.degraded ?? false,
                      scaler: current?.scaler ?? plan.scaler,
                      ewaLanczos: current.map(\.ewaLanczos) ?? plan.ewa,
                      lineArt: current.map(\.lineArt) ?? (plan.scaler == .lineArt ? plan.lineArt : nil),
                      window: current?.window,
                      disabledReason: reason)
    }

    private init(sourceSize: CGSize, mlScale: Float?, targetSize: CGSize, degraded: Bool, scaler: UpscaleScaler,
                 ewaLanczos: EWALanczosSettings?, lineArt: LineArtSettings?, window: CGRect?, disabledReason: String?) {
        self.sourceSize = sourceSize
        self.scaler = scaler
        self.ewaLanczos = ewaLanczos
        self.lineArt = lineArt
        self.window = window
        self.mlScale = mlScale
        self.targetSize = targetSize
        self.degraded = degraded
        self.disabledReason = disabledReason
    }
}

/// Picture processing for an HDR10 title on a display that cannot show all of it (#957), set as
/// `LoadOptions.videoProcessing`. nil (the default) is off.
public struct VideoProcessingOptions: Sendable, Equatable {
    /// The display's peak luminance in nit: highlights above it are rolled off (BT.2390) before the
    /// display gets the picture, and the HDR10 metadata sent with it says this peak, so the display does
    /// not tone map a second time. A title whose source peak is at or below it is not processed.
    public var targetPeakNits: Double

    public init(targetPeakNits: Double) {
        self.targetPeakNits = targetPeakNits
    }
}

/// One stage of the picture processing (`VideoProcessingStatus.stages`).
public enum VideoProcessingStage: String, Sendable, Equatable {
    /// BT.2390 tone map in the PQ domain, from the source peak to `VideoProcessingOptions.targetPeakNits`.
    case toneMap
}

/// What the picture processing is doing for the current session (#957), published as
/// `AetherEngine.activeVideoProcessing` once the first processed frame is delivered, nil otherwise.
public struct VideoProcessingStatus: Sendable, Equatable {
    /// The stages that run on every frame, in order.
    public let stages: [VideoProcessingStage]
    /// The source peak the tone map starts from, in nit.
    public let sourcePeakNits: Double
    /// Which value set `sourcePeakNits`: the mastering display's peak, or MaxCLL when it is lower.
    public let sourcePeak: ToneMapSourcePeak
    /// The peak the picture is mapped to (`VideoProcessingOptions.targetPeakNits`).
    public let targetPeakNits: Double
    /// Set when the processing switched itself off mid-session (repeated failures, a sustained overrun
    /// of the frame budget, or HDR10+ metadata in the stream); frames are then delivered as decoded.
    public let disabledReason: String?

    init(stages: [VideoProcessingStage], sourcePeakNits: Double, sourcePeak: ToneMapSourcePeak,
         targetPeakNits: Double, disabledReason: String? = nil) {
        self.stages = stages
        self.sourcePeakNits = sourcePeakNits
        self.sourcePeak = sourcePeak
        self.targetPeakNits = targetPeakNits
        self.disabledReason = disabledReason
    }

    /// The status of a plan before or without a processed frame.
    init(plan: VideoProcessingPlan, disabledReason: String? = nil) {
        self.init(stages: [.toneMap], sourcePeakNits: plan.curve.sourcePeakNits, sourcePeak: plan.sourcePeak,
                  targetPeakNits: plan.curve.targetPeakNits, disabledReason: disabledReason)
    }

    /// A processed frame publishes what ran (the first one, and one that rebuilt the curve), unless a
    /// disable was already published.
    static func afterProcessedFrame(_ delivered: VideoProcessingStatus, current: VideoProcessingStatus?) -> VideoProcessingStatus {
        if let current, current.disabledReason != nil { return current }
        return delivered
    }

    /// A disable keeps what was published and adds the reason; `plan` stands in when nothing was.
    static func afterDisable(reason: String, current: VideoProcessingStatus?, plan: VideoProcessingPlan)
        -> VideoProcessingStatus {
        let base = current ?? VideoProcessingStatus(plan: plan)
        return VideoProcessingStatus(stages: base.stages, sourcePeakNits: base.sourcePeakNits,
                                     sourcePeak: base.sourcePeak, targetPeakNits: base.targetPeakNits,
                                     disabledReason: reason)
    }
}
