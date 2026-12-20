import Foundation

/// AE#1129: where a load reads a Matroska source's attached files (the fonts of its ASS subtitles, a
/// cover image). libavformat reads the whole Attachments element inside `avformat_open_input`, so
/// reading them during the session's own open puts every byte of them in front of the first frame:
/// 94 MB of fonts cost 11.2 s over a 68 Mbit/s link. The default reads them on a second reader once
/// the first frame is up instead.
enum AttachmentReadPlan: Equatable, Sendable {
    /// `LoadOptions.skipsContainerAttachments`: never read.
    case skip
    /// Read by the session's own open, before the first frame. The associated text says why.
    case atOpen(reason: String)
    /// The session's open passes over them; `startDeferredAttachmentRead()` fetches them after the
    /// first frame on the attachment side reader.
    case afterFirstFrame

    var readsAtOpen: Bool {
        if case .atOpen = self { return true }
        return false
    }
}

/// AE#1226: where the current load's read of the Matroska attachments stands
/// (`AetherEngine.attachmentReadState`). A host that holds ASS lines for the embedded fonts ends the hold
/// on anything but `.pending`, instead of reading the `[Attachments]` log lines.
public enum AttachmentReadState: Sendable, Equatable {
    /// Nothing to read: no load, a load that failed, `LoadOptions.skipsContainerAttachments`, a container
    /// other than Matroska (set once the probe knows it), or the `nativeRemoteHLS` bypass.
    case notApplicable
    /// The load is running, or the side read has not finished yet. `fontAttachments` may still change.
    case pending
    /// The read is over and `fontAttachments` holds what it found. `fonts` is 0 for a file without
    /// fonts; `bytes` is their total size. A read at open (`readsContainerAttachmentsAtOpen`) is here
    /// when `load()` returns.
    case finished(fonts: Int, bytes: Int)
    /// The side read did not run to the end: the second open or its read failed, the custom reader gave
    /// no independent cursor, or the origin dropped to one request at a time. `fontAttachments` stays
    /// empty for this load.
    case failed
}

extension AetherEngine {

    /// The state a read that is over reports for the fonts it found.
    nonisolated static func finishedAttachmentRead(_ fonts: [FontAttachment]) -> AttachmentReadState {
        .finished(fonts: fonts.count, bytes: fonts.reduce(0) { $0 + $1.data.count })
    }

    /// AE#1226: runs on every exit of the load that set `attachmentReadLoad`. A state still pending with
    /// no side read running belongs to a load that ended without one (a failure, the remote-HLS bypass),
    /// so nothing is coming. A newer load owns the state and is left alone.
    func settleAttachmentReadState(afterLoad attachmentReadLoad: UUID) {
        guard attachmentReadLoadID == attachmentReadLoad else { return }
        attachmentReadLoadID = nil
        if attachmentReadState == .pending, deferredAttachmentTask == nil {
            attachmentReadState = .notApplicable
        }
    }

    /// The one container test: only Matroska carries attachments the open passed over.
    nonisolated static func isMatroska(containerFormat: String?) -> Bool {
        containerFormat?.lowercased().contains("matroska") ?? false
    }

    /// The plan for one load. A second reader is what the default needs, so every origin or reader
    /// that cannot take one keeps the old read at open: a live source (a second connection can cost a
    /// tuner), `sequentialOrigin` and `heldSourceConnection` (origins that punish a second request), an
    /// origin already limited to one request at a time, and a custom reader without an independent
    /// cursor. `customReaderCanFork` is nil for a URL source.
    nonisolated static func attachmentReadPlan(
        skips: Bool, readsAtOpen: Bool, isLive: Bool, sequentialOrigin: Bool,
        heldSourceConnection: Bool, originSerial: Bool, customReaderCanFork: Bool?
    ) -> AttachmentReadPlan {
        if skips { return .skip }
        if readsAtOpen { return .atOpen(reason: "readsContainerAttachmentsAtOpen") }
        if isLive { return .atOpen(reason: "live source") }
        if sequentialOrigin { return .atOpen(reason: "sequentialOrigin") }
        if heldSourceConnection { return .atOpen(reason: "heldSourceConnection") }
        if originSerial { return .atOpen(reason: "the origin is limited to one request at a time") }
        if customReaderCanFork == false { return .atOpen(reason: "the custom reader has no independent cursor") }
        return .afterFirstFrame
    }

    /// Resolves the plan for the load that is starting. Runs once per load, after `isCustomSource`,
    /// `customReader` and `loadedOptions` are set and before the first open, because forking a custom
    /// reader to find out whether it can be forked has a cost of its own.
    func resolveAttachmentReadPlan(options: LoadOptions, url: URL) -> AttachmentReadPlan {
        let plan = Self.attachmentReadPlan(
            skips: options.skipsContainerAttachments,
            readsAtOpen: options.readsContainerAttachmentsAtOpen,
            isLive: options.isLive,
            sequentialOrigin: options.sequentialOrigin,
            heldSourceConnection: options.heldSourceConnection,
            originSerial: !isCustomSource && OriginRequestBudget.shared.requiresSerialRequests(url),
            customReaderCanFork: options.skipsContainerAttachments || options.readsContainerAttachmentsAtOpen
                || !isCustomSource ? nil : Self.canForkCustomReader(customReader)
        )
        if case .atOpen(let reason) = plan, !options.readsContainerAttachmentsAtOpen {
            EngineLog.emit("[Attachments] read at open: \(reason)", category: .demux)
        }
        return plan
    }

    /// Whether the side read has anything to do once the session is up. Only Matroska carries
    /// attachments that the open passes over; every other container ignores `skip_attachments`.
    nonisolated static func deferredAttachmentReadApplies(
        plan: AttachmentReadPlan, containerFormat: String?
    ) -> Bool {
        plan == .afterFirstFrame && isMatroska(containerFormat: containerFormat)
    }

    /// Start the side read for the loaded session. Called at the end of `load()` next to
    /// `startAtmosConfirmation()`. It waits until playback has a cushion (`attachmentReadMayStart`) so
    /// its bytes never compete with the startup, and it inherits the session's request headers, so a
    /// token rotated meanwhile (`updateRequestHeaders(_:)`) reaches it too.
    func startDeferredAttachmentRead() {
        cancelDeferredAttachmentRead()
        switch attachmentReadPlan {
        case .skip:
            attachmentReadState = .notApplicable
            return
        case .atOpen:
            // The session's own open read them; the list is final now.
            attachmentReadState = Self.isMatroska(containerFormat: sourceContainerFormat)
                ? Self.finishedAttachmentRead(fontAttachments) : .notApplicable
            return
        case .afterFirstFrame:
            break
        }
        guard Self.isMatroska(containerFormat: sourceContainerFormat), let url = loadedURL else {
            attachmentReadState = .notApplicable
            return
        }
        let reader: IOReader? = isCustomSource ? customReader?.makeIndependentReader() : nil
        if isCustomSource, reader == nil {
            EngineLog.emit("[Attachments] skipped: the custom reader gave no independent cursor", category: .demux)
            attachmentReadState = .failed
            return
        }
        let token = UUID()
        deferredAttachmentToken = token
        let profile = DemuxerOpenProfile.attachmentSideReader
            .withSourceOpenPolicy(loadedOptions.sourceOpenPolicy)
            .withDetourBlockCap(loadedOptions.detourBlockBudgetSeconds)
            .withDiagnosticContext(loadedOptions.sourceDiagnosticsContext)
            .withRequestHeaders(sessionRequestHeaders)
            // Shared source bytes: the header and any attachment the pump already read come
            // from the store, and what this reader fetches is there for the others.
            .withSourceByteStore(isCustomSource ? nil : sourceByteStore)
        let headers = loadedOptions.httpHeaders
        let formatHint = customFormatHint
        let hasPicture = sessionPublishesVideoDisplaySignal && !loadedOptions.audioOnly
        let budgetURL = isCustomSource ? nil : url
        let testDelay = deferredAttachmentReadDelayNanosForTesting
        let atFirstFrame = loadedOptions.readsContainerAttachmentsAtFirstFrame
        deferredAttachmentTask = Task { @MainActor [weak self] in
            await self?.awaitAttachmentReadStart(hasPicture: hasPicture, atFirstFrame: atFirstFrame)
            guard let self, !Task.isCancelled, self.deferredAttachmentToken == token else {
                reader?.close()
                return
            }
            // An origin the budget lowered to one request since the load (429 / 503 on the pump)
            // would take this read as one more refusal, or stall the pump behind it.
            if let budgetURL, OriginRequestBudget.shared.requiresSerialRequests(budgetURL) {
                EngineLog.emit("[Attachments] skipped: the origin dropped to one request at a time; "
                    + "fontAttachments stays empty", category: .demux)
                reader?.close()
                self.attachmentReadState = .failed
                return
            }
            let demuxer = Demuxer()
            self.deferredAttachmentDemuxer = demuxer
            if testDelay > 0 { try? await Task.sleep(nanoseconds: testDelay) }
            let started = DispatchTime.now().uptimeNanoseconds
            let result = await BlockingWork.detached(priority: .utility) {
                Self.readAttachments(demuxer: demuxer, url: url, reader: reader, formatHint: formatHint,
                                     headers: headers, profile: profile)
            }.value
            if self.deferredAttachmentDemuxer === demuxer { self.deferredAttachmentDemuxer = nil }
            guard !Task.isCancelled, self.deferredAttachmentToken == token else { return }
            let ms = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            guard let result else {
                EngineLog.emit("[Attachments] side read failed after \(ms) ms; fontAttachments stays empty",
                               category: .demux)
                self.attachmentReadState = .failed
                return
            }
            self.publishDeferredAttachments(fonts: result.fonts, artwork: result.artwork)
            // After the fonts, so a host that reacts to `.finished` finds them in `fontAttachments`.
            let finished = Self.finishedAttachmentRead(result.fonts)
            self.attachmentReadState = finished
            guard case .finished(_, let bytes) = finished else { return }
            EngineLog.emit(
                "[Attachments] side read: \(result.fonts.count) font(s), \(bytes) B, "
                    + "cover=\(result.artwork == nil ? "no" : "yes"), \(ms) ms",
                category: .demux)
        }
    }

    /// Teardown with the item. `markClosed()` aborts an open parked in `avformat_open_input`.
    func cancelDeferredAttachmentRead() {
        deferredAttachmentToken = nil
        deferredAttachmentTask?.cancel()
        deferredAttachmentTask = nil
        deferredAttachmentDemuxer?.markClosed()
        deferredAttachmentDemuxer = nil
    }

    /// Whether the side read may start: the first frame is up (on a session that shows one) and
    /// playback holds `deferredAttachmentBufferSeconds` ahead, or everything is buffered already. A bulk
    /// read of tens of megabytes started at the first frame, when the forward buffer is thinnest,
    /// would compete with exactly the segments that keep the picture going.
    nonisolated static func attachmentReadMayStart(
        hasPicture: Bool, firstFrame: Bool, currentTime: Double, bufferedPosition: Double, duration: Double
    ) -> Bool {
        if hasPicture, !firstFrame { return false }
        if bufferedPosition - currentTime >= deferredAttachmentBufferSeconds { return true }
        return duration > 0 && bufferedPosition >= duration - 0.5
    }

    nonisolated static let deferredAttachmentBufferSeconds: Double = 15

    /// Waits for `attachmentReadMayStart` in two bounded steps: up to 30 s for the first frame, then up
    /// to `deferredAttachmentCushionWaitNanos` for the cushion, so a session whose buffer stays shallow
    /// (a link near the stream's bitrate) still gets its fonts. With
    /// `LoadOptions.readsContainerAttachmentsAtFirstFrame` the second step is skipped. A 100 ms check
    /// on the main actor: the wait normally ends within a few seconds, and a Combine subscription
    /// across the task boundary is not Sendable.
    private func awaitAttachmentReadStart(hasPicture: Bool, atFirstFrame: Bool) async {
        let frameDeadline = DispatchTime.now().uptimeNanoseconds + Self.deferredAttachmentFirstFrameTimeoutNanos
        while hasPicture, !hasFirstFrameReadyForDisplay, !Task.isCancelled,
              DispatchTime.now().uptimeNanoseconds < frameDeadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let cushionWait = Self.attachmentCushionWaitNanos(
            atFirstFrame: atFirstFrame,
            configured: deferredAttachmentCushionWaitNanos)
        lastDeferredAttachmentCushionWaitNanos = cushionWait
        let cushionDeadline = DispatchTime.now().uptimeNanoseconds + cushionWait
        while !Task.isCancelled, DispatchTime.now().uptimeNanoseconds < cushionDeadline,
              !Self.attachmentReadMayStart(hasPicture: hasPicture, firstFrame: hasFirstFrameReadyForDisplay,
                                           currentTime: currentTime, bufferedPosition: bufferedPosition,
                                           duration: duration) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// How long the side read waits for the cushion once the first frame is up. A host that needs the
    /// fonts for the first subtitles (`LoadOptions.readsContainerAttachmentsAtFirstFrame`) does not wait.
    nonisolated static func attachmentCushionWaitNanos(atFirstFrame: Bool, configured: UInt64) -> UInt64 {
        atFirstFrame ? 0 : configured
    }

    /// The bound on the first-frame wait. Long enough for any healthy start, short of leaving a session
    /// without its fonts.
    nonisolated static let deferredAttachmentFirstFrameTimeoutNanos: UInt64 = 30_000_000_000

    /// Open, read, close. Nil when the source does not open; a background enrichment never throws.
    nonisolated static func readAttachments(
        demuxer: Demuxer, url: URL, reader: IOReader?, formatHint: String?, headers: [String: String],
        profile: DemuxerOpenProfile = .attachmentSideReader
    ) -> (fonts: [FontAttachment], artwork: Data?)? {
        defer {
            demuxer.close()
            reader?.close()
        }
        do {
            if let reader {
                try demuxer.open(reader: reader, formatHint: formatHint, profile: profile)
            } else {
                try demuxer.open(url: url, extraHeaders: headers, profile: profile)
            }
        } catch {
            return nil
        }
        return (demuxer.fontAttachmentInfos(), demuxer.mediaMetadata().artworkData)
    }
}
