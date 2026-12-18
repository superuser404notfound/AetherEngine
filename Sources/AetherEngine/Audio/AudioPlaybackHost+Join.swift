import Foundation
import CoreMedia
import AetherLibavcodec

/// What the demux loop has handed the renderer so far, on the renderer timeline.
struct AudioEnqueueMark {
    /// Timeline seconds of the last sample's end.
    var end: Double = 0
    /// The format the renderer was last fed; a joined item has to match it (AE#1288).
    var format: CMFormatDescription?

    mutating func note(_ last: CMSampleBuffer) {
        let end = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(last))
            + CMTimeGetSeconds(CMSampleBufferGetDuration(last))
        if end.isFinite, end > self.end { self.end = end }
        format = CMSampleBufferGetFormatDescription(last)
    }
}

enum AudioJoinOutcome { case joined, notJoined, supersededBySeek, stopped }

enum AudioNextSourceWithdrawal {
    case refused
    case withdrawn(Demuxer?)
}

/// AE#1288: the FFmpeg audio host continues into a handed-over next item at the current item's end of
/// file, on the same renderer and the same clock, its first sample on the sample after the last one.
extension AudioPlaybackHost {

    /// Hands the host the item to continue into at the current item's end of file. The host owns the
    /// source from here on and closes it on stop, on `clearNextSource()` or when a join cannot use it.
    /// False, with the source closed, when the host already committed to another next item.
    @discardableResult
    func setNextSource(_ origin: AudioNextSourceOrigin, audioStreamIndex: Int32, normalizationGainDB: Double?,
                       token: String? = nil) -> Bool {
        let source = AudioNextSource(origin: origin, audioStreamIndex: audioStreamIndex,
                                     normalizationGainDB: normalizationGainDB, token: token)
        guard case .demuxer(let demuxer) = origin else {
            let set = chain.setPending(source, building: false)
            set.closing?.close()
            return set.accepted
        }
        let set = chain.setPending(source, building: true)
        set.closing?.close()
        guard set.accepted else { return false }
        // An open item gets its producer now, while the current one plays. Built at its end of file, the
        // main actor would sit between the last sample and the next one, and a busy main actor there is
        // a gap (0.89 s on a loaded test runner).
        let chain = chain
        Task { @MainActor [weak self] in
            let build = await self?.buildJoinProducer(demuxer: demuxer, streamIndex: audioStreamIndex,
                                                      normalizationGainDB: normalizationGainDB)
            guard chain.attachBuild(build, serial: set.serial) else {
                build?.producer.close()
                return
            }
            // The join would refuse this item at the end of file, so the engine learns it now and stages
            // it as a fallback instead.
            if let build, !Self.joinKeepsOutputRoute(current: chain.reading, next: build) {
                self?.nextItemJoinsAsFallback?(token)
            }
        }
        return true
    }

    /// Whether the next item leaves the output as the current one set it up. A join keeps the renderer and
    /// never runs the engine's `followAtmosOutput()`, so an item on another route would leave HDMI in or
    /// out of Atmos (a TrueHD Atmos bed followed by a 7.1 FLAC decodes both to 8 channels at 48 kHz). The
    /// HDMI mode change is a gap anyway, so such an item loads as a fallback.
    nonisolated static func joinKeepsOutputRoute(current: AudioHostItem?, next: AudioProducerBuild) -> Bool {
        routesJoin(current: current.map { ($0.route, $0.takesAtmosActivator) },
                   next: (next.route, next.takesAtmosActivator))
    }

    /// No join on the bitstream route, even into the same codec: IEC 61937 bursts across an in-stream
    /// join are unmeasured, and the receiver locks onto the stream again anyway. The load at the end
    /// builds a fresh passthrough session.
    nonisolated static func routesJoin(current: (route: SoftwareAtmosRoute, takesAtmosActivator: Bool)?,
                                       next: (route: SoftwareAtmosRoute, takesAtmosActivator: Bool)) -> Bool {
        if case .bitstream = next.route { return false }
        guard let current else { return true }
        if case .bitstream = current.route { return false }
        return current.route == next.route && current.takesAtmosActivator == next.takesAtmosActivator
    }

    @discardableResult
    func setNextSource(demuxer: Demuxer, audioStreamIndex: Int32, normalizationGainDB: Double?,
                       token: String? = nil) -> Bool {
        setNextSource(.demuxer(demuxer), audioStreamIndex: audioStreamIndex,
                      normalizationGainDB: normalizationGainDB, token: token)
    }

    /// Whether the loop committed to the next item. From then on the join is final and
    /// `clearNextSource()` and `setNextSource` refuse.
    var hasCommittedJoin: Bool { chain.isCommitted }

    /// Withdraws a next item the loop has not committed to, deciding in the same locked step as the
    /// loop's commit. `.withdrawn` carries its demuxer for closing (nil for a network item not opened
    /// yet, or when nothing was pending). `.refused` leaves a committed item in place.
    func withdrawNextSource() -> AudioNextSourceWithdrawal {
        let cleared = chain.clearPending()
        if cleared.refused { return .refused }
        guard let source = cleared.source else { return .withdrawn(nil) }
        source.build?.producer.close()
        if case .demuxer(let demuxer) = source.origin { return .withdrawn(demuxer) }
        return .withdrawn(nil)
    }

    /// `withdrawNextSource()` for callers that tear the session down anyway (`load`, `stop`).
    func clearNextSource() -> Demuxer? {
        if case .withdrawn(let demuxer) = withdrawNextSource() { return demuxer }
        return nil
    }

    /// The next item's producer and, for the compressed E-AC-3 JOC route, the primer wait `load` does too.
    /// Nil after a stop or when the decoder does not open.
    func buildJoinProducer(demuxer: Demuxer, streamIndex: Int32, normalizationGainDB gain: Double?) async
        -> AudioProducerBuild? {
        guard !stopRequested else { return nil }
        do {
            let build = try await makeProducer(demuxer: demuxer, streamIndex: streamIndex, normalizationGainDB: gain)
            await SoftwarePlaybackHost.awaitAtmosPrimer(for: build.route, wait: atmosPrimerWait)
            #if DEBUG
            if let route = joinRouteOverrideForTesting {
                return AudioProducerBuild(producer: build.producer, route: route.route,
                                          takesAtmosActivator: route.takesAtmosActivator)
            }
            #endif
            return build
        } catch {
            EngineLog.emit("[AudioHost] AE#1288 next item's decoder did not open: \(error)", category: .swPlayback)
            return nil
        }
    }

    /// Builds the next item's producer on the main actor for the demux thread, which waits for it there:
    /// a network item opened at the join, or an open one whose early build failed. The thread has
    /// nothing else to do, the current item is read to its end and the renderer still holds its tail.
    func makeJoinProducerBuilder() -> @Sendable (Demuxer, Int32, Double?) -> AudioProducerBuild? {
        { [weak self] demuxer, streamIndex, gain in
            let box = JoinBuildBox()
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor [weak self] in
                defer { done.signal() }
                guard let build = await self?.buildJoinProducer(
                    demuxer: demuxer, streamIndex: streamIndex, normalizationGainDB: gain) else { return }
                if !box.deliver(build) { build.producer.close() }
            }
            while done.wait(timeout: .now() + 0.1) == .timedOut {
                if self?.stopRequested ?? true { return box.abandon() }
            }
            return box.abandon()
        }
    }

    /// Runs on the demux thread at the current item's end of file, after its decoder drained.
    nonisolated static func joinPendingItem(
        chain: AudioJoinChain,
        audioOutput: AudioOutput?,
        buildProducer: @Sendable (Demuxer, Int32, Double?) -> AudioProducerBuild?,
        networkPhaseSink: (@Sendable (ReaderNetworkPhase) -> Void)?,
        generation: UInt64,
        isPlaying: @Sendable () -> Bool,
        seekSettled: @Sendable () -> Bool,
        stopRequested: @Sendable () -> Bool,
        seekGeneration: @Sendable () -> UInt64,
        clockArmed: @Sendable () -> Bool,
        mark: inout AudioEnqueueMark
    ) -> AudioJoinOutcome {
        // A paused session joins on play. A source taken now would only be given back.
        guard isPlaying(), let aOut = audioOutput, let taken = chain.takePending() else { return .notJoined }
        var source = taken.source
        let serial = taken.serial

        func abandon() {
            chain.releaseTaken()
            source.close()
        }

        func giveBack() -> AudioJoinOutcome {
            let parked = source.givenBack()
            if !chain.giveBack(parked, serial: serial) { parked.close() }
            return .supersededBySeek
        }

        let demuxer: Demuxer
        switch source.origin {
        case .demuxer(let open):
            demuxer = open
        case .reopen(let reopen):
            // The origin dropped to one request at a time since the preparation (a 429 or 503 on the
            // playing item). Every side reader declines such an origin, and so does this open.
            if OriginRequestBudget.shared.requiresSerialRequests(reopen.url) {
                abandon()
                EngineLog.emit("[AudioHost] AE#1288 the next item's origin allows one request at a time; the current item ends without a join",
                               category: .swPlayback)
                return .notJoined
            }
            // Opened on the demux thread on purpose. The current item is read to its end, and the renderer
            // still plays up to the loop's lead of it while this open runs.
            let opened = Demuxer()
            guard chain.setInFlight(opened) else {
                opened.close()
                chain.releaseTaken()
                return .stopped
            }
            do {
                try opened.open(url: reopen.url, extraHeaders: reopen.httpHeaders, profile: reopen.profile)
            } catch {
                chain.setInFlight(nil)
                opened.close()
                abandon()
                EngineLog.emit("[AudioHost] AE#1288 next item did not open (\(error)); the current item ends without a join",
                               category: .swPlayback)
                return stopRequested() ? .stopped : .notJoined
            }
            chain.setInFlight(nil)
            opened.onNetworkPhaseChanged = networkPhaseSink
            source.origin = .demuxer(opened)
            demuxer = opened
            if stopRequested() {
                abandon()
                return .stopped
            }
        }
        if source.needsRewind {
            // A seek gave this join back after the loop had read into the item, so it starts over.
            _ = demuxer.seek(to: 0)
            source.build?.producer.flush()
            source.needsRewind = false
        }
        let build: AudioProducerBuild
        if let existing = source.build {
            build = existing
        } else {
            guard let made = buildProducer(demuxer, source.audioStreamIndex, source.normalizationGainDB) else {
                abandon()
                if stopRequested() { return .stopped }
                EngineLog.emit("[AudioHost] AE#1288 no decoder for the next item; the current item ends without a join",
                               category: .swPlayback)
                return .notJoined
            }
            build = made
            source.build = made
        }
        if !joinKeepsOutputRoute(current: chain.reading, next: build) {
            EngineLog.emit("[AudioHost] AE#1288 next item plays on another audio route or a bitstream one; the current item ends without a join",
                           category: .swPlayback)
            abandon()
            return .notJoined
        }

        // The first buffers decide the format check and where the item lands, so they are decoded
        // before anything is committed.
        var primed: [CMSampleBuffer] = []
        while primed.isEmpty, !stopRequested(), seekGeneration() == generation {
            let packet: UnsafeMutablePointer<AVPacket>?
            do { packet = try demuxer.readPacket() } catch { packet = nil }
            guard let packet else { break }
            source.needsRewind = true
            if packet.pointee.stream_index == source.audioStreamIndex {
                primed = build.producer.decode(packet: packet)
            }
            av_packet_unref(packet)
            av_packet_free_safe(packet)
        }
        if stopRequested() {
            abandon()
            return .stopped
        }
        if seekGeneration() != generation { return giveBack() }
        guard let first = primed.first, CMSampleBufferGetPresentationTimeStamp(first).isNumeric else {
            EngineLog.emit("[AudioHost] AE#1288 next item produced no audio; the current item ends without a join",
                           category: .swPlayback)
            abandon()
            return .notJoined
        }
        // The renderer takes no new format without a flush (`rendererAcceptsFormatChange`). The
        // preparation compared source parameters; a bridge or Atmos route can still decode two sources
        // that match there into different output, which only shows here.
        if let previous = mark.format, let next = CMSampleBufferGetFormatDescription(first),
           !CMAudioFormatDescriptionEqual(
               previous, otherFormatDescription: next,
               equalityMask: kCMAudioFormatDescriptionMask_StreamBasicDescription
                   | kCMAudioFormatDescriptionMask_ChannelLayout,
               equalityMaskOut: nil) {
            EngineLog.emit("[AudioHost] AE#1288 next item decodes to another output format; the current item ends without a join",
                           category: .swPlayback)
            abandon()
            return .notJoined
        }

        let firstPTS = CMSampleBufferGetPresentationTimeStamp(first)
        // An empty queue (an open that outlasted the queued tail) starts the item where the clock stands.
        let clockNow = aOut.currentTimeSeconds
        let boundary = clockArmed() && clockNow.isFinite ? max(mark.end, clockNow) : mark.end
        let scale = firstPTS.timescale >= 1000 ? firstPTS.timescale : 90000
        let shift = CMTimeSubtract(CMTime(seconds: boundary, preferredTimescale: scale), firstPTS)
        let item = AudioHostItem(
            demuxer: demuxer, producer: build.producer, streamIndex: source.audioStreamIndex,
            route: build.route, takesAtmosActivator: build.takesAtmosActivator, duration: demuxer.duration,
            normalizationGainDB: source.normalizationGainDB,
            timeline: AudioJoinTimeline.make(lastEnqueuedEnd: boundary, nextFirstPTS: firstPTS.seconds),
            ptsShift: shift, token: source.token, reopen: source.reopen)
        let epoch = aOut.epoch
        // A seek still repositioning may have left this end of file stale, so the seek wins.
        switch chain.commit(item, serial: serial, seekIsCurrent: {
            seekGeneration() == generation && seekSettled() && isPlaying()
        }) {
        case .cancelled:
            abandon()
            return stopRequested() ? .stopped : .notJoined
        case .supersededBySeek:
            return giveBack()
        case .committed:
            break
        }
        EngineLog.emit("[AudioHost] AE#1288 joined the next item at \(String(format: "%.3f", boundary))s "
                       + "(first PTS \(String(format: "%.3f", firstPTS.seconds))s)", category: .swPlayback)
        for buffer in primed {
            let out = item.shifted(buffer)
            // A seek's flush retired the epoch; that seek also gave the join back, and the loop reads on.
            guard aOut.enqueue(sampleBuffer: out, ifEpoch: epoch) else { return .joined }
            mark.note(out)
        }
        return .joined
    }
}

/// Hands a producer built on the main actor to the demux thread. A thread that gave up waiting
/// (`abandon`) makes a late delivery fail, so the builder closes what nobody will take.
private final class JoinBuildBox: @unchecked Sendable {
    private let lock = NSLock()
    private var build: AudioProducerBuild?
    private var abandoned = false

    func deliver(_ value: AudioProducerBuild) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !abandoned else { return false }
        build = value
        return true
    }

    func abandon() -> AudioProducerBuild? {
        lock.lock(); defer { lock.unlock() }
        abandoned = true
        defer { build = nil }
        return build
    }
}
