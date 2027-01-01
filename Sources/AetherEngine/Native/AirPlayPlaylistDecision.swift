import AVFoundation
import Foundation

/// Pure playlist choice for the wireless-AirPlay loopback rewrite (#86, #227). Kept separate and pure
/// so the gate is testable offline, matching `MasterFallbackDecision` / `StartupReadinessGate`.
///
/// #86 rewrites the loopback playback URL to the device's LAN IP (the receiver cannot reach 127.0.0.1)
/// and originally forced the MEDIA playlist for every source, on DrHurt's caveat that "AVPlayer will
/// reject a DV/HDR master playlist on an SDR receiver and will not automatically switch". That caveat is
/// about the HDR/DV variant, not about masters as such, but the blanket downgrade also dropped the
/// master-only `EXT-X-MEDIA:TYPE=SUBTITLES` renditions, so `setNativeSubtitleSelected(track:)` had no
/// legible group to select against and native subtitles never reached any receiver (#227, thatcube).
///
/// **What an Apple TV 4K receiver accepts, measured 2026-07-27** (iPhone 17 Pro, DV P8.1 4K source; the
/// receiver fetches for itself, its own address shows up in the server log):
///
/// | Receiver output format | Master handed over | Result |
/// | --- | --- | --- |
/// | 4K SDR, Match Dynamic Range on | SDR 1080p H.264 | plays, subtitles travel |
/// | 4K SDR, Match Dynamic Range on | SDR 720p HEVC | plays |
/// | 4K SDR, Match Dynamic Range on | 4K PQ, every variation tried | refused |
/// | fixed 4K Dolby Vision | 4K PQ + DV `SUPPLEMENTAL-CODECS` | plays, subtitles travel |
///
/// The receiver's own output mode decides it, exactly as DrHurt wrote in #86 ("TV MUST be in HDR or DV
/// mode to accept any non-SDR content via AirPlay"). Match Dynamic Range does not count: it switches only
/// when tvOS decides the content warrants it and evidently never does for AirPlay content, so a receiver
/// configured that way sits in SDR and refuses an HDR master. That is the same rule the engine already
/// applies locally, where `resolveUseMasterPlaylist` serves media for an HDR source on a panel that is not
/// in HDR mode. Against the parked receiver, dropping the DV `SUPPLEMENTAL-CODECS`, clamping the declared
/// `BANDWIDTH`, omitting `RESOLUTION` and declaring `HDCP-LEVEL=TYPE-1` each changed nothing, and
/// declaring the range as SDR was disproven in #98 Stage 1.5, so there is nothing to gain by dressing the
/// manifest up: what the variant filter wants is a receiver that can present the range.
///
/// The master is therefore always offered. A receiver that will not take it usually fails silently
/// (AE#1541 is one that did not), with no `-11868`, no failed item, and the rate flickering to `playing` for one tick so even `hasEverPlayed`
/// latches, which is why `AetherEngine`'s progress watchdog is the thing that catches it (`receiverStart`):
/// 2.5 s paused against the play intent, or five seconds in all, without the receiver fetching a segment
/// reloads the LAN media playlist, and that receiver is remembered for the rest of the process so it is
/// never made to wait again. Offering the master a second time to exploit the
/// output switch the first attempt triggers was tried on device and changed nothing but the wait.
enum AirPlayPlaylistDecision {

    /// Which of the loopback server's playlists is handed to a wireless AirPlay receiver.
    enum ReceiverPlaylist: Equatable {
        /// The playlist the session resolved locally, subtitle renditions included.
        case master
        /// `media.m3u8`: no renditions, the manifest that asks the least of a receiver. An LG TV refused it too (AE#1356).
        case media
    }

    /// - Parameters:
    ///   - servingMasterPlaylist: what `HLSVideoEngine.start()` resolved for local playback. When it is
    ///     already the media playlist there is no master to hand over.
    ///   - sourceIsHDR: the served variant advertises HDR (`HLSVideoEngine.servedSourceIsHDR`). Must be the
    ///     real `VIDEO-RANGE`, not the DV-capability-inflated `sourceIsHDR`, or SDR content on a DV-capable
    ///     device takes the HDR branch and the renditions are dropped for no reason.
    ///   - receiverRefusedHDRMaster: this receiver already failed to start on an HDR master this process.
    ///     Skips the offer and the watchdog wait it would cost again.
    ///   - appInBackground: the app is not in the foreground (AE#1217 device run). A receiver that
    ///     refuses an HDR master parks the player at paused, and iOS refuses every later start from the
    ///     background, so the fallback to the media playlist could never play: the TV stayed black.
    ///     The media playlist goes first there.
    ///   - receiverAcceptedHDRMaster: this receiver already started on an HDR master this process, so the
    ///     background has nothing to fear from offering it again, and its subtitle renditions travel.
    static func playlistForReceiver(
        servingMasterPlaylist: Bool,
        sourceIsHDR: Bool,
        receiverRefusedHDRMaster: Bool = false,
        appInBackground: Bool = false,
        receiverAcceptedHDRMaster: Bool = false
    ) -> ReceiverPlaylist {
        guard servingMasterPlaylist else { return .media }
        guard sourceIsHDR else { return .master }
        if receiverRefusedHDRMaster { return .media }
        return appInBackground && !receiverAcceptedHDRMaster ? .media : .master
    }

    /// Whether the playlist handed to the receiver carries the `EXT-X-MEDIA:TYPE=SUBTITLES` renditions.
    static func carriesSubtitleRenditions(_ playlist: ReceiverPlaylist) -> Bool {
        playlist == .master
    }

    /// Whether a wireless-AirPlay route change has to reload the session so the playback URL is re-resolved
    /// for the new route (#86, and #316 for the second case).
    ///
    /// The `nativeRemoteHLS` bypass was excluded wholesale on the premise that remote HLS is already
    /// receiver-reachable, which held as long as the bypass could only ever play the origin URL. #316 gave
    /// it a second shape: with text sidecars declared at load, the bypass plays a master the engine serves
    /// from its own loopback origin, and that address means nothing on the receiver. So the discriminator
    /// is not the backend, it is where the session's playback URL points.
    ///
    /// Both edges reload, matching the loopback path: engaging swaps the loopback host for the LAN IP,
    /// ending puts the session back on 127.0.0.1 rather than leaving it depending on a LAN address that
    /// outlives the receiver.
    ///
    /// - Parameters:
    ///   - isRemoteHLSBypass: `LoadOptions.nativeRemoteHLS` for the loaded session.
    ///   - bypassServesLoopbackOrigin: a `RemoteHLSStandIn` is mounted, so the bypass is playing the
    ///     engine's rewritten master off the loopback instead of the origin URL. Meaningless off the bypass.
    static func routeChangeNeedsReload(isRemoteHLSBypass: Bool,
                                       bypassServesLoopbackOrigin: Bool) -> Bool {
        guard isRemoteHLSBypass else { return true }
        return bypassServesLoopbackOrigin
    }

    /// How a session crosses a wireless-AirPlay route change onto its new playback URL.
    enum RouteChangeHop: Equatable {
        /// `reloadAtCurrentPosition`: the session is rebuilt at the playhead, which reopens the source.
        case rebuild
        /// The player's item is swapped onto the new address while the session goes on serving.
        case swapItem
    }

    /// A rebuild reopens the source, and two kinds of session cannot be reopened where they are. A
    /// sequential origin can only be read again from byte 0. A forward-only custom source, which is what
    /// the live HLS ingest hands the pipeline, cannot be rebuilt at all: `reloadAtCurrentPosition`
    /// refuses it (#526), so the route change did nothing and the receiver was left on 127.0.0.1, which
    /// it cannot reach, and played nothing. Neither needs a rebuild. The loopback server listens on every
    /// interface and keeps the segments it cut, so only the address the player is handed has to change.
    ///
    /// AE#1150: an on-demand session going onto a wireless receiver swaps as well. The rebuild reopened
    /// the source for nothing (2.3 s on a cloud MKV before the receiver saw the LAN address). The way
    /// back to the device still rebuilds, because that picks the playlist and display criteria for the
    /// local panel again, and so does a live URL session, so it rejoins at the edge.
    ///
    /// AE#1213: the way back swaps too when the session went onto the receiver by a swap. Its playlist
    /// and display criteria are still the ones it chose for the local panel, so the local item it played
    /// before is the right one to return to, and a rebuild only reopened the source again: 6 to 16 s on a
    /// DASH title read from a CDN, past the host's start deadline, while the receiver, left with nothing
    /// to play, dropped the route and set off the next edge. A session that was built for the receiver
    /// (loaded while AirPlay was already on) has no local item and still rebuilds.
    static func routeChangeHop(sequentialOrigin: Bool,
                               isLive: Bool,
                               isCustomSource: Bool,
                               customSourceIsSeekable: Bool,
                               toWirelessReceiver: Bool,
                               hasLocalItem: Bool = false) -> RouteChangeHop {
        if sequentialOrigin && !isLive { return .swapItem }
        if isCustomSource && !customSourceIsSeekable { return .swapItem }
        if toWirelessReceiver && !isLive { return .swapItem }
        if !toWirelessReceiver && hasLocalItem && !isLive { return .swapItem }
        return .rebuild
    }

    /// AE#1213 review: the item remembered on the way out is the way back only while the session still
    /// serves the playlist it served then. A receiver that refused the master moved the session to the
    /// media playlist, tore the I-frame rendition down and latched the refusal as the local panel's, and
    /// only a rebuild resets that. No remembered item, or no session, is never a match.
    static func localItemStillServed(rememberedMaster: Bool?, servingMasterNow: Bool?) -> Bool {
        guard let rememberedMaster, let servingMasterNow else { return false }
        return rememberedMaster == servingMasterNow
    }

    /// What the progress watchdog makes of a receiver that was handed a master (AE#1150).
    enum ReceiverStart: Equatable {
        /// The receiver fetched a segment or the clock moved: it took the playlist.
        case started
        /// It did not, and the media playlist goes in.
        case refused
        /// Too early to tell.
        case keepWatching
    }

    /// How long the player may sit paused against the viewer's play intent, with the receiver fetching
    /// nothing, before the master counts as refused (AE#1150). A refusing receiver drops the sender's
    /// player to paused within 0.14 s (field log, Mac mini receiver), and one that takes the master
    /// fetches its init segment within about a second (device log 2026-07-27, Apple TV 4K).
    static let refusalGraceSeconds: Double = 2.5

    /// Clock movement that counts as the receiver playing, matching the watchdog's earlier check.
    static let startedClockAdvance: Double = 0.5

    /// Whether a start the receiver did not make says anything about the receiver. It does not when the
    /// item failed on this side or the session is in `.error` (a refusal that names itself, `isReceiverRefusal`,
    /// has its own way in): a loopback server iOS reclaimed while the
    /// app was suspended answers -1004, the clock stands still and nothing is fetched, which reads exactly
    /// like a refusal. Judged as one, it booked an Apple TV that had just played HEVC as refusing both HEVC
    /// and HDR masters (AE#1217 device run, 2026-12-07). The item failure has its own recovery path.
    static func receiverStartIsJudgeable(itemFailed: Bool, sessionErrored: Bool) -> Bool {
        !itemFailed && !sessionErrored
    }

    /// AE#1356: the failure an LG TV answers a playlist with, `AVError.externalPlaybackNotSupportedForAsset`.
    /// It names the receiver, so unlike any other item failure it is a verdict on what was handed over.
    static func isReceiverRefusal(_ error: NSError?) -> Bool {
        guard let error, error.domain == AVFoundationErrorDomain else { return false }
        return error.code == AVError.Code.externalPlaybackNotSupportedForAsset.rawValue
    }

    /// AE#1541: an Apple TV in SDR can also fail the sender's item with the display refusal (`-11868`,
    /// `-11848`) instead of staying silent. With the master on the receiver it is that screen's answer.
    /// It names no receiver, so it counts only until the item's clock has run: the flicker to
    /// `.playing` is not a start, and a title that did play keeps the confirmation.
    static func isReceiverDisplayRefusal(_ error: NSError, clockMoved: Bool) -> Bool {
        !clockMoved && error.domain == AVFoundationErrorDomain
            && MasterFallbackDecision.isDisplayRejectionCode(error.code)
            && MasterFallbackDecision.isMasterRejection(error)
    }

    /// AE#1356: how long a receiver that refused the master gets on the media playlist. Nothing is left
    /// to try after it, so a slow start costs more here than a late verdict.
    static let mediaStartDeadlineSeconds: Double = 15

    /// The same reading for the media playlist, judged by the deadline alone.
    static func mediaReceiverStart(elapsed: Double, clockAdvanced: Double,
                                   receiverFetchedSegment: Bool) -> ReceiverStart {
        receiverStart(elapsed: elapsed, clockAdvanced: clockAdvanced,
                      receiverFetchedSegment: receiverFetchedSegment,
                      pausedAgainstIntentFor: 0, deadline: mediaStartDeadlineSeconds)
    }

    /// Whether the start watch holds its verdict. A paused session's receiver fetches nothing and its clock
    /// stands still exactly like a refusal, and the fallback would resume it against the viewer's pause.
    /// A call or Siri pauses the player too and leaves the play intent up, so `mayPlay` is the host's
    /// `playsAfterSwap`, not the intent alone (AE#1541). The media watch also waits in the background, where
    /// iOS refuses a start (AE#1356).
    static func startWatchWaits(servedMaster: Bool, mayPlay: Bool, backgrounded: Bool) -> Bool {
        !mayPlay || (!servedMaster && backgrounded)
    }

    static func receiverStart(elapsed: Double,
                              clockAdvanced: Double,
                              receiverFetchedSegment: Bool,
                              pausedAgainstIntentFor: Double,
                              deadline: Double) -> ReceiverStart {
        if receiverFetchedSegment || clockAdvanced >= startedClockAdvance { return .started }
        if pausedAgainstIntentFor >= refusalGraceSeconds || elapsed >= deadline { return .refused }
        return .keepWatching
    }

    /// The loopback URL rewritten for the receiver: same port and query, the device's LAN IP for the host
    /// (the receiver cannot reach 127.0.0.1), and the path of the chosen playlist. `.master` keeps whatever
    /// the session resolved. The playlists' `EXT-X-MEDIA` and segment URIs are relative, so everything
    /// resolves against the LAN base with no further work.
    static func receiverURL(base: URL, lanIP: String, playlist: ReceiverPlaylist) -> URL? {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.host = lanIP
        if playlist == .media {
            // Swap only the playlist name and keep whatever precedes it: the server puts a
            // per-session token in front of every path, and overwriting the whole path here
            // would send the receiver to an address the server refuses.
            var parts = (components?.path ?? "").split(separator: "/", omittingEmptySubsequences: true)
            if !parts.isEmpty { parts.removeLast() }
            components?.path = "/" + (parts + ["media.m3u8"]).joined(separator: "/")
        }
        return components?.url
    }
}
