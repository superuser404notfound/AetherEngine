import AVFoundation
import Foundation

// F3: pause when the audio route a renderer path was playing to goes away.
//
// AVPlayer pauses itself when the output it was playing to is removed (headphones unplugged, a
// Bluetooth device disconnecting). The renderer paths (software and audio hosts) play into a
// sample-buffer renderer that keeps going on whatever route is left, so a viewer who pulled the
// headphones would hear the film on the speakers. The public contract is
// `AVAudioSession.routeChangeNotification` with reason `.oldDeviceUnavailable`; the previous route
// tells what went away. The native AVPlayer path pauses on its own; only the interruption resume is
// disarmed for it (review R-P5-2).
// iOS and tvOS only: macOS has no audio session, so there is no equivalent notification to observe.
extension AetherEngine {

    /// `AVAudioSession.RouteChangeReason.oldDeviceUnavailable`, spelled as its raw value so the
    /// decision compiles and is tested on every platform.
    nonisolated static let routeChangeReasonOldDeviceUnavailableRaw: UInt = 2

    /// What an audio route change means for the HDMI output of an Apple TV.
    enum HDMIOutputChange: Equatable { case lost, returned }

    /// Pure decision: HDMI is lost when it was in the route an old-device-unavailable change left, and is
    /// back when a later change, whatever its reason, has it in the route again. Headphones that connect
    /// while it is away are not its return. Only tvOS asks: with no built-in output, nothing takes its
    /// place. The current route is read only while the output is lost, because it is an audio-server call.
    nonisolated static func hdmiOutputChange(
        reasonRaw: UInt?, previousOutputPortTypes: [String], isLost: Bool,
        currentOutputPortTypes: () -> [String]
    ) -> HDMIOutputChange? {
        if reasonRaw == routeChangeReasonOldDeviceUnavailableRaw, previousOutputPortTypes.contains("HDMIOutput") {
            return .lost
        }
        return isLost && currentOutputPortTypes().contains("HDMIOutput") ? .returned : nil
    }

    /// An Apple TV whose HDMI output drops for a moment (a receiver or a television that changes its mode
    /// or takes another input) gets an interruption BEGAN right behind the route change, and no ENDED when
    /// the output is back a second later. The picture and the clock stood still for good, although the
    /// viewer had touched nothing. The output's return therefore ends the interruption that its loss began,
    /// and playback goes on if it was playing. An interruption that began for another reason is left to
    /// its own ENDED.
    func noteHDMIOutput(_ change: HDMIOutputChange) async {
        hdmiOutputLost = change == .lost
        guard change == .returned, audioInterruptionActive, interruptionFromLostHDMI else { return }
        await endAudioInterruption(shouldResume: true, by: "over, the HDMI output is back:")
    }

    /// The outputs whose removal pauses, as `AVAudioSession.Port` raw values (spelled out so the
    /// decision is testable where there is no session): headphones, Bluetooth (A2DP, LE, HFP),
    /// AirPlay and USB, the outputs a viewer takes away and AVPlayer's documented auto-pause covers.
    /// HDMI is left out on purpose: an Apple TV has no built-in output, so every route change there
    /// is an HDMI one, and an ARC / eARC soundbar or receiver switching on or off, or re-asserting
    /// hotplug from standby, would pause the session. What the native path does on such a swap has
    /// not been measured on a device; until it has, the renderer paths do not pause on it.
    nonisolated static let routeRemovalPausingPortTypes: Set<String> = [
        "Headphones", "BluetoothA2DPOutput", "BluetoothLE", "BluetoothHFP", "AirPlay", "USBAudio",
    ]

    /// Pure decision: an old-device-unavailable change whose previous route had one of
    /// `routeRemovalPausingPortTypes` among its outputs.
    nonisolated static func routeRemovalShouldPause(reasonRaw: UInt?, previousOutputPortTypes: [String]) -> Bool {
        reasonRaw == routeChangeReasonOldDeviceUnavailableRaw
            && previousOutputPortTypes.contains(where: routeRemovalPausingPortTypes.contains)
    }

    /// The reaction. First, on every path and in every state, an interruption resume is disarmed
    /// (review R-P5-2): AirPods taken out during a call left it armed, and the call's ENDED with
    /// `shouldResume` restarted the film on the phone speaker. AVPlayer's own pause on the removal
    /// never reaches `pause()`, so nothing else disarmed it on the native path.
    ///
    /// Then the pause, only for a renderer path that is playing: a paused session has nothing to stop,
    /// and the native path is paused by AVPlayer. Goes through `pause()`, so it is a pause like any
    /// other (publishes `.paused`).
    func noteOutputRouteRemoved() {
        resumeAfterInterruption = false
        playDeferredByInterruption = false
        nativeHost?.noteSystemStop()
        nativeHost?.turnTransportRestartIntoPause()
        endFailureHold()
        guard softwareHost != nil || audioHost != nil else { return }
        // A seek in flight is playing as far as the viewer is concerned and resumes into the new route.
        guard state == .playing || state == .seeking else { return }
        EngineLog.emit("[AetherEngine] audio route removed while playing; pausing like AVPlayer", category: .engine)
        pause()
    }

    #if os(iOS) || os(tvOS)
    func installRouteRemovalObserver() {
        let observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            let info = note.userInfo ?? [:]
            let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt
            let previous = info[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let portTypes = previous?.outputs.map(\.portType.rawValue) ?? []
            #if os(tvOS)
            Task { @MainActor in
                guard let self, let change = Self.hdmiOutputChange(
                    reasonRaw: reasonRaw, previousOutputPortTypes: portTypes, isLost: self.hdmiOutputLost,
                    currentOutputPortTypes: {
                        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
                    }) else { return }
                await self.noteHDMIOutput(change)
            }
            #endif
            guard Self.routeRemovalShouldPause(reasonRaw: reasonRaw, previousOutputPortTypes: portTypes) else { return }
            Task { @MainActor in self?.noteOutputRouteRemoved() }
        }
        retainLifecycleObserver(observer)
    }
    #endif
}
