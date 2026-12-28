import Foundation
import CoreGraphics

extension AetherEngine {

    /// The 2026-09-02 Whole Title trace opened 30 software decoders in 20 seconds while
    /// scrubbing three resident 100 MB segments and back. Six keeps that small working set
    /// warm; each extractor maps its segment file (audit SEG-2), so the entries hold clean
    /// file-backed pages rather than heap copies, and the bound remains fixed.
    nonisolated static let scrubThumbnailExtractorLimit = 6

    /// How much decoded picture the open still decoders may cover between them, in coded pixels.
    /// Six 1920x1088 decoders fit, so a 1080p source keeps its whole LRU warm. A 4K decoder holds
    /// 100 to 160 MB of reference frames, and AE#1059 measured six of them at 750 MB on an Apple TV
    /// 4K, so a 4K source keeps one open and the others close down to their cached stills.
    nonisolated static let scrubDecoderPixelBudget = 6 * 1920 * 1088

    public func clearResidentPreviewFrames() {
        for entry in scrubThumbnailExtractors {
            Task { await entry.extractor.clearResidentPreviewCache() }
        }
    }

    /// Closes every scrub-still decoder now and returns once they are closed. Call it when the
    /// scrub ends. The extractors and their cached stills stay, so the next request answers from
    /// the cache or reopens its decoder. Playback is untouched (AE#1059). On a software session this
    /// includes the decoder that serves stills from the packet cache or the live DVR ring, which the
    /// next still builds again (AE#1153).
    public func releaseScrubPreviewDecoders() async {
        let extractors = scrubThumbnailExtractors.map(\.extractor)
        let host = softwareHost
        await withTaskGroup(of: Void.self) { group in
            for extractor in extractors {
                group.addTask { await extractor.releaseDecoder() }
            }
            if let host {
                group.addTask { await host.releaseStillDecoder() }
            }
        }
        scrubToneMapper.resetInBackground()
    }

    /// Keeps the open decoders inside `scrubDecoderPixelBudget` before `incoming` decodes. The
    /// newest entries keep theirs; `incoming` counts at the size it last decoded at, or at the
    /// largest size any entry knows when it never opened, so the budget holds before the open
    /// rather than after it. Closing waits for the decode queue of each released extractor.
    func enforceScrubDecoderBudget(before incoming: FrameExtractor) async {
        let entries = scrubThumbnailExtractors.map(\.extractor)
        var largest = 0
        var states: [(extractor: FrameExtractor, open: Int)] = []
        for extractor in entries {
            largest = max(largest, await extractor.knownDecoderPixelArea)
            // A first open still in flight knows no area yet; count it at the largest one known.
            let budgeted = await extractor.budgetedDecoderPixelArea
            let mayBeOpen = await extractor.decoderMayBeOpen
            let open = budgeted == 0 && mayBeOpen ? -1 : budgeted
            states.append((extractor, open))
        }
        let incomingKnown = await incoming.knownDecoderPixelArea
        let released = Self.scrubDecodersToRelease(
            newestLast: states.map { $0.extractor === incoming ? 0 : ($0.open < 0 ? max(largest, 1) : $0.open) },
            incomingArea: incomingKnown > 0 ? incomingKnown : largest)
        guard !released.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for index in released {
                let extractor = states[index].extractor
                group.addTask { await extractor.releaseDecoder() }
            }
        }
    }

    /// Indices into `newestLast` (open decoder areas, oldest first, 0 for a closed one) whose
    /// decoders close so they fit the budget next to `incomingArea`. Newest first wins.
    nonisolated static func scrubDecodersToRelease(newestLast areas: [Int], incomingArea: Int,
                                                   budget: Int = scrubDecoderPixelBudget) -> [Int] {
        var used = incomingArea
        var released: [Int] = []
        for index in areas.indices.reversed() where areas[index] > 0 {
            if used + areas[index] > budget { released.append(index) } else { used += areas[index] }
        }
        return released
    }

    /// Timestamped production preview. All reads come from existing resident
    /// bytes; a missing target never opens a second connection or seeks playback.
    public func scrubPreviewFrame(atSeconds seconds: Double, refined: Bool, maxWidth: Int = 320,
                                  isCancelled: @escaping @Sendable () -> Bool) async -> ScrubFrame? {
        guard seconds.isFinite, !Task.isCancelled, !isCancelled() else { return nil }
        let gen = loadGeneration
        guard let session = nativeVideoSession else {
            guard let host = softwareHost else { return nil }
            if softwareStillsFromLocalFile {
                let result = await localSoftwareStill(atSessionSeconds: seconds, refined: refined,
                                                      maxWidth: maxWidth, isCancelled: isCancelled)
                guard gen == loadGeneration, !Task.isCancelled, !isCancelled(),
                      let result, let actual = result.actualSeconds else { return nil }
                return ScrubFrame(image: result.image, actualSeconds: actual, refined: refined)
            }
            let result = await host.scrubPreviewFrame(atSessionSeconds: seconds, refined: refined,
                                                     maxWidth: maxWidth, isCancelled: isCancelled)
            return gen == loadGeneration && !Task.isCancelled && !isCancelled() ? result : nil
        }
        guard session.yieldsStills else { return nil }
        // Freeze both axes. VOD segment indices use the plan's keyframe origin;
        // the segment's bytes retain their own epoch normalization after restart.
        let origin = sourcePresentationOrigin
        let live = isLive
        // Live: the same stable session-to-output shift `liveScrubThumbnail` uses (#712), frozen
        // here so the request and its result convert on one axis even if the shift moves meanwhile.
        let liveShift = liveSessionShiftSeconds
        let sourceTarget = PresentationAxis.source(displayTime: seconds, origin: origin)
        let output = live ? seconds - liveShift
            : sourceTarget - session.firstKeyframeSeconds
        let planOrigin = session.firstKeyframeSeconds - origin
        // A finger on the scrubber waits for these three, so they run at `.userInitiated`. A BlockingWork job
        // keeps the priority it was enqueued with; at `.utility` a busy CPU left the still behind everything else.
        let source = await BlockingWork.detached(priority: .userInitiated) { [session] in
            session.scrubThumbnailSource(atSeconds: output)
        }.value
        guard gen == loadGeneration, !Task.isCancelled, !isCancelled() else { return nil }
        guard let source else {
            guard !live else { return nil }
            return await ladderPreviewFrame(session: session, outputSeconds: output, planOrigin: planOrigin,
                                            maxWidth: maxWidth, generation: gen, isCancelled: isCancelled)
        }
        guard let carried = source.carriedOffset else { return nil }
        guard let extractor = scrubExtractor(key: source.segmentIndex, identity: source.identity, make: {
            source.makeReader().map {
                FrameExtractor(residentReader: $0, formatHint: "mp4", identity: source.identity,
                               toneMapper: scrubToneMapper)
            }
        }) else { return nil }
        let rawTarget = live ? output : sourceTarget - carried
        guard let frame = await decodeScrubStill(
            on: extractor, generation: gen, stillWanted: { !Task.isCancelled && !isCancelled() }, {
                await extractor.residentPreview(rawTarget: rawTarget, refined: refined, maxWidth: maxWidth,
                                                isCancelled: isCancelled)
            }) else { return nil }
        let stillOwned = await BlockingWork.detached(priority: .userInitiated) { [session] in
            guard let current = session.scrubThumbnailSource(atSeconds: output) else { return false }
            return current.identity == source.identity && current.carriedOffset == source.carriedOffset
        }.value
        guard stillOwned, gen == loadGeneration, !Task.isCancelled, !isCancelled() else { return nil }
        guard let actual = live ? Optional(frame.actualSeconds + liveShift)
            : ScrubSegmentTime.displayTime(rawPTS: frame.actualSeconds, carriedOffset: carried, displayOrigin: origin)
        else { return nil }
        let rangeStart = live ? source.startSeconds + liveShift : source.startSeconds + planOrigin
        return ScrubFrame(image: frame.image, actualSeconds: actual, refined: frame.refined,
                         validRange: rangeStart..<(rangeStart + source.durationSeconds))
    }

    /// The answer for a VOD position nothing resident covers: the nearest keyframe the still ladder
    /// read while the link was idle (`KeyframeStillLadder`). Its `actualSeconds` and `validRange` name
    /// the rung's own segment, so a host can tell it from a frame at the target. Never reads the source.
    private func ladderPreviewFrame(session: HLSVideoEngine, outputSeconds: Double, planOrigin: Double,
                                    maxWidth: Int, generation gen: UInt64,
                                    isCancelled: @escaping @Sendable () -> Bool) async -> ScrubFrame? {
        let rung = await BlockingWork.detached(priority: .userInitiated) { [session] in
            session.stillLadderFrame(atSeconds: outputSeconds)
        }.value
        guard let rung, gen == loadGeneration, !Task.isCancelled, !isCancelled() else { return nil }
        guard let extractor = scrubExtractor(key: Self.ladderStillKey(segmentIndex: rung.segmentIndex), make: {
            FrameExtractor(residentReader: rung.makeReader(), formatHint: "mp4",
                           identity: "ladder:\(rung.segmentIndex)", toneMapper: scrubToneMapper)
        }) else { return nil }
        guard let frame = await decodeScrubStill(
            on: extractor, generation: gen, stillWanted: { !Task.isCancelled && !isCancelled() }, {
                await extractor.residentPreview(rawTarget: 0, refined: false, maxWidth: maxWidth,
                                                isCancelled: isCancelled)
            }) else { return nil }
        let start = rung.startSeconds + planOrigin
        return ScrubFrame(image: frame.image, actualSeconds: start, refined: false,
                          validRange: start..<(start + rung.durationSeconds))
    }

    /// Ladder stills share the extractor LRU with resident segments under keys no segment carries
    /// (below `localSoftwareStillKey`).
    nonisolated static func ladderStillKey(segmentIndex: Int) -> Int { -2 - segmentIndex }

    /// Engine half of the ladder's 1 Hz tick: the session decides, this hands it the playhead and
    /// the contiguous buffer ahead of it. Skipped while a seek is pending, when both point at a
    /// position the picture has not reached.
    ///
    /// The same reading feeds the side readers' valve (shared source bytes, Link sharing rule 3); a
    /// tick that cannot read it clears it, so the valve falls back to its unconditional rule.
    func tickKeyframeStillLadder() {
        guard !isLive, pendingRecoverySeekClockTarget == nil,
              let session = nativeVideoSession, let host = nativeHost else {
            sideReaderLinkGate.setVideoBufferedAhead(nil)
            return
        }
        let playhead = host.renderedTime
        let ahead = session.contiguousForwardReadAheadSeconds(playlistSeconds: playhead)
        sideReaderLinkGate.setVideoBufferedAhead(ahead)
        session.stillLadderTick(playheadPlaylistSeconds: playhead, forwardBufferSeconds: ahead)
    }

    /// Cache-backed scrub still for the active native session (live or VOD). Decodes from
    /// already-produced SegmentCache bytes, so it never opens a second connection and works
    /// on single-connection sources (debrid/torrent HTTP links, #106) where the
    /// FrameExtractor's second demuxer is refused. Returns nil when there is no native
    /// session, the segment is not resident (not yet produced far ahead of the playhead, or
    /// evicted past the retention budget), or decode fails; a nil is the correct
    /// "not available yet" and hosts show time-only. `seconds` is session-timeline
    /// (seekableLiveRange axis) for live, playlist/output seconds for VOD.
    public func scrubThumbnail(atSeconds seconds: Double, maxWidth: Int = 320) async -> CGImage? {
        if isLive {
            return await liveScrubThumbnail(atSessionSeconds: seconds, maxWidth: maxWidth)
        }
        return await vodScrubThumbnail(atSeconds: seconds, maxWidth: maxWidth)
    }

    /// VOD arm of `scrubThumbnail`. `!isLive` guards direct callers: `nativeVideoSession` is
    /// non-nil for live too, and `scrubThumbnailSource` no longer self-gates on isLiveSession,
    /// so a VOD decode must not run against a live session (whose seam-shift axis differs).
    /// Hands the extractor exactly one segment (init + the seg containing `seconds`) and seeks
    /// to 0: thumbnail mode returns the first frame after the seek, so 0 lands on that segment's
    /// first keyframe whether its fMP4 tfdt is absolute or zero-based (post-restart). This makes
    /// the decode axis-independent and correct by construction. Per-segment granularity.
    ///
    /// A software session (AE#605) has no segments; it decodes the still out of the packet cache
    /// its seeks already land in, keyframe to target, on the same session axis `seek(to:)` takes.
    /// One that plays a local file keeps no cache and reads the file instead (see
    /// `softwareStillsFromLocalFile`). Either way the picture is the base layer, so a Dolby Vision
    /// Profile 7 title needs no enhancement layer to show a still.
    public func vodScrubThumbnail(atSeconds seconds: Double, maxWidth: Int = 320) async -> CGImage? {
        guard !isLive else { return nil }
        guard let session = nativeVideoSession else {
            guard let host = softwareHost else { return nil }
            let gen = loadGeneration
            if softwareStillsFromLocalFile {
                let frame = await localSoftwareStill(atSessionSeconds: seconds, refined: false,
                                                     maxWidth: maxWidth, isCancelled: { false })
                return loadGeneration == gen ? frame?.image : nil
            }
            let image = await host.vodScrubStill(atSessionSeconds: seconds, maxWidth: maxWidth)
            return loadGeneration == gen ? image : nil
        }
        guard session.yieldsStills else { return nil }
        let gen = loadGeneration
        let source = await BlockingWork.detached(priority: .userInitiated) { [session] in
            session.scrubThumbnailSource(atSeconds: seconds)
        }.value
        // Guard against zap/stop clearing the LRU: a stale extractor's segment indices
        // collide with the next source's.
        guard let source, loadGeneration == gen else { return nil }
        guard let extractor = scrubExtractor(key: source.segmentIndex, make: {
            source.makeReader().map { FrameExtractor(reader: $0, formatHint: "mp4") }
        }) else { return nil }
        return await decodeScrubStill(on: extractor, generation: gen) {
            await extractor.thumbnail(at: 0, maxWidth: maxWidth)
        }
    }

    /// The one lookup into the still LRU (audit LOAD-R201). A hit moves to the newest end. A hit whose
    /// resident `identity` no longer matches the bytes behind its key is shut down and replaced; nil
    /// `identity` takes any extractor under the key. A miss is made by `make` and the list trimmed.
    func scrubExtractor(key: Int, identity: String? = nil,
                        make: () -> FrameExtractor?) -> FrameExtractor? {
        if let index = scrubThumbnailExtractors.firstIndex(where: { $0.segmentIndex == key }) {
            let hit = scrubThumbnailExtractors.remove(at: index)
            if identity == nil || hit.extractor.residentIdentity == identity {
                scrubThumbnailExtractors.append(hit)
                return hit.extractor
            }
            Task { await hit.extractor.shutdown() }
        }
        guard let made = make() else { return nil }
        scrubThumbnailExtractors.append((key, made))
        trimScrubThumbnailExtractors()
        return made
    }

    /// One still decode inside the AE#1059 decoder budget, for the session `generation` names. nil
    /// when that session ended before or during the decode, or `stillWanted` says the caller gave up:
    /// a zap in between would hand the new item the old one's picture (audit LOAD-205).
    func decodeScrubStill<Still>(on extractor: FrameExtractor, generation: UInt64,
                                 stillWanted: () -> Bool = { true },
                                 _ decode: () async -> Still?) async -> Still? {
        await extractor.reserveDecode()
        await enforceScrubDecoderBudget(before: extractor)
        guard generation == loadGeneration, stillWanted() else {
            await extractor.endDecodeReservation()
            return nil
        }
        let still = await decode()
        await extractor.endDecodeReservation()
        return generation == loadGeneration && stillWanted() ? still : nil
    }

    /// Enforce the cache-backed still LRU after a miss. Kept internal so the exact six-entry
    /// eviction boundary can be pinned without opening a playback session.
    func trimScrubThumbnailExtractors() {
        while scrubThumbnailExtractors.count > Self.scrubThumbnailExtractorLimit {
            let evicted = scrubThumbnailExtractors.removeFirst()
            Task { await evicted.extractor.shutdown() }
        }
    }

    /// A key no segment carries, for the one extractor a local-file software session keeps in
    /// `scrubThumbnailExtractors` (teardown and the stale-generation clear already cover that list).
    nonisolated static let localSoftwareStillKey = -1

    /// True when a software VOD session plays a local file whose frames can become stills. Such a
    /// session keeps no packet cache, because re-reading the file is a page-cache hit, so its stills
    /// are decoded from the file by a `FrameExtractor`. That opens no connection to any origin, which
    /// is what the cache exists to avoid. False for a Dolby Vision Profile 5 / 10.0 file without the
    /// `DolbyVisionStillReshaping` trait, which `FrameDecodeContext` refuses every still of.
    var softwareStillsFromLocalFile: Bool {
        // A local DASH manifest is no local media: its stills come from the packet cache (AE#1181).
        guard let softwareHost, !isLive, !isCustomSource, let url = loadedURL, url.isFileURL,
              !Demuxer.isLocalDASHManifest(url),
              softwareHost.videoYieldsStills else { return false }
        return !softwareHost.servesPacketCacheStills
    }

    /// The still for a local-file software session. `refined` asks for the frame at the target, not
    /// the keyframe before it. The extractor takes the source axis, which `seek(to:)` also lands on
    /// after its session-to-source shift. It decodes the base layer, the same picture the host's
    /// own decoder shows for a dual-layer Dolby Vision title. `actualSeconds` is the decoded frame's time
    /// on the session axis, nil when the source stamps none.
    func localSoftwareStill(atSessionSeconds seconds: Double, refined: Bool, maxWidth: Int,
                            isCancelled: @escaping @Sendable () -> Bool) async -> (image: CGImage, actualSeconds: Double?)? {
        guard let host = softwareHost, softwareStillsFromLocalFile, seconds.isFinite, seconds >= 0 else { return nil }
        let gen = loadGeneration
        guard let extractor = scrubExtractor(key: Self.localSoftwareStillKey, make: { makeFrameExtractor() }) else {
            return nil
        }
        let source = host.sourceSeconds(forSession: seconds)
        guard let still = await decodeScrubStill(
            on: extractor, generation: gen, stillWanted: { !Task.isCancelled && !isCancelled() }, {
                await extractor.boundedLocalStill(at: source, refined: refined, maxWidth: maxWidth,
                                                  isCancelled: isCancelled)
            }) else { return nil }
        let zero = host.sourceSeconds(forSession: 0)
        return (still.image, still.decodedSeconds.map { max(0, PresentationAxis.display(sourcePTS: $0, origin: zero)) })
    }

    /// True when the active session can serve cache-backed stills from `scrubThumbnail` with no
    /// second connection: any native session (live or VOD, SegmentCache), a software live session
    /// (DVR packet ring, #544), a software VOD session reading a remote source (packet cache,
    /// AE#605) and one playing a local file (decoded from the file, no connection at all). False
    /// before load. Hosts on a single-connection source should gate the
    /// scrub-preview affordance on this: true means use `scrubThumbnail`; false means hide
    /// the preview rather than show blank frames from a refused second-connection
    /// FrameExtractor (#106). It reports capability, not per-frame availability: transient
    /// nils from `scrubThumbnail` while a segment is still being produced are expected. False as well
    /// on a Dolby Vision Profile 5 / 10.0 session in a build without the `DolbyVisionStillReshaping`
    /// trait, where no frame can become a correct still; `scrubPreviewDrawsInView` covers that source.
    public var supportsCacheBackedStills: Bool {
        if let session = nativeVideoSession { return session.yieldsStills }
        guard let softwareHost else { return false }
        return isLive || softwareHost.servesPacketCacheStills || softwareStillsFromLocalFile
    }
}
