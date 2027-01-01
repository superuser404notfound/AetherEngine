import Foundation

// The transcode route's receiver ladder. Nothing in the public API says what an AirPlay receiver
// decodes, so the route offers HEVC first and watches the clock: a receiver that takes the playlist and
// its segments and still shows nothing in `airPlayTranscodeStartSeconds` has refused the codec. That is
// remembered for the receiver (`AirPlayTranscodeDecision.RefusalBook`: a first refusal lapses, a start
// takes it away) and the route is decided again: H.264 for an SDR source, and below that the software
// host, where the host tells the viewer the picture stays on the device.
extension AetherEngine {

    /// How long a receiver has to start a transcode session. The playlist ladder (#227) runs inside
    /// it: up to `airPlayProgressWatchdogSeconds` on the master, then the media playlist.
    static let airPlayTranscodeStartSeconds: Double = 20

    nonisolated static func monotonicSeconds() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1e9
    }

    /// The codec a rebuild keeps encoding to, nil when the transcode route no longer applies.
    nonisolated static func transcodeCarriedByRebuild(sessionCodec: VideoTranscodeCodec?, optionOn: Bool,
                                                      preferenceRoutesSoftware: Bool,
                                                      receiverRefusesCodec: Bool) -> VideoTranscodeCodec? {
        guard let sessionCodec, optionOn, !preferenceRoutesSoftware, !receiverRefusesCodec else { return nil }
        return sessionCodec
    }

    /// The receiver answer a rebuild (an audio switch) keeps. A session on the route keeps it with the
    /// codec. One that loaded without a receiver keeps it too, or it would not follow one picked later;
    /// not across a disc title switch, which is another source.
    nonisolated static func transcodeReceiverAnswerCarriedByRebuild(
        answer: Bool?, sessionCodec: VideoTranscodeCodec?, carriedCodec: VideoTranscodeCodec?,
        optionOn: Bool, hostAskedForSoftware: Bool, titleChanges: Bool
    ) -> Bool? {
        if sessionCodec != nil { return carriedCodec != nil ? answer : nil }
        return optionOn && !hostAskedForSoftware && !titleChanges ? answer : nil
    }

    @MainActor
    func armAirPlayTranscodeWatchdog(gen: UInt64) {
        airPlayTranscodeWatchdog?.cancel()
        airPlayTranscodeWatchdog = nil
        guard airPlayActive, let codec = sessionVideoTranscodeCodec, !loadedOptions.isLive else { return }
        var watch = AirPlayTranscodeDecision.StartWatch(position: currentTime, at: Self.monotonicSeconds())
        airPlayTranscodeWatchdog = Task { @MainActor [weak self] in
            let armedAt = Self.monotonicSeconds()
            while true {
                try? await Task.sleep(nanoseconds: UInt64(AetherEngine.airPlayProgressPollSeconds * 1_000_000_000))
                guard let self, !Task.isCancelled, self.loadGeneration == gen, self.airPlayActive,
                      self.sessionVideoTranscodeCodec == codec, let host = self.nativeHost else { return }
                // A paused session gives no verdict, for the reason the playlist watchdog gives, but the
                // watch waits for play instead of ending: a session that mounted paused (autoplay off, a
                // rebuild that resumes paused) is judged from its first play (AE#1217 review).
                // A call or Siri pauses the player the same way and leaves the play intent up (AE#1541).
                guard host.playsAfterSwap else {
                    watch = AirPlayTranscodeDecision.StartWatch(position: self.currentTime, at: Self.monotonicSeconds())
                    continue
                }
                guard self.airPlayReceiverStartIsJudgeable(host: host) else {
                    EngineLog.emit("[AirPlay] the item failed on this side; no verdict on the \(codec.rawValue) transcode",
                                   category: .engine)
                    return
                }
                let now = Self.monotonicSeconds()
                switch watch.observe(position: self.currentTime, at: now,
                                     deadline: AetherEngine.airPlayTranscodeStartSeconds) {
                case .keepWatching:
                    continue
                case .started:
                    // It plays this codec, whatever an earlier slow start said.
                    if let receiverUID = Self.currentAirPlayReceiverUID() {
                        self.airPlayReceiversRefusingTranscode[receiverUID]?.started(codec)
                    }
                    return
                case .refused:
                    self.handleRefusedAirPlayTranscode(codec: codec, elapsed: now - armedAt)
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
        airPlayReceiversRefusingTranscode[receiverUID, default: .init()].refuse(codec, at: Self.monotonicSeconds())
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
