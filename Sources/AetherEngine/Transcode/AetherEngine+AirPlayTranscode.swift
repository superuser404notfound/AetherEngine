import Foundation

// The transcode route's receiver ladder. Nothing in the public API says what an AirPlay receiver
// decodes, so the route offers HEVC first and watches the clock: a receiver that takes the playlist and
// its segments and still shows nothing in `airPlayTranscodeStartSeconds` has refused the codec. That is
// remembered for the receiver and the route is decided again: H.264 for an SDR source, and below that
// the route the routing chose without a transcode, where the host tells the viewer the picture stays
// on the device.
extension AetherEngine {

    /// How long a receiver has to start a transcode session. The playlist ladder (#227) runs inside
    /// it: up to `airPlayProgressWatchdogSeconds` on the master, then the media playlist.
    static let airPlayTranscodeStartSeconds: Double = 20

    @MainActor
    func armAirPlayTranscodeWatchdog(gen: UInt64) {
        airPlayTranscodeWatchdog?.cancel()
        airPlayTranscodeWatchdog = nil
        guard airPlayActive, let codec = sessionVideoTranscodeCodec, !loadedOptions.isLive else { return }
        let baseline = currentTime
        airPlayTranscodeWatchdog = Task { @MainActor [weak self] in
            let armedAt = DispatchTime.now().uptimeNanoseconds
            while true {
                try? await Task.sleep(nanoseconds: UInt64(AetherEngine.airPlayProgressPollSeconds * 1_000_000_000))
                guard let self, !Task.isCancelled, self.loadGeneration == gen, self.airPlayActive,
                      self.sessionVideoTranscodeCodec == codec, let host = self.nativeHost else { return }
                // A paused session gives no verdict, for the reason the playlist watchdog gives.
                guard host.transportIntentIsPlaying else { return }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - armedAt) / 1e9
                switch AirPlayTranscodeDecision.receiverStart(
                    elapsed: elapsed, clockAdvanced: self.currentTime - baseline,
                    deadline: AetherEngine.airPlayTranscodeStartSeconds) {
                case .keepWatching:
                    continue
                case .started:
                    return
                case .refused:
                    self.handleRefusedAirPlayTranscode(codec: codec, elapsed: elapsed)
                    return
                }
            }
        }
    }

    /// A URL source reloads by itself, which decides the route again. A custom source keeps its route
    /// until the host's next load, so it asks for one through `airPlayRouteAwaitsLoad`.
    @MainActor
    private func handleRefusedAirPlayTranscode(codec: VideoTranscodeCodec, elapsed: Double) {
        guard let receiverUID = Self.currentAirPlayReceiverUID() else { return }
        airPlayReceiversRefusingTranscode[receiverUID] = AirPlayTranscodeDecision.refusals(
            airPlayReceiversRefusingTranscode[receiverUID] ?? .init(), afterRefusing: codec)
        EngineLog.emit(
            "[AirPlay] receiver did not start the \(codec.rawValue) transcode in "
            + "\(String(format: "%.1f", elapsed))s; remembered for this receiver, deciding the route again",
            category: .session)
        guard interlaceRouteReopensAtPosition else {
            airPlayTranscodeRefusalAwaitsLoad = true
            recomputeAirPlayRouteAwaitsLoad()
            return
        }
        Task {
            do {
                try await reloadAtCurrentPosition()
            } catch {
                EngineLog.emit("[AirPlay] transcode route reload failed: \(error)", category: .engine)
            }
        }
    }
}
