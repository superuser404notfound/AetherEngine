import AVFoundation
import Foundation
import os

/// Readies a tvOS HDMI output for IEC 61937 bursts (`SoftwareBitstreamPassthrough`).
///
/// Measured on an Apple TV 4K (tvOS 27.3) into a Sonos Beam and a Sonos Arc, both behind a TV on eARC,
/// with Continuous Audio Connection off:
///
/// - PCM reached the receiver bit for bit only until the HDMI link renegotiated over PCM. A wake from
///   sleep or a change of the session's channel count left tvOS in a state where the same bursts
///   arrived as plain "PCM 2.0". Nothing the app can read differs between the two states.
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
enum BitstreamOutput {

    /// How long the MAT detour plays. 1 s worked once, 2 s and 6 s every time.
    @MainActor static var resetSeconds: Double = 4
    /// The pause after it, before the first burst. 1 s and 3 s worked, none did not.
    @MainActor static var settleSeconds: Double = 2

    private static let savedRate = OSAllocatedUnfairLock<Double?>(initialState: nil)

    /// Continuous Audio Connection (Settings > Video and Audio > Audio Format). With it on, tvOS wraps
    /// every output in Dolby MAT and the bursts reach the receiver as PCM. The setting itself is not
    /// readable. With it on the session reports 32 output channels whatever the preference (2, 6, 8 or 0,
    /// measured on tvOS 27.3). With it off it reports at most 8, except for a few seconds after Atmos
    /// played (a trailer, a backdrop video): tvOS holds that MAT link and reports 32 too. Measured in the
    /// living room, a load right after one decoded for that reason.
    ///
    /// So 32 alone is not the answer: this asks for two channels and reads again. A held MAT link gives
    /// way, Continuous Audio does not. The preference goes back to what it was. Runs on the session
    /// transition queue, never during the MAT detour, which holds a MAT link of its own.
    nonisolated static func continuousAudioIsOn() -> Bool {
        #if os(tvOS)
        let session = AVAudioSession.sharedInstance()
        let reported = session.outputNumberOfChannels
        guard reported > 8 else { return false }
        let previous = session.preferredOutputNumberOfChannels
        ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: previous)
        try? session.setPreferredOutputNumberOfChannels(2)
        let asked = session.outputNumberOfChannels
        ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: session.preferredOutputNumberOfChannels)
        try? session.setPreferredOutputNumberOfChannels(previous)
        let on = asked > 8
        EngineLog.emit("[Passthrough] the session reports \(reported) channels; asked for 2 it reports \(asked): "
                       + (on ? "Continuous Audio Connection is on" : "a MAT link still held from earlier audio"),
                       category: .engine)
        return on
        #else
        return false
        #endif
    }

    /// The raw reading, for when `continuousAudioIsOn` has not run on this load.
    static var reportsMoreThanEightChannels: Bool {
        #if os(tvOS)
        return AVAudioSession.sharedInstance().outputNumberOfChannels > 8
        #else
        return false
        #endif
    }

    /// Whether every output port is HDMI: on any other route the bursts would play as noise.

    static var routeIsHDMI: Bool {
        #if os(tvOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return !outputs.isEmpty && outputs.allSatisfy { $0.portType == .HDMI }
        #else
        return false
        #endif
    }

    #if os(tvOS)
    /// Channel count, MAT detour, sample rate, in that order. Runs before the renderer's first sample.
    /// Returns whether the session runs at the transport's rate and channel count: bursts at any other
    /// rate get resampled into noise. False also when `stillCurrent` says the load was superseded during
    /// the detour; then nothing after it is written, so a teardown that already ran keeps what it restored.
    @MainActor
    static func prepare(_ transport: BitstreamTransport, stillCurrent: () -> Bool) async -> Bool {
        let session = AVAudioSession.sharedInstance()
        let started = Date()
        clearChannelPreference(session)
        await playMATDetour(seconds: resetSeconds)
        guard stillCurrent() else {
            EngineLog.emit("[Passthrough] load superseded during the detour; session left as it is", category: .engine)
            return false
        }
        savedRate.withLock { saved in
            if saved == nil { saved = session.preferredSampleRate }
        }
        do { try session.setPreferredSampleRate(Double(transport.sampleRate)) } catch {
            EngineLog.emit("[Passthrough] sample rate \(transport.sampleRate) refused: \(error)", category: .engine)
        }
        // TrueHD's transport: eight channels, asked after the rate (the order that landed 8 at 192 kHz).
        // Two-channel bursts keep no preference at all (`clearChannelPreference`).
        if transport.channels > 2 {
            ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: session.preferredOutputNumberOfChannels)
            do { try session.setPreferredOutputNumberOfChannels(transport.channels) } catch {
                EngineLog.emit("[Passthrough] \(transport.channels) channels refused: \(error)", category: .engine)
            }
        }
        try? await Task.sleep(nanoseconds: UInt64(settleSeconds * 1_000_000_000))
        let rate = Int(session.sampleRate.rounded())
        let channels = session.outputNumberOfChannels
        let ready = rate == transport.sampleRate && channels >= transport.channels
        EngineLog.emit(
            "[Passthrough] output \(ready ? "ready" : "NOT ready") in \(Int(Date().timeIntervalSince(started) * 1000))ms: "
            + "rate \(rate) channels \(channels) (asked \(transport)) ports \(session.currentRoute.outputs.map(\.portName))",
            category: .engine)
        return ready
    }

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
            EngineLog.emit("[Passthrough] sample rate preference handed back (\(rate))", category: .engine)
        } catch {
            EngineLog.emit("[Passthrough] sample rate hand-back failed: \(error)", category: .engine)
        }
    }

    @MainActor
    private static func playMATDetour(seconds: Double) async {
        let item = AVPlayerItem(url: AtmosOutputActivator.silentAtmosStream)
        let player = AVQueuePlayer()
        let looper = AVPlayerLooper(player: player, templateItem: item)
        player.play()
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        player.pause()
        looper.disableLooping()
        player.removeAllItems()
    }
    #else
    @MainActor
    static func prepare(_ transport: BitstreamTransport, stillCurrent: () -> Bool) async -> Bool { false }
    nonisolated static func restoreSampleRate() {}
    #if os(iOS)
    nonisolated static func clearChannelPreference(_ session: AVAudioSession) {}
    #endif
    #endif
}
