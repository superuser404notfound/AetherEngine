import Foundation
import AetherLibavcodec

/// Which host an audio-only source plays on.
enum AudioOnlyHostKind: Equatable, Sendable {
    case avPlayer
    case ffmpeg
}

/// The outcome of the audio-only routing checks for one opened source.
struct AudioOnlyRouteDecision: Equatable, Sendable {
    var useNativeAudio: Bool
    /// The bitstream passthrough policy takes the track to the receiver as IEC 61937 bursts, which only
    /// the FFmpeg host can send.
    var passthroughTakesFFmpeg: Bool
    /// `passthroughTakesFFmpeg`, or a transport tvOS has not been asked about could still make it so
    /// (`BitstreamPassthroughPolicy.mightSend`). A load has always asked, so there the two agree.
    var mightSendBitstream: Bool
    /// True only when the host's software preference decided the route (AVPlayer otherwise).
    var hostAskedSoftware: Bool
    /// The suffix of the "audio dispatch" log line, after the codec and host.
    var dispatchLogNote: String
    var audioCodecID: AVCodecID

    var hostKind: AudioOnlyHostKind { useNativeAudio ? .avPlayer : .ffmpeg }
}

extension AetherEngine {
    /// Decides AVPlayer or FFmpeg for an audio-only source. Reads nothing from the engine, so a
    /// preload can call it on a demuxer it opened for another URL. `bitstreamPassthrough` is the engine's
    /// `bitstreamPolicy`, read after the load's Continuous Audio and transport checks.
    nonisolated static func audioOnlyRoute(
        probe: Demuxer?,
        probeOpened: Bool,
        streamIndex: Int32,
        isCustomSource: Bool,
        url: URL,
        preferred: DecodePath,
        bitstreamPassthrough: BitstreamPassthroughPolicy
    ) -> AudioOnlyRouteDecision {
        let opened = probeOpened ? probe : nil
        let stream = opened.flatMap { streamIndex >= 0 ? $0.stream(at: streamIndex) : nil }
        // Custom sources always use FFmpeg (AVPlayer can't consume a custom demuxer).
        let audioCodecID: AVCodecID = stream?.pointee.codecpar.pointee.codec_id ?? AV_CODEC_ID_NONE
        // AE#764: AVPlayer reads the source's own STREAMINFO here, so a FLAC with blocks under
        // CoreMedia's floor goes to libavcodec rather than failing to open.
        let flacBlocksTooSmall = stream.map {
            FLACStreamInfo.coreMediaRejectsSource(UnsafePointer($0.pointee.codecpar))
        } ?? false
        let flacSeeksMisplaced = coreMediaMisplacesSeeks(
            codecID: audioCodecID, containerFormatName: opened?.containerFormatName)
        // AE#1047: an AAC whose layout lives in a PCE opens on AVPlayer and ends at 0 s.
        let aacLayoutInPCE = stream.map {
            AACAudioSpecificConfig.coreMediaRejects(UnsafePointer($0.pointee.codecpar))
        } ?? false
        let containerUnreadable = !avPlayerReadsAudioContainer(opened?.containerFormatName)
        // AE#1196: AVPlayer would fetch this URL itself, and follow a redirect, without the
        // host's proxy configurations.
        let proxied = !isCustomSource && EngineNetwork.keepsFromAVPlayer(url)
        // AE#946: AVPlayer times every fixed-blocksize FLAC frame by STREAMINFO's max_blocksize, so a
        // stream whose frames are smaller runs its clock past the real length or fails. Peeked only
        // when AVPlayer would otherwise get the stream.
        let flacFrameBlockSize: UInt16? = audioCodecID == AV_CODEC_ID_FLAC
            && audioOnlyUsesAVPlayer(
                codecID: audioCodecID, isCustomSource: isCustomSource,
                flacBlocksTooSmall: flacBlocksTooSmall, flacFramesMistimed: false,
                flacSeeksMisplaced: flacSeeksMisplaced, containerUnreadable: containerUnreadable,
                proxied: proxied, preferred: preferred)
            ? opened.flatMap { firstFLACFrameBlockSize(demuxer: $0, streamIndex: streamIndex) }
            : nil
        let flacDeclaredMax = stream.flatMap { FLACStreamInfo.blockSizes(UnsafePointer($0.pointee.codecpar))?.max }
        let flacFramesMistimed = flacFrameBlockSize.map { size in
            stream.map {
                FLACStreamInfo.coreMediaMistimesFrames(UnsafePointer($0.pointee.codecpar), frameBlockSize: size)
            } ?? false
        } ?? false
        // AVPlayer decodes; only the FFmpeg host can hand the receiver the undecoded stream.
        let par = stream?.pointee.codecpar
        let profile = par?.pointee.profile ?? AV_PROFILE_UNKNOWN
        let sampleRate = Int(par?.pointee.sample_rate ?? 0)
        let passthroughTakesFFmpeg = bitstreamPassthrough.codec(
            for: audioCodecID, profile: profile, sampleRate: sampleRate) != nil
        let useNativeAudio = !passthroughTakesFFmpeg && audioOnlyUsesAVPlayer(
            codecID: audioCodecID, isCustomSource: isCustomSource,
            flacBlocksTooSmall: flacBlocksTooSmall, flacFramesMistimed: flacFramesMistimed,
            flacSeeksMisplaced: flacSeeksMisplaced, aacLayoutInPCE: aacLayoutInPCE,
            containerUnreadable: containerUnreadable, proxied: proxied,
            preferred: preferred)
        // Named only when it decided the route (AVPlayer otherwise), so a host can tell its
        // preference arrived.
        let hostAskedSoftware = !useNativeAudio && !passthroughTakesFFmpeg && audioOnlyUsesAVPlayer(
            codecID: audioCodecID, isCustomSource: isCustomSource,
            flacBlocksTooSmall: flacBlocksTooSmall, flacFramesMistimed: flacFramesMistimed,
            flacSeeksMisplaced: flacSeeksMisplaced, aacLayoutInPCE: aacLayoutInPCE,
            containerUnreadable: containerUnreadable, proxied: proxied, preferred: .automatic)
        let mistimedNote = flacFramesMistimed
            ? " (FLAC frames carry \(flacFrameBlockSize ?? 0) samples, STREAMINFO declares \(flacDeclaredMax ?? 0), AE#946)"
            : ""
        let note = "\(flacBlocksTooSmall ? " (FLAC min_blocksize below CoreMedia's floor)" : "")\(mistimedNote)\(flacSeeksMisplaced ? " (raw FLAC, CoreMedia misplaces its seeks, AE#946)" : "")\(aacLayoutInPCE ? " (AAC layout in a PCE, CoreMedia refuses it, AE#1047)" : "")\(containerUnreadable && avPlayerCanDecodeAudio(audioCodecID) ? " (container \(opened?.containerFormatName ?? "?") is not one AVPlayer opens)" : "")\(proxied && avPlayerCanDecodeAudio(audioCodecID) ? " (host behind EngineNetwork.proxyConfigurations, AE#1196)" : "")\(hostAskedSoftware ? " (host asked for the software path, #461)" : "")\(passthroughTakesFFmpeg ? " (bitstream passthrough)" : "")"
        return AudioOnlyRouteDecision(
            useNativeAudio: useNativeAudio, passthroughTakesFFmpeg: passthroughTakesFFmpeg,
            mightSendBitstream: passthroughTakesFFmpeg
                || bitstreamPassthrough.mightSend(audioCodecID, profile: profile, sampleRate: sampleRate),
            hostAskedSoftware: hostAskedSoftware,
            dispatchLogNote: note, audioCodecID: audioCodecID)
    }
}
