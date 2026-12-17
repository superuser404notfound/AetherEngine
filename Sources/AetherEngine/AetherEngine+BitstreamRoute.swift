import Foundation

/// A passthrough session whose conditions change mid-playback. Bursts only survive at speed 1 on an HDMI
/// route; a speed change or a move to AirPods would play them as noise. Both rebuild at the playhead,
/// where `bitstreamPolicy` decides again, the way a shaping change does.
extension AetherEngine {

    /// Whether the audio playing now leaves as IEC 61937 bursts.
    var sessionSendsBitstream: Bool {
        if let host = softwareHost, case .bitstream = host.audioRoute { return true }
        if let host = audioHost, case .bitstream = host.audioRoute { return true }
        return false
    }

    /// Rebuilds when the bursts must stop (speed other than 1, a route that is no longer HDMI) or may
    /// start again (back at speed 1). A route that returns to HDMI keeps decoding until the next load or
    /// track switch: the MAT detour's own route changes would otherwise read as a return.
    func reconcileBitstreamRoute(reason: String, mayStart: Bool) {
        guard loadedOptions.audioBitstreamPassthrough, state != .loading, !bitstreamReanchorInFlight else { return }
        let sends = sessionSendsBitstream
        let wants = bitstreamPassthroughCandidate()
        guard sends != wants, sends || mayStart else { return }
        guard Self.audioDelayRecutIsPossible(state: state, isLive: isLive, liveWindow: liveWindow),
              sessionReloadRefusal == nil else {
            EngineLog.emit("[Passthrough] \(reason): would \(sends ? "stop" : "start") the bursts, but this "
                           + "session cannot rebuild at the playhead; the next load decides", category: .engine)
            return
        }
        bitstreamReanchorInFlight = true
        EngineLog.emit("[Passthrough] \(reason): rebuilding at the playhead to \(sends ? "decode" : "send bursts")",
                       category: .engine)
        Task { @MainActor in
            defer { self.bitstreamReanchorInFlight = false }
            do { try await self.reloadAtCurrentPosition() } catch {
                EngineLog.emit("[Passthrough] rebuild for \(reason) did not finish: \(error)", category: .engine)
            }
        }
    }
}
