import Foundation
import AetherLibavcodec

/// #853: the load's side of inverse telecine. The decision is made before the display criteria are
/// written, because it changes the rate they ask for (23.976 instead of 29.97), and it is kept for the
/// whole session: every session-preserving rebuild reuses it, so the panel's refresh rate never moves
/// mid-session and the sample is never paid twice.
extension AetherEngine {

    /// The display and picture-stage rate of a load: 4/5 of the stream's rate under inverse telecine.
    nonisolated static func presentationFrameRate(source: Double?, inverseTelecine: Bool) -> Double? {
        guard inverseTelecine else { return source }
        return source.map { $0 * 0.8 }
    }

    /// Why the graph could not run inverse telecine for this stream, or nil when it can. Checked before
    /// the decision, because the decision also picks the display rate: a 23.976 Hz panel fed by a graph
    /// that fell back to 29.97 drops one frame in five.
    nonisolated static func inverseTelecineUnbuildable(rate: DeinterlaceConfig.SourceFrameRate) -> String? {
        if !DeinterlaceFilter.inverseTelecineFiltersLinked { return "no fieldmatch / decimate in the linked FFmpeg build" }
        guard let fps = rate.framesPerSecond else { return "the stream states no frame rate" }
        // The load may have measured 29.97 from packets whose container says something else. `decimate`
        // stamps its frames from the stated rate, so the picture would drift away from the sound.
        if !TelecineCadenceProbe.isNTSCRate(fps) { return "the stream states \(String(format: "%.3f", fps)) fps" }
        return nil
    }

    /// The decision a rebuild inherits. A native session made none (interlaced H.264 plays native while an
    /// AirPlay receiver has it), so the reload back to software samples (AE#1348). Nothing playing: the
    /// parked session's.
    nonisolated static func carriedInverseTelecine(backend: PlaybackBackend, last: Bool, parked: Bool?) -> Bool? {
        switch backend {
        case .none: parked
        case .native: nil
        default: last
        }
    }

    /// AE#1348: whether the session's graph can run `fieldmatch` and `decimate` on the GPU for this
    /// picture. HD film is sampled only then, the CPU filters cost too much of a 1080 frame's time.
    nonisolated static func gpuRunsInverseTelecine(
        options: LoadOptions, probe: Demuxer, geometry: (width: Int32, height: Int32)
    ) -> Bool {
        guard options.deinterlaceMode == .auto, DeinterlaceFilter.hardwareInverseTelecineFiltersLinked,
              DeinterlaceFilter.hasMetalDevice,
              let format = probe.stream(at: probe.videoStreamIndex)?.pointee.codecpar?.pointee.format else {
            return false
        }
        return DeinterlaceFilter.hardwareInverseTelecineAccepts(
            width: geometry.width, height: geometry.height, pixelFormat: format)
    }

    /// Whether this load runs inverse telecine. A rebuild takes its session's decision
    /// (`LoadOptions.inverseTelecineCarryover`); a fresh load reads `LoadOptions.inverseTelecine`
    /// through `TelecineCadenceProbe.gate` and, for `.auto`, samples the source. The sample moves the
    /// probe demuxer and rewinds it to the head, as the #232 probe does.
    func decideInverseTelecine(
        options: LoadOptions,
        probe: Demuxer,
        probeOpened: Bool,
        codecID: AVCodecID,
        fieldOrder: AVFieldOrder,
        frameRate: Double?,
        geometry: (width: Int32, height: Int32),
        interlacedH264TakesSoftware: Bool,
        startPosition: Double?,
        generation gen: UInt64
    ) async throws -> Bool {
        lastInverseTelecineVerdict = nil
        // A reload that hands H.264 to an AirPlay receiver plays native, where nothing matches fields.
        let playsNative = codecID == AV_CODEC_ID_H264 && !interlacedH264TakesSoftware
        if let carried = options.inverseTelecineCarryover {
            guard !playsNative else { return false }
            // Said only when it runs: every reload of every session carries a decision, mostly "off".
            if carried {
                EngineLog.emit("[Deinterlace] inverse telecine on: the decision of the session this reload rebuilds (#853)",
                               category: .swPlayback)
            }
            return carried
        }
        guard probeOpened, probe.videoStreamIndex >= 0 else { return false }
        // An audio-only load shows no picture, so the sample would only delay the first sound.
        guard !options.audioOnly else { return false }
        let gate = TelecineCadenceProbe.gate(
            mode: options.inverseTelecine, isLive: options.isLive, isSeekable: probe.isSourceSeekable,
            codecID: codecID, fieldOrder: fieldOrder, frameRate: frameRate, codedHeight: geometry.height,
            interlacedH264TakesSoftware: interlacedH264TakesSoftware,
            gpuRunsCadence: Self.gpuRunsInverseTelecine(
                options: options, probe: probe, geometry: geometry),
            isBroadcastRecording: probe.isBroadcastRecording)
        // `.force` runs the same sample for its log line alone, where the source can be read twice.
        let forced = gate == .force
        switch gate {
        case .skip(let reason):
            // Said only for a source that could have been a candidate, so a progressive load stays quiet.
            if fieldOrder != AV_FIELD_PROGRESSIVE, fieldOrder != AV_FIELD_UNKNOWN {
                EngineLog.emit("[Deinterlace] inverse telecine off: \(reason) (#853)", category: .swPlayback)
            }
            return false
        case .force:
            break
        case .sample:
            break
        }

        let videoIndex = probe.videoStreamIndex
        let rate = probe.stream(at: videoIndex).map { DeinterlaceConfig.SourceFrameRate(stream: $0) }
            ?? DeinterlaceConfig.SourceFrameRate()
        if let missing = Self.inverseTelecineUnbuildable(rate: rate) {
            EngineLog.emit("[Deinterlace] inverse telecine off: \(missing) (#853)", category: .swPlayback)
            return false
        }
        if forced {
            EngineLog.emit("[Deinterlace] inverse telecine on: LoadOptions.inverseTelecine is .force (#853)",
                           category: .swPlayback)
            guard !options.isLive, probe.isSourceSeekable else { return true }
        }
        let started = DispatchTime.now()
        let verdict = await BlockingWork.detached(priority: .userInitiated) { [probe] in
            let verdict = TelecineCadenceProbe.run(
                demuxer: probe, streamIndex: videoIndex, startSeconds: startPosition, frameRate: rate)
            // The sample consumed packets and the session reuses this demuxer. A rewind that stalls
            // leaves the deinterlacer: the sample says nothing the session can act on.
            guard probe.seekBounded(to: 0, timeout: Self.probeRewindSeekTimeout) else {
                return TelecineCadenceProbe.Verdict.inconclusive(reason: "source did not rewind", verdict.report)
            }
            return verdict
        }.value
        let totalMs = Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)
        if loadGeneration != gen {
            probe.markClosed()
            BlockingWork.detached { [probe] in probe.close() }
            try checkLoadCurrent(gen)
        }
        lastInverseTelecineVerdict = verdict
        EngineLog.emit(
            "[Deinterlace] inverse telecine \(forced ? "forced, the sample says" : verdict.isFilm ? "on:" : "off:") "
            + "\(verdict.label), \(verdict.report.summary), \(totalMs) ms with the rewind (#853)",
            category: .swPlayback)
        EngineLog.emit("[Deinterlace] inverse telecine evidence: \(verdict.report.evidence) (AE#1348)",
                       category: .swPlayback)
        guard forced else { return verdict.isFilm }
        // H.264 that is interlaced by declaration only: the graph would never engage, and the #232 probe
        // may send it native. The display has to keep the source rate then.
        if codecID == AV_CODEC_ID_H264, verdict.report.foundProgressiveFrames {
            EngineLog.emit("[Deinterlace] inverse telecine off after all: the frames are not interlaced (AE#1348)",
                           category: .swPlayback)
            return false
        }
        return true
    }
}
