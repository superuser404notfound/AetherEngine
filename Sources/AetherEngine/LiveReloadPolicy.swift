import Foundation

/// One video media playlist response built for the item that asked for its placement: the attach and
/// playlist generation it was built for, the segment it starts at, and what it lists, as printed (each
/// `EXTINF` and the `HOLD-BACK` in milliseconds; no holdback for a window served as finite). The server
/// publishes it once the response is written (`VideoSegmentProvider.publishFirstLiveWindow`).
struct FirstLiveWindowCandidate: Equatable, Sendable {
    let attach: Int
    let generation: Int
    let firstVisible: Int
    let entryMilliseconds: [Int]
    let holdBackMilliseconds: Int?
}

/// Where the first live playlist an item loaded leaves AVPlayer
/// (`VideoSegmentProvider.requestFirstLiveWindowPlacement`).
struct FirstLiveWindowPlacement: Equatable, Sendable {
    /// Segments the playlist listed.
    let entryCount: Int
    /// Their served `EXTINF` values summed, in milliseconds.
    let listedMilliseconds: Int
    /// The served `HOLD-BACK` in milliseconds; nil for a window served as finite (`ENDLIST`).
    let holdBackMilliseconds: Int?
    /// Whether AVPlayer starts past the playlist's first segment (`LiveReloadPolicy.playerJoinsPastWindowHead`).
    let joinsPastHead: Bool
}

/// Positioning policy for pipeline reloads (audio-track switch, background-return reopen). Pure decisions, testable and centralized so the rule cannot drift across `reloadWithAudioOverride`'s two backend branches and `reloadAtCurrentPosition`.
///
/// Live rules exist because of a device-verified stall (tvOS 26, Jellyfin live `stream.ts`, 2026-06): reloading a live session against the same URL caused Jellyfin to re-serve its transcode backlog (~60 s, segments 0..19) at I/O speed before AVPlayer's first playlist fetch. The pre-readiness seek-to-0 then pointed 60 s behind the live edge while AVPlayer targeted edge-minus-holdback; the item fetched init.mp4 + all segments but never reached `readyToPlay`, parking in `waitingToPlay` forever (frozen frame). Fix: treat any live reload as a fresh join -- no stale-clock resume, no explicit start seek.
enum LiveReloadPolicy {

    /// Start position handed to `loadNative` / `loadSoftware` / `load(url:)`.
    ///
    /// - VOD: pre-reload playhead; positions <= 1 s collapse to nil to skip the seek at head.
    /// - Live: always nil. The DVR window restarts at rejoin; a position would be stale and could wedge AVPlayer against the backlog.
    static func resumePosition(isLive: Bool, currentTime: Double) -> Double? {
        if isLive { return nil }
        return currentTime > 1 ? currentTime : nil
    }

    /// Whether the native host should skip its explicit initial seek and let AVPlayer choose the join position.
    ///
    /// - Live REJOIN: true. Skipping gives AVPlayer edge-minus-holdback (3x TARGETDURATION), same as `loadRemoteHLS`. The zero-tolerance seek-to-0 is the prime suspect for the never-ready AVPlayerItem against Jellyfin's backlog.
    /// - Initial live JOIN: false. The first manifest is held until the 2-segment startup cushion exists; seg0 is already the cushioned edge; the explicit seek-to-0 reinforces it (device-verified; do not change).
    ///   A join the connect-backlog hold covers makes that seek only once its first playlist shows the head is where AVPlayer starts (`playerJoinsPastWindowHead`). A first playlist that holds the backlog leaves the item to AVPlayer, as a rejoin does, so no seek-to-0 meets a deep backlog window.
    /// - VOD: false. Explicit seek makes replay-from-beginning land at 0:00.
    static func skipInitialSeek(isLive: Bool, isRejoin: Bool) -> Bool {
        isLive && isRejoin
    }

    /// Whether a native live load holds its first manifest while a connect backlog lands, and leaves
    /// its mount seek to the first playlist the item loads (`VideoSegmentProvider.armConnectBacklogHold`,
    /// `requestFirstLiveWindowPlacement`).
    ///
    /// - Initial live join with no start position: true.
    /// - Live rejoin: false. It already leaves the placement to AVPlayer.
    /// - Explicit start position: false. The host chose the place and its seek stays, so a hold would
    ///   only deepen the window that seek points into.
    /// - VOD: false.
    static func holdsFirstServeForConnectBacklog(isLive: Bool, isRejoin: Bool, startPosition: Double?) -> Bool {
        isLive && !isRejoin && startPosition == nil
    }

    /// Whether AVPlayer, joining a live playlist on its own, starts past the playlist's first segment.
    ///
    /// AVPlayer joins at the latest segment that still has the holdback of media from its start to the
    /// playlist's end (RFC 8216: never inside the holdback). Measured on the loopback route: a
    /// 9-segment window of 2 s segments with a 9 s holdback joined at its fifth segment. So it starts
    /// past the head exactly when the segments after the head hold the holdback between them.
    ///
    /// Judged as served: each `EXTINF` and the `HOLD-BACK` in whole milliseconds, the precision the
    /// playlist prints them at, so a sum that rounds onto the holdback counts as reaching it.
    static func playerJoinsPastWindowHead(entryMilliseconds: [Int], holdBackMilliseconds: Int) -> Bool {
        guard entryMilliseconds.count >= 2, holdBackMilliseconds > 0 else { return false }
        return entryMilliseconds.dropFirst().reduce(0, +) >= holdBackMilliseconds
    }

    /// AE#1304: playback advance after a live-only stall before sampling the catch-up target,
    /// so a burst arriving with the resume is not split on the first tick.
    static let stallCatchUpLeadSeconds: Double = 0.5

    /// AE#1304: the item's seekable end can already exclude HOLD-BACK. Subtract it
    /// once from the producer's edge on the session axis, even across an item swap.
    ///
    /// Nil unless the target is more than one target duration ahead. A viewer at the edge sits
    /// between HOLD-BACK and HOLD-BACK plus one segment behind the producer, so a smaller gap is
    /// the ordinary sawtooth, not a backlog, and a seek over it would only drop content after a
    /// hiccup. The margin also keeps an outage swap from replaying: AVPlayer joins at a segment
    /// start, at most one segment before the target. The software route holds the same band
    /// (`SoftwareLiveHoldback.resumeCatchUpSpanSeconds`).
    static func catchUpTarget(after held: Double, resident: ClosedRange<Double>,
                              targetDuration: Int, cushion: Double?) -> Double? {
        let holdBack = LiveEdgePolicy.holdBackSeconds(
            targetDuration: targetDuration, edgeCushionSeconds: LiveEdgePolicy.edgeCushion(cushion))
        let target = max(resident.lowerBound, resident.upperBound - holdBack)
        return target - held > Double(targetDuration) ? target : nil
    }

    /// AE#1304: whether a stall began where the source ran dry, the only stall a catch-up answers.
    ///
    /// AVPlayer starves at the end of the playlist it last loaded, which trails the producer by at
    /// most one segment. A viewer further back stalled for some other reason: a timeshift kept past
    /// an expired DVR lease, or a recording watched from its start (`liveJoinsAtPlaylistStart`).
    /// Moving that viewer to live would skip what they chose to watch.
    static func stallStartsAtEdge(playhead: Double, ceiling: Double, targetDuration: Double) -> Bool {
        ceiling - playhead <= targetDuration
    }

    /// AE#1304: whether the item can seek far enough toward `target` to spend the one catch-up on it.
    ///
    /// An item that has not reloaded its playlist since the burst ends just ahead of the playhead. A
    /// seek there took the viewer 0.5 s on (held 9.99, landed 11.0) and left the backlog behind. So
    /// the move has to clear one target duration, the bar `catchUpTarget` sets for the target itself.
    /// Until then the catch-up stays pending, within `stallCatchUpExpired`.
    static func catchUpReachesTarget(playhead: Double, edge: Double, target: Double,
                                     targetDuration: Double) -> Bool {
        min(edge, target) - playhead > targetDuration
    }

    /// AE#1328: whether a pending stall catch-up has run out.
    ///
    /// A quiet source gets one target duration of playback past the held place to deliver. When
    /// that is over and the segment cache holds nothing to catch up to, the stall is retired, so a
    /// segment that comes much later does not move the viewer. When the backlog is already in the
    /// cache, the catch-up waits for AVPlayer's own view of the edge instead: that view and these
    /// checks run on the main actor while AVPlayer plays on, and a main actor back 4 s late saw the
    /// backlog resident (to 30.02) with the item's edge still at 1.02 and retired it (CI: held 7.88,
    /// edge 34, landed 12.16, no move). `stallCatchUpHardLimitTargetDurations` bounds that wait.
    static func stallCatchUpExpired(held: Double, playhead: Double, targetDuration: Double,
                                    backlogResident: Bool) -> Bool {
        let played = playhead - held
        if played > targetDuration * stallCatchUpHardLimitTargetDurations { return true }
        return played > targetDuration && !backlogResident
    }

    /// AE#1328: how long, in target durations of playback, a catch-up with its backlog resident may
    /// wait for AVPlayer's edge before it is retired anyway.
    static let stallCatchUpHardLimitTargetDurations: Double = 4

    /// AE#442: where a live REJOIN that swapped the item IN PLACE should come back.
    ///
    /// The rules above describe a reload that rebuilt the pipeline: `HLSVideoEngine` and its segment
    /// cache went with `stopInternal`, so the pre-reload position is not discarded, it stops existing.
    /// The stage-2 / #65 recovery reload is a different animal. It calls `host.load(inPlaceSwap: true)`
    /// under a session that stays whole: same producer, same cache, same served playlist. A playhead
    /// parked minutes inside the DVR window is still resident content at the moment that reload picks
    /// its join point, and rejoining at the edge throws away something that is provably still there.
    ///
    /// `behindWhenLastAdvancing` is deliberately NOT the live `behindLiveSeconds`. A stall inflates
    /// that by its own duration (the edge runs on while the playhead does not), so at the moment of a
    /// recovery it cannot tell a viewer parked in the window from an edge viewer whose picture just
    /// froze. The last sample where the clock actually moved can.
    ///
    /// `targetDurationSeconds` is the threshold rather than an invented constant: the edge advances one
    /// segment at a time, so a healthy playhead's distance from it oscillates within exactly one
    /// TARGETDURATION by construction. Beyond that the distance is a position, not the oscillation.
    ///
    /// Returns nil for every case that must keep today's edge rejoin: not live, no cache that can vouch
    /// for the position (remote-HLS live and the software live path both pass `residentRange: nil`), or
    /// a viewer who was at the edge anyway.
    static func recoveryRejoinPosition(
        isLive: Bool,
        playhead: Double,
        behindWhenLastAdvancing: Double,
        residentRange: ClosedRange<Double>?,
        targetDurationSeconds: Double?
    ) -> Double? {
        guard isLive, let range = residentRange else { return nil }
        // No served TARGETDURATION means no live playlist of ours to reason about; keep the edge rejoin.
        guard let targetDuration = targetDurationSeconds,
              behindWhenLastAdvancing > targetDuration else { return nil }
        // Clamped rather than refused: a position that slid out from under the stall is gone, and the
        // oldest surviving second is a far better answer for a viewer who was minutes back than the edge.
        return Swift.min(Swift.max(playhead, range.lowerBound), range.upperBound)
    }
}
