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

    /// Pure decision: an old-device-unavailable change whose previous route had HDMI in it. Only tvOS asks:
    /// with no built-in output, nothing takes its place.
    nonisolated static func isHDMIOutputLoss(reasonRaw: UInt?, previousOutputPortTypes: [String]) -> Bool {
        reasonRaw == routeChangeReasonOldDeviceUnavailableRaw && previousOutputPortTypes.contains("HDMIOutput")
    }

    /// Follows the HDMI output through a route change. A loss is told by the notification alone. The output
    /// is back when a later change, whatever its reason, has HDMI in the route again; headphones that
    /// connect while it is away are not its return. That takes the current route, which is never read on
    /// the main actor: the getter blocks for seconds just while HDMI renegotiates (AE#1287). The answer
    /// counts only for the loss it was asked for, so a second drop during the read keeps it lost.
    func noteRouteChangeForHDMI(
        reasonRaw: UInt?, previousOutputPortTypes: [String],
        readPorts: @escaping @Sendable () -> [String] = AudioRouteDescription.RouteCache.sessionPorts
    ) async {
        if Self.isHDMIOutputLoss(reasonRaw: reasonRaw, previousOutputPortTypes: previousOutputPortTypes) {
            await noteHDMIOutput(.lost)
            return
        }
        guard hdmiOutputLost else { return }
        let loss = hdmiLossCount
        let ports = await AudioRouteDescription.readOffMain(readPorts)
        guard hdmiOutputLost, hdmiLossCount == loss, ports.contains("HDMIOutput") else { return }
        await noteHDMIOutput(.returned)
    }

    /// An Apple TV whose HDMI output drops for a moment (a receiver or a television that changes its mode
    /// or takes another input) gets an interruption BEGAN right behind the route change, and no ENDED when
    /// the output is back a second later. The picture and the clock stood still for good, although the
    /// viewer had touched nothing. The output's return therefore ends the interruption that its loss began,
    /// and playback goes on if it was playing. An interruption that began for another reason is left to
    /// its own ENDED.
    ///
    /// A renderer path gets its session back first, also when it stays paused: the next `play()` is no
    /// longer held once the interruption is over, and it does not activate the session itself (AE#549). A
    /// play pressed meanwhile is still held, and runs with the end of the interruption.
    func noteHDMIOutput(_ change: HDMIOutputChange) async {
        hdmiOutputLost = change == .lost
        if change == .lost {
            hdmiLossCount += 1
        } else {
            // Before the activation below, which would raise the channel count at once (AE#1521).
            hdmiReturnedAt = .now()
            #if os(iOS) || os(tvOS)
            raiseChannelPreferenceOnceSettled()
            #endif
        }
        guard change == .returned, audioInterruptionActive, interruptionFromLostHDMI else { return }
        let rendererPath = softwareHost != nil || audioHost != nil
        if rendererPath {
            let load = loadGeneration
            EngineLog.emit("[AetherEngine] AE#549: the HDMI output is back, reactivating the renderer audio session",
                           category: .engine)
            await activateRendererAudioSession()
            guard loadGeneration == load, !hdmiOutputLost, audioInterruptionActive, interruptionFromLostHDMI
            else { return }
        }
        await endAudioInterruption(shouldResume: true, by: "over, the HDMI output is back:",
                                   sessionIsActive: rendererPath)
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
            // Each task captures `self` weakly on its own, Xcode 26 refuses two that share one capture.
            #if os(tvOS)
            Task { @MainActor [weak self] in
                await self?.noteRouteChangeForHDMI(reasonRaw: reasonRaw, previousOutputPortTypes: portTypes)
            }
            #endif
            guard Self.routeRemovalShouldPause(reasonRaw: reasonRaw, previousOutputPortTypes: portTypes) else { return }
            Task { @MainActor [weak self] in self?.noteOutputRouteRemoved() }
        }
        retainLifecycleObserver(observer)
    }
    #endif
}
