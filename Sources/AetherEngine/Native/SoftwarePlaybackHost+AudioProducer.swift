import Foundation
import CoreMedia
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

extension SoftwarePlaybackHost {

    /// Picks and builds the audio producer for the session's track (`SoftwareAudioProducerFactory`).
    func makeAudioProducer(
        demuxer dem: Demuxer, streamIndex: Int32, isLive: Bool
    ) async throws -> (producer: any SoftwareAudioProducing, route: SoftwareAtmosRoute) {
        try await SoftwareAudioProducerFactory(
            objectAudioRendering: objectAudioRendering,
            bitstreamPassthrough: bitstreamPassthrough,
            bitstreamOverflow: bitstreamOverflow,
            rendersDTSXObjectAudio: rendersDTSXObjectAudio,
            audioShaping: audioShaping,
            audioBridgeMode: audioBridgeMode,
            normalizationGainDB: nil,
            dualLayerRoute: decodesDualLayer,
            logPrefix: "[SWHost]",
            isStopped: { [weak self] in self?.stopRequested ?? true },
            atmosPrimerWait: atmosPrimerWait
        ).make(demuxer: dem, streamIndex: streamIndex, isLive: isLive)
    }

    /// The route line for an E-AC-3 track on the Profile 7 FEL dual-layer route when nothing asks for the
    /// objects: the track is decoded to PCM, so a JOC (Atmos) track plays as its channel bed. nil for any
    /// other codec or route, and when the object path ran (it logs its own verdict). `makeAudioProducer`
    /// runs once per session, which makes this one line per session.
    nonisolated static func eac3PCMRouteNote(
        codecID: AVCodecID, rendering: ObjectAudioRendering, isLive: Bool, dualLayerRoute: Bool
    ) -> String? {
        guard dualLayerRoute, codecID == AV_CODEC_ID_EAC3, rendering == .off || isLive else { return nil }
        let why = isLive ? "live source" : "objectAudioRendering off"
        return "[SWHost] audio: E-AC-3 on the dual-layer route is decoded to PCM (\(why)); "
            + "a JOC (Atmos) track plays as its channel bed, without the objects"
    }

    /// What the APAC route does with `makeAPACProducer`'s answer. A stop() that landed during the
    /// verdict await makes the answer nil on purpose, and the PCM decode the caller falls back to on
    /// a nil would open a stream the closing demuxer has freed: so a stop is checked before either,
    /// and a producer that was built is closed. nil (no stop) is the plain "use the PCM decode".
    nonisolated static func settleAPACProducer(
        _ producer: (any SoftwareAudioProducing)?, stopped: Bool
    ) throws -> (any SoftwareAudioProducing)? {
        if stopped {
            producer?.close()
            throw CancellationError()
        }
        return producer
    }

    /// The format entry of the stream's E-AC-3 packets, looked at without consuming them. The box is
    /// built from the first audio packet and, if that fails, from the next few: one malformed access
    /// unit at the head of a file must not decide the whole session's audio.
    nonisolated static func firstEAC3Entry(
        demuxer: Demuxer, streamIndex: Int32
    ) -> SoftwareEAC3Passthrough.Probe {
        var result: SoftwareEAC3Passthrough.Probe = .noAudioPacket
        var heldBytes = 0
        var attempts = 0
        var budgetHit = false
        try? demuxer.peekPackets(maxPackets: SoftwareAtmosRoute.jocPeekPacketBudget) { packet in
            heldBytes += Int(max(packet.pointee.size, 0))
            if heldBytes > SoftwareAtmosRoute.jocPeekByteBudget { budgetHit = true; return true }
            guard packet.pointee.stream_index == streamIndex, packet.pointee.size > 0 else { return false }
            attempts += 1
            // The stream is read only inside `withStream`, which close() waits out, and the result is
            // plain values: a stop() that closes the demuxer cannot free what is read here, and
            // nothing keeps a pointer into the stream afterwards. A closed demuxer has no stream.
            let entry = demuxer.withStream(at: streamIndex) { stream -> SoftwareEAC3Passthrough.Entry? in
                guard let par = stream.pointee.codecpar else { return nil }
                return SoftwareEAC3Passthrough.entry(codecpar: par, packet: packet)
            } ?? nil
            if let entry {
                result = .found(entry)
                return true
            }
            result = .dec3BuildFailed
            return attempts >= SoftwareAtmosRoute.jocBoxAttempts
        }
        if case .noAudioPacket = result, budgetHit { return .budgetExhausted }
        return result
    }

}
