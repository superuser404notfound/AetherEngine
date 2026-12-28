import Foundation

extension AetherEngine {
    /// The stream a live session moves to when the one it plays is absent: the same language first, no audio
    /// description unless one was playing, then the same codec and channel count, then the earliest. Nil when none
    /// of the streams that still deliver is a track of this session.
    nonisolated static func liveAudioSuccessor(tracks: [TrackInfo], active: TrackInfo?, delivering: [Int]) -> Int? {
        func language(_ track: TrackInfo) -> String {
            let tag = track.language?.lowercased() ?? ""
            return tag == "und" ? "" : tag
        }
        func rank(_ track: TrackInfo) -> Int {
            guard let active else { return 0 }
            return (language(track) == language(active) ? 0 : 8)
                + (track.isVisualImpaired && !active.isVisualImpaired ? 4 : 0)
                + (track.codec == active.codec ? 0 : 2) + (track.channels == active.channels ? 0 : 1)
        }
        return tracks.filter { delivering.contains($0.id) && $0.id != active?.id }
            .min { (rank($0), $0.id) < (rank($1), $1.id) }?.id
    }

    /// The native track moved to another stream without a pick, or back to the chosen one.
    func noteLiveAudioStreamChanged(to stream: Int, chosen: Int, tracks: [TrackInfo]) {
        if !audioTracks.contains(where: { $0.id == stream }) { audioTracks += tracks.filter { $0.id == stream } }
        liveAudioStandInFor = stream == chosen ? nil : chosen
        if activeAudioTrackIndex != stream { activeAudioTrackIndex = stream }
    }

    /// Another stream than the played one belongs where a software live session's playhead is: the chosen one again, or
    /// one that stands in for it while the source leaves it out. A stream the session keeps takes over in place.
    /// Otherwise the host gets the session back for a fresh open, which probes the source as it is now. Either way it
    /// does not play on silent.
    ///
    /// The host calls again until the right stream plays, so whatever cannot be done now is simply left. That covers a
    /// pick of the viewer under way, a move that failed a moment ago, and a request for a fresh session that would come
    /// too soon after the last one (`LiveAudioLossSpacing`).
    func handleLiveAudioAnswer(_ answer: LiveAudioPresence.Answer, host: SoftwarePlaybackHost) {
        let now = ProcessInfo.processInfo.systemUptime
        guard audioSelectionTask == nil, now - (liveAudioMoveFailedAt ?? -.infinity) >= Self.liveAudioMoveRetrySeconds,
              let chosen = host.liveReplayContext.chosenAudioStream else { return }
        guard case .standIn(let delivering, let program) = answer else {
            if answer == .chosen {
                moveLiveAudio(to: Int(chosen), program: nil, host: host, because: "the chosen live audio stream delivers again")
            }
            return
        }
        // A stream the source added after the open becomes a track of the session when it is needed.
        let known = Set(audioTracks.map(\.id))
        audioTracks += host.liveAudioTrackInfos.filter { !known.contains($0.id) && delivering.contains(Int32($0.id)) }
        if liveAudioRefused.program != program { liveAudioRefused = (program, []) }
        let inPlace = delivering.filter { host.canSwitchLiveAudioInPlaceOnceTheClockStarts(to: $0) }.map { Int($0) }
            .filter { !liveAudioRefused.streams.contains($0) }
        if let next = Self.liveAudioSuccessor(tracks: audioTracks, active: audioTracks.first { $0.id == Int(chosen) },
                                              delivering: inPlace) {
            moveLiveAudio(to: next, program: program, host: host, because: "live audio stream \(chosen) is absent while others carry on")
            return
        }
        guard liveAudioAskedForProgram != program, liveAudioLossSpacing.mayAsk() else { return }
        let refusals = delivering
            .map { "stream \($0): \(host.liveAudioSwitchRefusalReason(to: $0) ?? "the move to it failed")" }
            .joined(separator: "; ")
        EngineLog.emit(
            "[AetherEngine] live audio stream \(chosen) is absent and the sound is on a stream "
            + "this session cannot take in place (\(refusals)); publishing liveSourceReset to host",
            category: .engine)
        liveAudioAskedForProgram = program
        liveAudioLossSpacing.noteAsked()
        liveSourceReset.send()
    }

    nonisolated static let liveAudioMoveRetrySeconds = 2.0

    /// Switches a software live session in place without touching the choice. A stream that cannot be taken is left out
    /// for the rest of `program`, so the next one gets its turn. A pick of the viewer that comes in
    /// meanwhile runs right after it.
    private func moveLiveAudio(to next: Int, program: Int?, host: SoftwarePlaybackHost, because reason: String) {
        // Before the clock has started nothing can move. The host asks again.
        if host.canSwitchLiveAudioInPlaceOnceTheClockStarts(to: Int32(next)), !host.canSwitchLiveAudioInPlace(to: Int32(next)) { return }
        EngineLog.emit("[AetherEngine] \(reason); moving to stream \(next) in place", category: .engine)
        let epoch = audioSelectionEpoch
        audioSelectionTask = Task { @MainActor [weak self] in
            let outcome = await host.switchLiveAudioInPlace(to: Int32(next))
            guard let self, self.audioSelectionEpoch == epoch else { return }
            self.audioSelectionTask = nil
            guard !Task.isCancelled, self.softwareHost === host else { return }
            if outcome == .switched {
                self.noteLiveAudioSwitchedInPlace(host: host)
                self.liveAudioStandInFor = host.liveReplayContext.chosenAudioStream.map { Int($0) }.flatMap { $0 == next ? nil : $0 }
            } else {
                self.liveAudioMoveFailedAt = ProcessInfo.processInfo.systemUptime
                if case .unavailable = outcome, let program, self.liveAudioRefused.program == program {
                    self.liveAudioRefused.streams.insert(next)
                }
                EngineLog.emit("[AetherEngine] the move to stream \(next) did not happen (\(outcome))", category: .engine)
            }
            if let pick = self.pendingAudioSelection {
                self.pendingAudioSelection = nil
                self.selectAudioTrack(index: pick)
            }
        }
    }
}
