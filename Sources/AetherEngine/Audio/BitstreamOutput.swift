import AVFoundation
import Foundation
import os

/// A load of one engine. The generation alone starts at 0 in every engine, and the output is shared.
struct BitstreamLoadID: Equatable, Sendable {
    let engine: UUID
    let generation: UInt64
}

/// Readies a tvOS HDMI output for IEC 61937 bursts (`SoftwareBitstreamPassthrough`).
///
/// Measured on an Apple TV 4K (tvOS 27.3) into a Sonos Beam and a Sonos Arc, both behind a TV on eARC,
/// with Continuous Audio Connection off:
///
/// - PCM reached the receiver bit for bit only until the HDMI link renegotiated over PCM. A wake from
///   sleep or a change of the session's channel count left tvOS in a state where the same bursts
///   arrived as plain "PCM 2.0". The session reads the same in both, only the
///   render callback's clock differs (`HDMIClockCheck`).
/// - A few seconds of Dolby MAT cleared it: the silent E-AC-3 JOC stream the Atmos activator loops,
///   played through an `AVPlayer`. Bursts after it reached the receiver as Dolby 5.1, DTS 5.1 and
///   Dolby Digital Plus 5.1.
/// - The session must hold no channel preference at all. One of 2, the bursts' own count, turned
///   them into "PCM 2.0" just like a wrong state does.
/// - The order matters. Channel count first (any change after the MAT detour broke it again), then
///   the detour, then the sample rate. A 192 kHz rate set before the detour gave "No audio" for E-AC-3.
/// - The link needs a moment to leave MAT. Bursts that started right after the detour stopped left a
///   Sonos Arc and Beam on "No audio" for the whole stream; one second of pause or more fixed it.
///
/// With Continuous Audio Connection on, tvOS wraps everything in Dolby MAT and no burst survives;
/// nothing an app can read says which way the user set it.
///
/// Two more readings from AE#1302 testers, on receivers connected to the Apple TV directly:
///
/// - After a 5.1 PCM movie the output stayed at six channels with no preference, through the MAT detour,
///   and a Denon AVR-X1800H stayed on Atmos. Asking for two and clearing the preference again brought it
///   to two, and the next ten starts locked on DTS-HD (`settleOnTransportChannels`).
/// - Eight channels went through on a Samsung HW-Q990F without the MAT detour, with eight asked for and
///   the preference cleared again before the rate.
enum BitstreamOutput {

    /// How long the MAT detour plays. On the renderer 1 s worked once, 2 s and 6 s every time. Through
    /// Remote IO with zeros in front there is none: the detour was measured against the renderer's
    /// path, and it cost 4 s of every start. What Remote IO needs is the HDMI clock (`reachHDMIClock`). It is decided before Remote IO is built, so a session whose
    /// Remote IO then fails to start plays its stereo bursts on the renderer without the detour. AETHER_BITSTREAM_MAT_DETOUR=<detour ms>,<settle ms> sets
    /// both for a receiver test (4000,2000 is the renderer's pair).
    @MainActor static var resetSeconds: Double = detourOverride?.detour ?? (stereoOnRemoteIO ? 0 : rendererDetourSeconds)
    /// The pause before the first stereo burst: after the detour 1 s and 3 s worked, none did not. Without
    /// a detour it only lets the sample rate change land. Eight channels keep `eightChannelSettleSeconds`.
    @MainActor static var settleSeconds: Double = detourOverride?.settle
        ?? (stereoOnRemoteIO ? remoteIOSettleSeconds : rendererSettleSeconds)

    static let rendererDetourSeconds: Double = 4
    static let rendererSettleSeconds: Double = 2
    static let remoteIOSettleSeconds: Double = 0.5

    /// The silent Atmos that brings the HDMI clock back (`reachHDMIClock`): how much of it plays, and the
    /// pause once the output is back in stereo. Measured into a Sonos Beam on eARC: 0.3 s locked every time,
    /// with 0.1 s the Beam showed the old format for several seconds first. More pause did not help.
    static let clockClip = (play: 0.3, settle: 0.1)
    /// The second try: the pair a Denon AVR-X1700H locked with.
    static let clockClipRetry = (play: 1.0, settle: 2.0)

    /// Eight channels never had a detour, and 0.5 s was only measured on stereo transports.
    static let eightChannelSettleSeconds: Double = 2

    private static var stereoOnRemoteIO: Bool {
        #if os(iOS) || os(tvOS)
        return RemoteIOBurstOutput.takes(channels: 2)
        #else
        return false
        #endif
    }

    private static var detourOverride: (detour: Double, settle: Double)? {
        guard let raw = ProcessInfo.processInfo.environment["AETHER_BITSTREAM_MAT_DETOUR"] else { return nil }
        let parts = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2, parts.allSatisfy({ $0 >= 0 && $0 <= 10_000 }) else { return nil }
        return (parts[0] / 1000, parts[1] / 1000)
    }

    private static let savedRate = OSAllocatedUnfairLock<Double?>(initialState: nil)

    private static let wideTransportsBarredState = OSAllocatedUnfairLock(initialState: false)

    /// Set when media services were reset while a load held an eight-channel transport, until the
    /// process ends. On tvOS 27.4 beta (24K5531f) the audio server crashed in its resampler right after
    /// a session reached eight channels at 192 kHz, with nothing played at all (AE#1302), so every retry
    /// would crash it again. Those transports decode from then on; stereo bursts are not affected.
    static var wideTransportsBarred: Bool { wideTransportsBarredState.withLock { $0 } }

    static func barWideTransports() {
        let first = wideTransportsBarredState.withLock { barred -> Bool in
            defer { barred = true }
            return !barred
        }
        guard first else { return }
        EngineLog.emit("[Passthrough] media services were reset under an eight-channel transport; TrueHD and "
                       + "DTS-HD over eight channels decode until the app restarts", category: .engine)
    }

    /// Continuous Audio Connection (Settings > Video and Audio > Audio Format). With it on, tvOS wraps
    /// every output in Dolby MAT and the bursts reach the receiver as PCM. The setting itself is not
    /// readable. With it on the session reports 32 output channels whatever the preference (2, 6, 8 or 0,
    /// measured on tvOS 27.3). With it off it reports at most 8, except for a few seconds after Atmos
    /// played (a trailer, a backdrop video): tvOS holds that MAT link and reports 32 too. Measured in the
    /// living room, a load right after one decoded for that reason.
    ///
    /// So 32 alone is not the answer: this asks for two channels and reads again. A held MAT link gives
    /// way, Continuous Audio does not. The link can take seconds to go: asked once, titles played soon after a
    /// decoded TrueHD film all came out as PCM (FunnyBoy, HW-Q995GF). So a load asks up to `tries` times. With
    /// the setting on, that wait is part of every start. The preference goes back to what it was. Runs on the
    /// session transition queue, never during the MAT detour, which holds a MAT link of its own.
    nonisolated static func continuousAudioIsOn(
        tries: Int = 1, stillCurrent: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async -> Bool {
        #if os(tvOS)
        let session = AVAudioSession.sharedInstance()
        let reported = session.outputNumberOfChannels
        guard reported > 8 else { return false }
        let previous = session.preferredOutputNumberOfChannels
        ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: previous)
        let started = Date()
        try? session.setPreferredOutputNumberOfChannels(2)
        let asked = await channelsOnceMATLeaves(tries: tries, pause: .milliseconds(500), stillCurrent: stillCurrent) {
            AVAudioSession.sharedInstance().outputNumberOfChannels
        }
        ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: session.preferredOutputNumberOfChannels)
        try? session.setPreferredOutputNumberOfChannels(previous)
        let on = asked > 8
        EngineLog.emit("[Passthrough] the session reports \(reported) channels; asked for 2 it reports \(asked) "
                       + "after \(Int(Date().timeIntervalSince(started) * 1000))ms: "
                       + (on ? "Continuous Audio Connection is on" : "a MAT link still held from earlier audio"),
                       category: .engine)
        return on
        #else
        return false
        #endif
    }

    /// How often a load asks, half a second apart. As long as `leavesMAT` waits.
    static let matLeaveTries = 8

    /// Reads the channel count until it is one a PCM link can have, at most `tries` times. A replaced load
    /// stops waiting.
    nonisolated static func channelsOnceMATLeaves(
        tries: Int, pause: Duration, stillCurrent: @MainActor @Sendable () -> Bool, read: @Sendable () -> Int
    ) async -> Int {
        var channels = read()
        var left = tries - 1
        while channels > 8, left > 0, await stillCurrent() {
            do { try await Task.sleep(for: pause) } catch { return channels }
            channels = read()
            left -= 1
        }
        return channels
    }

    /// The raw reading, for when `continuousAudioIsOn` has not run on this load.
    static var reportsMoreThanEightChannels: Bool {
        #if os(tvOS)
        return AVAudioSession.sharedInstance().outputNumberOfChannels > 8
        #else
        return false
        #endif
    }

    /// Whether every output port is HDMI: on any other route the bursts would play as noise. Asks the audio
    /// server, so off the main actor only (AE#1287); on it, `lastKnownRouteIsHDMI`.

    static var routeIsHDMI: Bool {
        #if os(tvOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return !outputs.isEmpty && outputs.allSatisfy { $0.portType == .HDMI }
        #else
        return false
        #endif
    }

    /// `routeIsHDMI` from the route cache. A caller that decides whether bursts start or stop awaits
    /// `refreshRoute` first. The direct read is only for a call before the first read of the process landed.
    static var lastKnownRouteIsHDMI: Bool {
        #if os(tvOS)
        guard let ports = AudioRouteDescription.routeCache.outputPortTypes else { return routeIsHDMI }
        return AtmosOutputActivator.routeTakesActivator(outputPortTypes: ports)
        #else
        return false
        #endif
    }

    /// Reads the route for `lastKnownRouteIsHDMI` and returns once it is known.
    static func refreshRoute() async {
        #if os(tvOS)
        await AudioRouteDescription.routeCache.refreshed()
        #endif
    }

    #if os(tvOS)
    /// Channel count, MAT detour, sample rate, in that order. Runs before the renderer's first sample.
    /// The eight-channel transport skips the detour.
    /// Returns whether the session runs at the transport's rate and channel count: bursts at any other
    /// rate get resampled into noise. False also when `stillCurrent` says the load was superseded during
    /// the detour; then nothing after it is written, so a teardown that already ran keeps what it restored.
    @MainActor
    static func prepare(_ transport: BitstreamTransport, namesMediaClock: Bool, load: BitstreamLoadID,
                        stillCurrent: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        let session = AVAudioSession.sharedInstance()
        let started = Date()
        settleOnTransportChannels(transport.channels, session: session)
        if transport.channels <= 2, resetSeconds > 0 {
            await playMATDetour(seconds: resetSeconds, stillCurrent: stillCurrent)
            guard stillCurrent() else {
                EngineLog.emit("[Passthrough] load superseded during the detour; session left as it is", category: .engine)
                return false
            }
        }
        savedRate.withLock { saved in
            if saved == nil { saved = session.preferredSampleRate }
        }
        var landed = false
        if transport.channels <= 2, stereoOnRemoteIO, !namesMediaClock {
            let clock = await reachHDMIClock(transport, session: session, load: load, stillCurrent: stillCurrent)
            guard clock != .unreached, stillCurrent() else { return false }
            landed = clock == .afterClip
        }
        do { try session.setPreferredSampleRate(Double(transport.sampleRate)) } catch {
            EngineLog.emit("[Passthrough] sample rate \(transport.sampleRate) refused: \(error)", category: .engine)
        }
        // After the clip the output already arrived at this rate. Every other start waits, also at an unchanged
        // rate: MAT from a title or the detour may still be ending, and nothing here can read that.
        let settle = transport.channels > 2 ? eightChannelSettleSeconds : settleSeconds
        if !landed {
            try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
        }
        // Some routes fall back to stereo once the preference is gone: the output of a Samsung HW-Q995GF read
        // 8 while asked and 2 right after (AE#1302). There the preference stays, the only way to eight.
        if transport.channels > 2, stillCurrent(), session.outputNumberOfChannels < transport.channels {
            ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: session.preferredOutputNumberOfChannels)
            do { try session.setPreferredOutputNumberOfChannels(transport.channels) } catch {
                EngineLog.emit("[Passthrough] \(transport.channels) channels refused: \(error)", category: .engine)
            }
            try? await Task.sleep(nanoseconds: UInt64(eightChannelSettleSeconds * 1_000_000_000))
            // Superseded meanwhile: the preference belongs to the load or teardown that came after.
            guard stillCurrent() else { return false }
            // Without eight it must not stay: the decoded path would take it for its own and never try six.
            let held = session.outputNumberOfChannels
            if held < transport.channels { clearChannelPreference(session) }
            EngineLog.emit("[Passthrough] the output fell back without a preference; "
                           + (held >= transport.channels ? "keeping \(transport.channels) asked for: \(held) channels"
                              : "\(transport.channels) did not come back (\(held) channels), preference cleared"),
                           category: .engine)
        }
        let rate = Int(session.sampleRate.rounded())
        let channels = session.outputNumberOfChannels
        let ready = rate == transport.sampleRate && channels >= transport.channels
        let took = Int(Date().timeIntervalSince(started) * 1000)
        AudioRouteDescription.log(category: .engine, read: {
            "\(AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue))"
        }) {
            "[Passthrough] output \(ready ? "ready" : "NOT ready") in \(took)ms: "
                + "rate \(rate) channels \(channels) (asked \(transport)) ports \($0)"
        }
        return ready
    }

    private enum HDMIClockWay { case alreadyThere, afterClip, unreached }

    /// Without the clock property, stereo bursts need the mix on the HDMI device's clock already. tvOS picks
    /// the time-sync clock at every change of the output's channel count, except when it leaves Dolby MAT:
    /// there it keeps the HDMI clock, and later rate changes keep it too. So a moment of silent Atmos brings
    /// the clock back, and it is only played when the check cannot find that clock (after a wake, after
    /// multichannel PCM). At eight channels this cannot work: tvOS always leaves MAT into stereo first
    /// (read in the tvOS 27.3 system log, AE#1302).
    @MainActor
    private static func reachHDMIClock(_ transport: BitstreamTransport, session: AVAudioSession, load: BitstreamLoadID,
                                       stillCurrent: @escaping @MainActor @Sendable () -> Bool) async -> HDMIClockWay {
        if clipLeftMATUp {
            try? session.setPreferredSampleRate(Double(clockExitRate))
            await outputLands(at: clockExitRate, session: session, stillCurrent: stillCurrent)
            guard stillCurrent() else { return .unreached }
            clipLeftMATUp = false
        }
        guard await leavesMAT(session, stillCurrent: stillCurrent) else { return .unreached }
        // At whatever rate runs now: a later rate change keeps the clock. Right after a title handed its rate
        // back, the clock needs the same patience as after the clip.
        let justChanged = rateHandedBackAt.withLock { $0.map { Date().timeIntervalSince($0) < clockPatienceSeconds } ?? false }
        let first = await HDMIClockCheck.run(channels: transport.channels, sampleRate: session.sampleRate,
                                             patience: justChanged ? clockPatienceSeconds : 0,
                                             stillCurrent: stillCurrent)
        guard stillCurrent() else { return .unreached }
        if first == .hdmi { return .alreadyThere }
        guard clockClipFailedLoad != load else {
            EngineLog.emit("[Passthrough] output clock: the Atmos clip did not bring it back on this load", category: .engine)
            return .unreached
        }
        for clip in [clockClip, clockClipRetry] {
            // The clip at a 192 kHz preference gave "No audio" for E-AC-3, and the way out below only shows
            // when it changes the rate.
            try? session.setPreferredSampleRate(clipRate)
            await outputLands(at: Int(clipRate), session: session, stillCurrent: stillCurrent)
            guard stillCurrent() else { return .unreached }
            clipLeftMATUp = true
            await playClockClip(seconds: clip.play, stillCurrent: stillCurrent)
            // tvOS leaves MAT a moment later, and at 48 kHz nothing the app can read shows when: the session
            // says 2 ch 48 kHz all along. Going to 192 kHz first makes it visible.
            for rate in transport.sampleRate == clockExitRate ? [clockExitRate] : [clockExitRate, transport.sampleRate] {
                guard stillCurrent() else { return .unreached }
                try? session.setPreferredSampleRate(Double(rate))
                await outputLands(at: rate, session: session, stillCurrent: stillCurrent)
            }
            guard stillCurrent() else { return .unreached }
            clipLeftMATUp = false
            guard await sleep(clip.settle, stillCurrent: stillCurrent),
                  await leavesMAT(session, stillCurrent: stillCurrent) else { return .unreached }
            let clock = await HDMIClockCheck.run(channels: transport.channels, sampleRate: session.sampleRate,
                                                 patience: clockPatienceSeconds, stillCurrent: stillCurrent)
            guard stillCurrent() else { return .unreached }
            EngineLog.emit("[Passthrough] output clock after \(clip.play) s of silent Atmos: \(clock), session "
                           + "\(session.outputNumberOfChannels) ch \(Int(session.sampleRate)) Hz", category: .engine)
            if clock == .hdmi { return .afterClip }
        }
        clockClipFailedLoad = load
        return .unreached
    }

    /// The player must be gone when this returns: tvOS holds MAT for as long as it exists.
    @MainActor
    private static func playClockClip(seconds: Double, stillCurrent: @MainActor () -> Bool) async {
        let started = Date()
        let player = AVPlayer(url: AtmosOutputActivator.silentAtmosStream)
        player.play()
        while player.currentTime().seconds < seconds, Date().timeIntervalSince(started) < clockClipMaxSeconds,
              stillCurrent() {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    /// Waits until the output left MAT and runs at the rate just asked for. A sink that refuses the rate
    /// costs the full wait, which is as long as the fixed one that worked before.
    @MainActor
    private static func outputLands(at sampleRate: Int, session: AVAudioSession,
                                    stillCurrent: @MainActor () -> Bool) async {
        let started = Date()
        while Date().timeIntervalSince(started) < landMaxSeconds, stillCurrent(),
              session.outputNumberOfChannels > 8 || session.sampleRate != Double(sampleRate) {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Whether the output is off a Dolby MAT link, waiting for one still held from an Atmos source. MAT runs
    /// on the HDMI clock too, so the clock check alone would pass it, and tvOS re-encodes the bursts there.
    @MainActor
    private static func leavesMAT(_ session: AVAudioSession,
                                  stillCurrent: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        for _ in 0..<matLeaveTries where session.outputNumberOfChannels > 8 {
            settleOnTransportChannels(2, session: session)
            guard await sleep(0.5, stillCurrent: stillCurrent) else { return false }
        }
        guard session.outputNumberOfChannels > 8 else { return true }
        EngineLog.emit("[Passthrough] the output stays in Dolby MAT (\(session.outputNumberOfChannels) channels)",
                       category: .engine)
        return false
    }

    /// False as soon as the load is superseded, so a stopped title does not hold the output.
    @MainActor
    private static func sleep(_ seconds: Double, stillCurrent: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            guard stillCurrent() else { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return stillCurrent()
    }

    private static let clockClipMaxSeconds: Double = 2
    private static let landMaxSeconds: Double = 2
    private static let clockExitRate = 192_000
    private static let clipRate: Double = 48_000
    private nonisolated static let rateHandedBackAt = OSAllocatedUnfairLock<Date?>(initialState: nil)
    /// A title stopped or switched during its clip never saw the output leave MAT. The session already says
    /// stereo then, and the clock check passes on MAT's own HDMI clock, so the next title leaves it first.
    @MainActor private static var clipLeftMATUp = false
    /// At 48 kHz the first eight or more cycles after the change still read as the time-sync clock.
    private static let clockPatienceSeconds: Double = 1.5
    /// The load whose clip did not bring the clock back. A DTS-HD track steps down to its core after a
    /// refusal, and that would play the clip again at once.
    @MainActor private static var clockClipFailedLoad: BitstreamLoadID?

    /// Asks for a channel count and reads what tvOS grants, then clears the preference again. Runs on the
    /// session transition queue, before the passthrough producer is built. Fewer than asked (6 of 8 behind
    /// a TV that reports 5.1 PCM) proves the transport cannot get through; all of them does not prove it can.
    nonisolated static func grants(channels: Int) -> Bool {
        let session = AVAudioSession.sharedInstance()
        do { try session.setActive(true) } catch {
            EngineLog.emit("[Passthrough] \(channels)-channel check: activation failed: \(error)", category: .engine)
        }
        ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: session.preferredOutputNumberOfChannels)
        try? session.setPreferredOutputNumberOfChannels(channels)
        let granted = session.outputNumberOfChannels
        clearChannelPreference(session)
        EngineLog.emit("[Passthrough] \(channels)-channel check: tvOS grants \(granted) "
                       + (granted >= channels ? "(the transport goes)" : "(the track decodes)"), category: .engine)
        return granted >= channels
    }

    /// Asks for the transport's channel count, then clears the preference again: the output keeps the
    /// count it reached, and no preference is left to change the bursts. Stereo only asks when the output
    /// runs another count, since a preference of 0 keeps what the link carries (six after a 5.1 movie).
    /// Eight always asks.
    nonisolated static func settleOnTransportChannels(_ channels: Int, session: AVAudioSession) {
        let before = session.outputNumberOfChannels
        guard channels > 2 || before != channels else {
            clearChannelPreference(session)
            return
        }
        ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: session.preferredOutputNumberOfChannels)
        do { try session.setPreferredOutputNumberOfChannels(channels) } catch {
            EngineLog.emit("[Passthrough] \(channels) channels refused: \(error)", category: .engine)
        }
        let asked = session.outputNumberOfChannels
        clearChannelPreference(session)
        EngineLog.emit("[Passthrough] output channels \(before), asked for \(channels): \(asked), "
                       + "preference cleared: \(session.outputNumberOfChannels)", category: .engine)
    }

    /// "No preference" (0). A preference of 2, the bursts' own count, still reached a Sonos Arc and Beam
    /// as "PCM 2.0" where 0 reached them as Dolby 5.1, every time, after the same MAT detour.
    nonisolated static func clearChannelPreference(_ session: AVAudioSession) {
        let now = session.preferredOutputNumberOfChannels
        guard now != 0 else { return }
        ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: now)
        do { try session.setPreferredOutputNumberOfChannels(0) } catch {
            EngineLog.emit("[Passthrough] channel preference \(now) -> 0 refused: \(error)", category: .engine)
        }
    }

    /// Hands back the sample rate preference `prepare` replaced. Called with the channel preference's
    /// hand-back, off the main actor.
    nonisolated static func restoreSampleRate() {
        guard let rate = savedRate.withLock({ saved -> Double? in
            defer { saved = nil }
            return saved
        }) else { return }
        do {
            try AVAudioSession.sharedInstance().setPreferredSampleRate(rate)
            rateHandedBackAt.withLock { $0 = Date() }
            EngineLog.emit("[Passthrough] sample rate preference handed back (\(rate))", category: .engine)
        } catch {
            EngineLog.emit("[Passthrough] sample rate hand-back failed: \(error)", category: .engine)
        }
    }

    @MainActor
    private static func playMATDetour(seconds: Double, stillCurrent: @MainActor () -> Bool) async {
        let item = AVPlayerItem(url: AtmosOutputActivator.silentAtmosStream)
        let player = AVQueuePlayer()
        let looper = AVPlayerLooper(player: player, templateItem: item)
        player.play()
        _ = await sleep(seconds, stillCurrent: stillCurrent)
        player.pause()
        looper.disableLooping()
        player.removeAllItems()
    }
    #else
    @MainActor
    static func prepare(_ transport: BitstreamTransport, namesMediaClock: Bool, load: BitstreamLoadID,
                        stillCurrent: @escaping @MainActor @Sendable () -> Bool) async -> Bool { false }
    nonisolated static func restoreSampleRate() {}
    #if os(iOS)
    nonisolated static func clearChannelPreference(_ session: AVAudioSession) {}
    #endif
    #endif
}
