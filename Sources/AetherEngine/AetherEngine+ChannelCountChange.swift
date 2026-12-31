import AVFoundation
import Foundation

// F4: follow a change of the route's output channel count.
//
// The channel preference of a renderer path is written once, at activation, as
// `min(source channels, maximum the route can output)`. A route that changes mid-play (a 7.1
// receiver switching off for the 2.0 TV speakers, or back) leaves that number describing a route
// that is gone. AVPlayer re-evaluates its configuration on a route change; the renderer paths do
// the equivalent through the public session: on every route change the preference is recomputed
// against the new maximum and rewritten when it differs.
//
// What is deliberately not done: re-decoding or re-feeding in a new layout. The renderer takes the
// PCM layout the engine decoded and the system adapts it to the route (the sources this matters to
// are forward-only and cannot be re-fed, the same reason the automatic-flush handler leaves a gap
// rather than rewinding). The renderer's own output-configuration notification is deprecated in
// favour of the enqueue result and is not used (SDK availability annotation).
// iOS and tvOS only: macOS has no audio session to carry a channel preference.

/// Pure: the channel count a renderer path asks the session for.
nonisolated func preferredOutputChannels(sourceChannels: Int?, maxOutput: Int) -> Int {
    min(sourceChannels ?? maxOutput, maxOutput)
}

extension AetherEngine {

    /// How long a route has to stay as it is before the channel count goes up again.
    nonisolated static let channelRaiseSettleSeconds: Double = 2.5

    /// Pure: the value to write, or nil when the session already holds it. The compare runs where
    /// the write does (on the session queue, against freshly read values), so a burst of route
    /// notifications, or the one a write may itself trigger, ends at the first no-op.
    ///
    /// `landed` is where the last write's ladder ended. When the sink refused `wanted` and the session
    /// already holds the smaller rung for the same route, that counts as held too; otherwise the route
    /// change the step-down itself triggers would climb straight back up.
    nonisolated static func channelPreferenceTarget(
        preferredNow: Int, sourceChannels: Int?, maxOutput: Int,
        route: String = "", landed: LandedChannelPreference? = nil, mayRaise: Bool = true
    ) -> Int? {
        let wanted = preferredOutputChannels(sourceChannels: sourceChannels, maxOutput: maxOutput)
        if wanted == preferredNow { return nil }
        if !mayRaise, wanted > preferredNow { return nil }
        if let landed, landed.wanted == wanted, landed.maxOutput == maxOutput, landed.route == route,
           landed.landed == preferredNow {
            return nil
        }
        return wanted
    }

    /// Only a renderer path owns its channel preference; the native path leaves it to AVKit, and a host
    /// that took over activation (`rendererAudioSessionActivationEnabled = false`) owns it too.
    var ownsChannelPreference: Bool {
        rendererAudioSessionActivationEnabled && (softwareHost != nil || audioHost != nil)
    }

    #if os(iOS) || os(tvOS)
    func installChannelCountChangeObserver() {
        let observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // First, because the return of an HDMI output activates the session again.
                self.raiseChannelPreferenceOnceSettled()
                // Before anything below asks the policy: with the route from before the change it would keep
                // sending bursts to headphones.
                if self.loadedOptions.sendsAnyBitstream { await BitstreamOutput.refreshRoute() }
                // A session that sends bursts asks again: Continuous Audio turned on mid-title. The check
                // writes a channel preference and puts it back, which can raise a route change of its own,
                // so at most one per 10 s.
                if self.sessionSendsBitstream, !self.bitstreamContinuousAudioCheckRunning,
                   self.bitstreamContinuousAudioCheckedAt.map({ Date().timeIntervalSince($0) > 10 }) ?? true {
                    await self.resolveBitstreamContinuousAudio(routeIsFresh: true)
                }
                self.refreshRendererChannelPreference(reason: "route change", mayRaise: false)
                self.reconcileBitstreamRoute(reason: "route change")
            }
        }
        retainLifecycleObserver(observer)
    }

    /// AE#1521: a higher count written the moment an HDMI output is listed again did not return for 10 s on an
    /// Apple TV 4K, five times out of five, and took the media services down with it. Written 2.6 s after the
    /// return it was harmless, three out of three. A lower count still goes out at once.
    func raiseChannelPreferenceOnceSettled() {
        channelPreferenceRaise?.cancel()
        channelPreferenceRaise = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(Self.channelRaiseSettleSeconds)) } catch { return }
            self?.refreshRendererChannelPreference(reason: "route settled")
        }
    }

    /// Whether an activation may raise the count itself. Any other route change does not hold it back: a title
    /// that starts behind a display mode switch gets its count before the first sample, not in the middle of it.
    var channelRaiseIsSafe: Bool {
        // Lost, or back and not noticed yet: reading the route can take seconds.
        if hdmiOutputLost { return false }
        guard let hdmiReturnedAt else { return true }
        let passed = Double(DispatchTime.now().uptimeNanoseconds - hdmiReturnedAt.uptimeNanoseconds) / 1_000_000_000
        return passed >= Self.channelRaiseSettleSeconds
    }

    /// Rewrites the channel preference when the route or the source's channel count moved. Also run
    /// after an in-place live audio switch (AE#1100), which changes the source side without a load.
    func refreshRendererChannelPreference(reason: String, mayRaise: Bool = true) {
        let isOwed = mayRaise && channelRaiseOwedToLoad == loadGeneration
        if mayRaise { channelRaiseOwedToLoad = nil }
        guard ownsChannelPreference || isOwed else { return }
        // Bitstream passthrough keeps "no preference" (`BitstreamOutput`); the MAT detour's own route
        // changes land here too.
        // A session that still sends keeps it too: another count puts the output on the time-sync clock.
        guard !sessionSendsBitstream, !bitstreamPassthroughCandidate() else { return }
        holdRendererChannelPreference()
        // Same source the activation path resolves: the engines' coordinated maximum, else this
        // engine's own track, so a stereo title is never presented to the route as 8 channels.
        let sources = sharedOutputCoordinator.preferredSourceChannels ?? ownSourceChannels()
        _ = enqueueAudioSessionTransition {
            // Off the main actor (AE#538): the reads, the compare and the write are one step.
            let session = AVAudioSession.sharedInstance()
            guard session.maximumOutputNumberOfChannels > 0,
                  let wanted = AetherEngine.channelPreferenceTarget(
                preferredNow: session.preferredOutputNumberOfChannels,
                sourceChannels: sources, maxOutput: session.maximumOutputNumberOfChannels,
                route: AetherEngine.channelPreferenceRouteIdentity(session),
                landed: ChannelPreferenceLedger.shared.landed, mayRaise: mayRaise
            ) else { return }
            guard let landed = AetherEngine.writeRendererChannelPreference(
                wanted: wanted, maxOutput: session.maximumOutputNumberOfChannels, reason: reason) else { return }
            EngineLog.emit("[AetherEngine] \(reason): channel preference -> \(landed) (wanted=\(wanted) source=\(sources?.formatted() ?? "unknown") max=\(session.maximumOutputNumberOfChannels) output=\(session.outputNumberOfChannels))", category: .engine)
        }
    }
    #endif
}
