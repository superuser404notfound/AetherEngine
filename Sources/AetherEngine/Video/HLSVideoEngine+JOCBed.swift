import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

extension HLSVideoEngine {

    /// The bed a shaped E-AC-3 JOC track is decoded into on the AVPlayer route, or nil when that route is
    /// not taken: a shaping that does not run on the bed, object rendering off, live, or a route that takes
    /// APAC (AirPlay). The one rule both this builder and `AetherEngine.needsAtmosDecoderBeforeLoad` ask.
    nonisolated static func jocBedLayout(shaping: AudioShaping, rendering: ObjectAudioRendering, isLive: Bool,
                                         routeFormat: @autoclosure () -> SpatialBedFormat) -> SpatialSpeakerLayout? {
        guard shaping.shapesBedInPlace, !isLive, let layout = rendering.layout,
              rendering.bedFormat(routeFormat: routeFormat()) == .lpcm else { return nil }
        return layout
    }

    /// AE#923: E-AC-3 JOC under shaping, rendered by the system's Atmos decoder into the speaker bed and
    /// shaped there (`EAC3JOCBedBridge`), so night mode or a dialogue lift keeps the objects. nil keeps
    /// the channel bridge, which plays the 5.1 core: no shaping that runs on a bed, no object rendering
    /// asked for, a live session, a route that takes APAC, or a decoder the system does not open.
    func buildJOCBedProducerIfEligible(
        audioStream: UnsafeMutablePointer<AVStream>,
        audioDemuxer: Demuxer,
        sourceAudioStreamIndex: Int32,
        audioHLSCodecs: inout String?,
        audioLanguage: String?
    ) -> HLSSegmentProducer? {
        let par = audioStream.pointee.codecpar.pointee
        guard par.codec_id == AV_CODEC_ID_EAC3 else { return nil }
        guard let layout = Self.jocBedLayout(shaping: audioShaping, rendering: objectAudioRendering(for: par.codec_id),
                                             isLive: isLiveSession, routeFormat: SpatialBedFormat.forCurrentRoute()) else {
            EngineLog.emit("[HLSVideoEngine] AE#923 E-AC-3 under shaping stays on the channel bridge (5.1 core): "
                           + "object rendering off, a live session, or an APAC route", category: .session)
            return nil
        }
        // tvOS opens `ec+3` without registering the Atmos decoder first (measured). iOS and macOS open it only
        // once it is registered, which `loadNative` waits for; a session built without that keeps the bridge.
        if !SoftwareAtmosRoute.decodesJOCOnThisPlatform, !AtmosDecoderPrimer.isRegistered {
            EngineLog.emit("[HLSVideoEngine] AE#923 E-AC-3 JOC under shaping: the Atmos decoder is not registered "
                           + "in this process yet, so the channel bridge plays the 5.1 core", category: .session)
            return nil
        }
        let probe = SoftwarePlaybackHost.firstEAC3Entry(demuxer: audioDemuxer, streamIndex: sourceAudioStreamIndex)
        guard let entry = probe.entry, entry.carriesJOC else {
            EngineLog.emit("[HLSVideoEngine] AE#923 E-AC-3 under shaping stays on the channel bridge "
                           + "(\(probe.pcmReason(channels: par.ch_layout.nb_channels)))", category: .session)
            return nil
        }
        let bridge: EAC3JOCBedBridge
        do {
            bridge = try EAC3JOCBedBridge(stream: audioStream, entry: entry, layout: layout, shaping: audioShaping)
        } catch {
            EngineLog.emit("[HLSVideoEngine] AE#923 E-AC-3 JOC system decode unavailable (\(error)); "
                           + "the channel bridge plays the 5.1 core", category: .session)
            return nil
        }
        guard let cp = bridge.encoderCodecpar else {
            bridge.close()
            return nil
        }
        savedAudioConfig = HLSSegmentProducer.AudioConfig(
            codecpar: cp,
            timeBase: bridge.encoderTimeBase,
            sourceStreamIndex: sourceAudioStreamIndex,
            inputTimeBase: bridge.encoderTimeBase,
            sourceTimeBase: audioStream.pointee.time_base,
            bridge: bridge,
            language: audioLanguage
        )
        audioBridge = bridge
        if sideAudioDemuxer == nil {
            let streamIndex = sourceAudioStreamIndex
            bridge.onDecoderProducedNothing = { [weak self] stats in
                self?.handleBridgeDecodedNothing(streamIndex: streamIndex, summary: stats.summary)
            }
        }
        do {
            let producer = try makeProducer(baseIndex: initialProducerBaseIndex)
            audioHLSCodecs = bridge.hlsCodecs
            audioPipelineDescription = "EAC3 Atmos → PCM \(layout.rawValue)" + (bridge.shapesBed ? " (shaped)" : "")
            audioDelivery = .bridged
            audioIsRenderedBed = true
            audioShapingApplied = bridge.shapesBed
            EngineLog.emit(
                "[HLSVideoEngine] AE#923 E-AC-3 JOC decoded by the system into \(layout.rawValue), delivered as "
                + "\(bridge.hlsCodecs) (lossless 24-bit PCM)"
                + ", shaped on the bed (\(audioShaping.summary))",
                category: .session)
            return producer
        } catch {
            EngineLog.emit("[HLSVideoEngine] AE#923 E-AC-3 JOC PCM producer header write failed (\(error)); "
                           + "keeping the channel bridge", category: .session)
            savedAudioConfig = nil
            audioBridge = nil
            bridge.close()
            return nil
        }
    }
}
