import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

extension HLSVideoEngine {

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
        guard audioShaping.shapesBedInPlace, par.codec_id == AV_CODEC_ID_EAC3 else { return nil }
        let rendering = objectAudioRendering(for: par.codec_id)
        guard let layout = rendering.layout else {
            EngineLog.emit("[HLSVideoEngine] AE#923 E-AC-3 JOC under shaping with objectAudioRendering off: "
                           + "the channel bridge plays the 5.1 core", category: .session)
            return nil
        }
        guard !isLiveSession else { return nil }
        // tvOS opens `ec+3` without registering the Atmos decoder first (measured). Elsewhere the
        // registration has to run before the open, which a load cannot wait for here; those keep the channel bridge.
        guard SoftwareAtmosRoute.decodesJOCOnThisPlatform else {
            EngineLog.emit("[HLSVideoEngine] AE#923 E-AC-3 JOC under shaping decodes as the 5.1 core on this "
                           + "platform (the system bed decode is tvOS only)", category: .session)
            return nil
        }
        guard rendering.bedFormat(routeFormat: SpatialBedFormat.forCurrentRoute()) == .lpcm else {
            EngineLog.emit("[HLSVideoEngine] AE#923 E-AC-3 JOC under shaping on an APAC route: the channel bridge "
                           + "plays the 5.1 core", category: .session)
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
