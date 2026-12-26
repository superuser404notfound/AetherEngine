import Foundation
import CoreMedia
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Picks and builds the audio producer for a renderer host's track: the PCM decode every session had,
/// or one of the Atmos routes (`SoftwareAtmosRoute`). Every way an Atmos route can be unavailable (a
/// stream that is not JOC, an OS without the APAC encoder, a build without the object decoder, a
/// bridge that fails to build) lands on the PCM decode, each logged, so asking for Atmos never costs a
/// session its audio.
///
/// Shared by the software video host and the audio-only host (AE#781), so a TrueHD Atmos or DTS:X
/// track without a picture renders into the same bed as one under a picture.
@MainActor
struct SoftwareAudioProducerFactory {
    var objectAudioRendering: ObjectAudioRendering
    /// The codecs that go to an HDMI receiver as IEC 61937 bursts instead of any decode.
    var bitstreamPassthrough: BitstreamPassthroughPolicy = .off
    /// From `LoadOptions.rendersDTSXObjectAudio`: false keeps DTS on the PCM decode (AE#1060).
    var rendersDTSXObjectAudio: Bool
    var audioShaping: AudioShaping
    var audioBridgeMode: AudioBridgeMode
    /// Sodalite#242: the loudness correction the producer applies, nil for none. The audio-only host
    /// sets it; the video host never has one.
    var normalizationGainDB: Double?
    /// The Profile 7 FEL dual-layer route, only for its E-AC-3 log line.
    var dualLayerRoute: Bool
    var logPrefix: String
    /// The host's stop flag. A stop closes the demuxer, which frees the streams this reads.
    var isStopped: @MainActor () -> Bool
    var atmosPrimerWait: @MainActor () async -> Void
    /// The two route questions, asked on `AudioRouteDescription.decisionQueue` (AE#1287).
    var readRouteFormat: @Sendable () -> SpatialBedFormat = { SpatialBedFormat.forCurrentRoute() }
    var readRouteIsHDMI: @Sendable () -> Bool = { BitstreamOutput.routeIsHDMI }

    func make(
        demuxer dem: Demuxer, streamIndex: Int32, isLive: Bool
    ) async throws -> (producer: any SoftwareAudioProducing, route: SoftwareAtmosRoute) {
        guard let stream = dem.stream(at: streamIndex), let par = stream.pointee.codecpar else {
            throw AudioDecoderError.noCodecParameters
        }
        // The route reads, the look at the stream and the DTS:X verdict run off the main actor, and a stop()
        // can land while they do: it closes the demuxer, which frees the streams `stream` and `par` point
        // into. So does withdrawing a staged next item (AE#1288), which stops no host: it marks the demuxer
        // closed on the main actor first. After every suspension nothing below touches the streams until this
        // has passed.
        func stillLive() throws {
            if isStopped() || Task.isCancelled || dem.isCloseRequested { throw CancellationError() }
        }
        if !isLive, let codec = bitstreamPassthrough.codec(for: par.pointee.codec_id, profile: par.pointee.profile,
                                                                  sampleRate: Int(par.pointee.sample_rate)) {
            // The engine's policy already ruled on Continuous Audio; a read here could still see the MAT
            // detour's link.
            let routeIsHDMI = await AudioRouteDescription.readOffMain(readRouteIsHDMI)
            try stillLive()
            if !routeIsHDMI {
                EngineLog.emit("\(logPrefix) audio: bitstream passthrough asked for, but the route is not HDMI; "
                               + "decoding", category: .swPlayback)
            } else {
                do {
                    let producer = try SoftwareBitstreamPassthrough(
                        stream: stream, codec: codec, ignoresDialnorm: bitstreamPassthrough.ignoresDialnorm)
                    EngineLog.emit("\(logPrefix) audio: \(codec) goes to the receiver as IEC 61937 at "
                                   + "\(producer.outputSampleRate) Hz", category: .swPlayback)
                    return (producer, .bitstream(sampleRate: producer.outputSampleRate))
                } catch {
                    EngineLog.emit("\(logPrefix) audio: bitstream passthrough unavailable (\(error))",
                                   category: .swPlayback)
                }
            }
        }
        let rendering = HLSVideoEngine.objectAudioRendering(
            objectAudioRendering, codecID: par.pointee.codec_id, rendersDTSX: rendersDTSXObjectAudio)
        if rendering != objectAudioRendering, !isLive {
            EngineLog.emit("\(logPrefix) audio: DTS:X rendering is off for this load (rendersDTSXObjectAudio false)",
                           category: .swPlayback)
        }
        let shapes = audioShaping.isActive(forSourceChannels: par.pointee.ch_layout.nb_channels)
        func pcm() throws -> (producer: any SoftwareAudioProducing, route: SoftwareAtmosRoute) {
            let decoder = AudioDecoder()
            decoder.shaping = audioShaping
            decoder.bridgeMode = audioBridgeMode
            decoder.normalizationGainDB = normalizationGainDB
            try decoder.open(stream: stream)
            return (decoder, .pcm)
        }
        // Binaural on its own lets TrueHD Atmos and DTS:X keep the object render, whose bed then goes
        // binaural with its heights. Every other codec, and any other shaping, takes the PCM decode.
        let binauralObjects = audioShaping.isBinauralOnly && rendering != .off && !isLive
            && (par.pointee.codec_id == AV_CODEC_ID_TRUEHD || par.pointee.codec_id == AV_CODEC_ID_DTS)
        // Shaping without a cap or binaural runs on a rendered or system-decoded bed, heights kept, so
        // these codecs still try their object route below.
        let shapedObjects = audioShaping.shapesBedInPlace && rendering != .off && !isLive
            && [AV_CODEC_ID_TRUEHD, AV_CODEC_ID_DTS, AV_CODEC_ID_EAC3].contains(par.pointee.codec_id)
        if shapes, !binauralObjects, !shapedObjects {
            EngineLog.emit("\(logPrefix) audio: AE#923 shaping (\(audioShaping.summary)) keeps the track on the PCM decode",
                           category: .swPlayback)
            return try pcm()
        }
        // Sodalite#242 on the audio-only host: no E-AC-3 Atmos route applies a loudness gain, and the PCM
        // decode does. The JOC objects give way, as they do to a shaping that needs the PCM decode, and the
        // track plays as the 5.1 core it did before AE#781.
        if normalizationGainDB != nil, rendering != .off, !isLive, par.pointee.codec_id == AV_CODEC_ID_EAC3 {
            EngineLog.emit("\(logPrefix) audio: Sodalite#242 loudness gain keeps E-AC-3 on the PCM decode",
                           category: .swPlayback)
            return try pcm()
        }
        guard rendering != .off, !isLive else {
            if let note = SoftwarePlaybackHost.eac3PCMRouteNote(
                codecID: par.pointee.codec_id, rendering: rendering, isLive: isLive,
                dualLayerRoute: dualLayerRoute) {
                EngineLog.emit(note, category: .swPlayback)
            }
            return try pcm()
        }

        // The look happens before the resume seek on purpose: JOC is a property of the stream, the
        // first packets are enough to read it, and a peek at the start of the file does not depend on
        // where a resume lands (which, on a remote source, may be far from anything cached).
        var probe: SoftwareEAC3Passthrough.Probe = .notEAC3
        if par.pointee.codec_id == AV_CODEC_ID_EAC3 {
            probe = await BlockingWork.detached(priority: .userInitiated) {
                SoftwarePlaybackHost.firstEAC3Entry(demuxer: dem, streamIndex: streamIndex)
            }.value
            try stillLive()
        }
        // #838 on this host: a TrueHD track the probe never decoded a frame of keeps an unknown
        // profile, which reads as "not Atmos" to the route; its own major sync says whether it is.
        // Peeked at the head of the file like the JOC check, and only when rendering is asked for.
        if HLSVideoEngine.needsTrueHDMajorSyncVerdict(
            codecID: par.pointee.codec_id, profile: par.pointee.profile, rendering: rendering) {
            let peek = await BlockingWork.detached(priority: .userInitiated) {
                HLSVideoEngine.trueHDMajorSyncVerdict(demuxer: dem, streamIndex: streamIndex)
            }.value
            try stillLive()
            if peek.isAtmos == true { par.pointee.profile = AV_PROFILE_TRUEHD_ATMOS }
            EngineLog.emit("\(logPrefix) audio: \(peek.summary)", category: .swPlayback)
        }
        let joc = probe.entry
        let route = await SpatialBedFormat.resolve(read: readRouteFormat) { format in
            SoftwareAtmosRoute.route(
                codecID: par.pointee.codec_id, profile: par.pointee.profile,
                sampleRate: par.pointee.sample_rate, channels: par.pointee.ch_layout.nb_channels,
                framesPerPacket: par.pointee.frame_size, isLive: isLive,
                rendering: rendering, confirmedJOC: joc?.carriesJOC == true,
                shapesBed: audioShaping.shapesBedInPlace, routeFormat: format)
        }
        try stillLive()
        switch route {
        case .pcm:
            if par.pointee.codec_id == AV_CODEC_ID_EAC3 {
                EngineLog.emit("\(logPrefix) audio: E-AC-3 stays PCM (\(probe.pcmReason(channels: par.pointee.ch_layout.nb_channels)))",
                               category: .swPlayback)
            } else if let reason = SoftwareAtmosRoute.apacRefusal(
                codecID: par.pointee.codec_id, profile: par.pointee.profile,
                sampleRate: par.pointee.sample_rate, rendering: rendering) {
                EngineLog.emit("\(logPrefix) audio: stays PCM (\(reason))", category: .swPlayback)
            }
            return try pcm()
        case .compressedEAC3JOC:
            guard let joc else { return try pcm() }
            if shapes {
                // The renderer decodes this one itself, so nothing could shape it.
                EngineLog.emit("\(logPrefix) audio: AE#923 shaping (\(audioShaping.summary)) keeps E-AC-3 JOC on the PCM "
                               + "decode: the compressed hand-off has no PCM to shape", category: .swPlayback)
                return try pcm()
            }
            do {
                let producer = try SoftwareEAC3Passthrough(stream: stream, formatDescription: joc.formatDescription)
                // The registration takes a moment; it runs while the rest of the load does.
                AtmosDecoderPrimer.shared.begin()
                EngineLog.emit("\(logPrefix) audio: E-AC-3 JOC goes to the renderer compressed (Atmos decode)",
                               category: .swPlayback)
                return (producer, route)
            } catch {
                EngineLog.emit("\(logPrefix) audio: E-AC-3 JOC passthrough unavailable (\(error)); PCM decode",
                               category: .swPlayback)
                return try pcm()
            }
        case .decodedEAC3JOC(let layout):
            guard let joc else { return try pcm() }
            #if !os(tvOS)
            // iOS and macOS open `ec+3` only once the Atmos decoder is registered; once per process.
            await atmosPrimerWait()
            try stillLive()
            #endif
            do {
                // Opened at once on tvOS: the system decoder reads the objects there without the
                // registration (measured), which still runs so a later session or a route change finds it done.
                AtmosDecoderPrimer.shared.begin()
                let producer = try SoftwareEAC3AtmosDecoder(
                    stream: stream, entry: joc, layout: layout,
                    shaping: audioShaping.shapesBedInPlace ? audioShaping : nil)
                EngineLog.emit("\(logPrefix) audio: E-AC-3 JOC decoded by the system into \(layout.rawValue) as PCM for the renderer",
                               category: .swPlayback)
                return (producer, route)
            } catch {
                // The PCM decode, not the compressed hand-off: on this platform that plays silent.
                EngineLog.emit("\(logPrefix) audio: E-AC-3 JOC system decode unavailable (\(error)); PCM decode",
                               category: .swPlayback)
                return try pcm()
            }
        case .apac(let layout), .pcmBed(let layout):
            guard #available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *) else { return try pcm() }
            let format: SpatialBedFormat = route == .pcmBed(layout) ? .lpcm : .apac
            let producer = await makeAPACProducer(
                demuxer: dem, stream: stream, streamIndex: streamIndex, layout: layout, format: format,
                binaural: binauralObjects, shaping: shapedObjects ? audioShaping : nil)
            if let settled = try SoftwarePlaybackHost.settleAPACProducer(
                producer, stopped: isStopped() || Task.isCancelled || dem.isCloseRequested) {
                return (settled, binauralObjects ? .binauralBed(layout) : route)
            }
            return try pcm()
        case .binauralBed, .bitstream:
            // `route` never returns either: the case above turns a rendered bed into a binaural one, and
            // the bitstream route is picked before `route` runs.
            return try pcm()
        }
    }

#if TrueHDObjectAudio || DTSXObjectAudio
    @available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *)
    private func makeAPACProducer(
        demuxer dem: Demuxer, stream: UnsafeMutablePointer<AVStream>, streamIndex: Int32,
        layout: SpatialSpeakerLayout, format: SpatialBedFormat, binaural: Bool, shaping: AudioShaping?
    ) async -> (any SoftwareAudioProducing)? {
        // `nil` after a stop() is as good as any other nil: the caller checks the stop before it
        // touches the stream again. Nothing here reads `stream` once the verdict has been awaited
        // without checking first.
        let par = stream.pointee.codecpar.pointee
        guard let source = HLSVideoEngine.objectAudioSource(codecID: par.codec_id, profile: par.profile) else { return nil }
        let decoder: ObjectAudioDecoding
        do {
            switch source {
            case .trueHDAtmos:
                #if TrueHDObjectAudio
                decoder = try TrueHDObjectAudioDecoder()
                #else
                EngineLog.emit("\(logPrefix) audio: built without the TrueHDObjectAudio trait; PCM decode", category: .swPlayback)
                return nil
                #endif
            case .dtsHDMasterAudio:
                #if DTSXObjectAudio
                let dtsx = try DTSXObjectAudioDecoder()
                // The detached task is the only user of the decoder until it returns.
                nonisolated(unsafe) let verdictDecoder = dtsx
                let verdict = await BlockingWork.detached(priority: .userInitiated) {
                    HLSVideoEngine.dtsxVerdict(decoder: verdictDecoder, demuxer: dem, streamIndex: streamIndex)
                }.value
                guard !isStopped(), !Task.isCancelled, !dem.isCloseRequested else { return nil }
                guard case .renders(let presentation) = verdict else {
                    EngineLog.emit("\(logPrefix) audio: DTS-HD MA track is not DTS:X this build renders; PCM decode",
                                   category: .swPlayback)
                    return nil
                }
                EngineLog.emit("\(logPrefix) audio: DTS-HD MA track is DTS:X \(presentation)", category: .swPlayback)
                dtsx.reset()
                decoder = dtsx
                #else
                EngineLog.emit("\(logPrefix) audio: built without the DTSXObjectAudio trait; PCM decode", category: .swPlayback)
                return nil
                #endif
            }
            let bridge = try SpatialAudioBridge(
                srcTimeBase: stream.pointee.time_base, layout: layout, decoder: decoder, format: format,
                binaural: binaural, shaping: shaping)
            bridge.normalizationGainDB = normalizationGainDB
            let prefix = logPrefix
            bridge.onDecoderProducedNothing = { stats in
                EngineLog.emit("\(prefix) ERROR: \(source.name) object decoder produced nothing: \(stats.summary)",
                               category: .swPlayback)
            }
            EngineLog.emit("\(logPrefix) audio: \(source.name) rendered into \(layout.rawValue) as "
                           + (binaural ? "binaural stereo PCM" : format == .lpcm ? "PCM" : "APAC") + " for the renderer"
                           + (bridge.shapesBed ? ", AE#923 shaped on the bed (\(shaping?.summary ?? ""))" : "")
                           + (normalizationGainDB.map { String(format: ", Sodalite#242 gain %+.1f dB on the bed", $0) } ?? ""),
                           category: .swPlayback)
            return SoftwareAPACProducer(bridge: bridge, stream: stream)
        } catch {
            EngineLog.emit("\(logPrefix) audio: \(source.name) APAC route unavailable (\(error)); PCM decode",
                           category: .swPlayback)
            return nil
        }
    }

#else
    @available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *)
    private func makeAPACProducer(
        demuxer dem: Demuxer, stream: UnsafeMutablePointer<AVStream>, streamIndex: Int32,
        layout: SpatialSpeakerLayout, format: SpatialBedFormat, binaural: Bool, shaping: AudioShaping?
    ) async -> (any SoftwareAudioProducing)? {
        EngineLog.emit("\(logPrefix) audio: built without an object-audio trait; PCM decode", category: .swPlayback)
        return nil
    }
#endif
}
