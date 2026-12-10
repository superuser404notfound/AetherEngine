// Only with the DolbyVisionFelCurves trait (off by default).
#if DolbyVisionFelCurves
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import CoreMedia
import CoreVideo
import Dovi
import Foundation

/// Folds a Profile 7 FEL source's enhancement layer into the luma curve of its Profile 8.1 RPU, per scene.
///
/// Sits between the demuxer and the segment producer and holds back one GOP at a time: every packet read
/// (video and audio, in read order) is buffered until the next video keyframe, so each scene that starts
/// inside the GOP can be fitted from its first picture before any of its frames is written. The packets
/// then come out in exactly the order they were read, the video ones converted to Profile 8.1 with the
/// stream's own mapping kept (MMR chroma included, applied by the platform decoder) and the enhancement
/// layer dropped.
///
/// A scene's luma residual comes from one picture pair: the base and enhancement layers are decoded from
/// the GOP's keyframe up to the scene's first frame, sampled (`FelCurveSampler`) and fitted (`FelCurveFit`).
/// It is then added to every frame's own luma polynomial for the whole scene, also across GOPs. At each later
/// keyframe of the scene that keyframe's pair is decoded too, and a curve that has drifted from it by more
/// than `refitDrift` is replaced by one fitted there (AE#1156). A scene
/// without a usable residual (`disable_residual_flag`, an MEL RPU), or whose picture could not be decoded,
/// keeps the stream's mapping as it is.
final class FelCurveLookahead {
    /// A GOP longer than this many packets is released without a fit for the scenes that start in it.
    static let maxBufferedPackets = 1_200
    /// The drift (`FelCurveFit.drift`) past which a carried scene curve is fitted again at a keyframe, in
    /// 12-bit VDR codes. Four is one 10-bit code.
    static let refitDrift = 8.0
    /// Base-decoder reopens that may fail in a row before the fold reports `.failed` for the rest of the
    /// load (AE#1209: the sessions reopen for every fit).
    static let maxReopenFailures = 3

    private let videoStreamIndex: Int32
    private let stream: UnsafeMutablePointer<AVStream>
    private let framing: VideoNALFraming
    private let timeBase: AVRational

    private var buffered: [UnsafeMutablePointer<AVPacket>] = []
    private var bufferedHasVideo = false
    private var ready: [UnsafeMutablePointer<AVPacket>] = []
    private var readyIndex = 0
    /// The curves in force at the end of the last GOP released, carried into the next one.
    private var carried: SceneFold?
    private var carriedValid = false
    /// Latched once any RPU raises `scene_refresh_flag`. Until then the stream says nothing about its scenes
    /// (some discs never set the flag, and their L1 does not move either), so every GOP is refitted at its
    /// keyframe, which costs one decoded picture pair.
    private var streamMarksScenes = false

    private var baseDecoder: HardwareVideoDecoder?
    private var enhancementDecoder: HardwareVideoDecoder?
    private var baseDecoderFailed = false
    /// The enhancement layer's VPS, SPS and PPS, kept for the next open in case a later keyframe does
    /// not repeat them.
    private var enhancementParameterSets: [[UInt8]]?
    /// The base layer's in-band VPS, SPS and PPS from the last keyframe that carried them. Read only once
    /// the stream's configuration record cannot open a session: an `hev1` track whose `hvcC` lists no
    /// parameter sets carries them only in-band.
    private var storedBaseParameterSets: [[UInt8]]?
    /// Latched once the base decoder opened from the in-band sets because the configuration record never
    /// opened one, so later fits go straight to the in-band sets.
    private var baseOpensFromParameterSets = false
    /// True once the configuration record opened a session. A record that worked before and fails once
    /// later is a passing failure, not a record without parameter sets, so it never latches the in-band route.
    private var baseOpenedFromRecord = false
    /// The decoders write their open lines the first time only, since they open again for every fit.
    private var baseDecoderOpened = false
    private var enhancementDecoderOpened = false
    /// Opens of the base decoder that failed in a row.
    private var reopenFailures = 0
    private let pictures = PictureStore()

    /// Decided on the first video packet: true for a FEL source, which is then folded; false for anything
    /// else (MEL, no RPU), whose packets pass through untouched for the caller's own conversion.
    private(set) var isFolding: Bool?

    private(set) var scenesFitted = 0
    private(set) var scenesWithoutResidual = 0
    private(set) var scenesFailed = 0
    /// Keyframes where a carried scene curve was replaced by one fitted there; a scene can count more than once.
    private(set) var keyframeRefits = 0
    /// Scenes counted in `scenesFailed` whose curve was fitted at a later keyframe instead.
    private(set) var scenesRecovered = 0
    private(set) var conversionFailures = 0

    /// True while the folded curves cannot reach the picture (AE#1018: a tvOS panel presenting HDR10 without
    /// Dolby Vision gets the base layer, the RPU is not applied). Read at every GOP boundary; while it holds,
    /// packets pass through converted with the stream's mapping, with no GOP held back and nothing decoded.
    private let foldIsUnseen: () -> Bool
    /// Pass-through while `foldIsUnseen` held at the last GOP boundary; folding resumes at a keyframe.
    private(set) var bypassing = false

    /// AE#1158: told the fold's state whenever it changes, once the first video packet has said MEL or FEL.
    private let onState: ((DolbyVisionFoldState) -> Void)?
    private var reportedState: DolbyVisionFoldState?

    /// What the fold does now; nil before the first video packet.
    var state: DolbyVisionFoldState? {
        guard let isFolding else { return nil }
        if !isFolding { return .notApplicable }
        if bypassing { return .paused(.displayWithoutDolbyVision) }
        return baseDecoderFailed ? .failed : .active
    }

    init(videoStreamIndex: Int32, stream: UnsafeMutablePointer<AVStream>, framing: VideoNALFraming,
         foldIsUnseen: @escaping () -> Bool = { false },
         onState: ((DolbyVisionFoldState) -> Void)? = nil) {
        self.foldIsUnseen = foldIsUnseen
        self.onState = onState
        self.videoStreamIndex = videoStreamIndex
        self.stream = stream
        self.framing = framing
        self.timeBase = stream.pointee.time_base
    }

    deinit {
        reset()
        closeDecoders()
    }

    /// The next packet in read order, or nil at the end of the source. `read` is the demuxer's own read.
    func next(read: () throws -> UnsafeMutablePointer<AVPacket>?) throws -> UnsafeMutablePointer<AVPacket>? {
        while true {
            if readyIndex < ready.count {
                let packet = ready[readyIndex]
                readyIndex += 1
                if readyIndex == ready.count {
                    ready.removeAll(keepingCapacity: true)
                    readyIndex = 0
                }
                return packet
            }
            guard let packet = try read() else {
                guard !buffered.isEmpty else { return nil }
                release()
                continue
            }
            let isVideo = packet.pointee.stream_index == videoStreamIndex
            if isVideo, isFolding == nil {
                isFolding = Self.rpuElementType(packet, framing: framing) == "FEL"
                if isFolding == true {
                    EngineLog.emit("[FelCurves] FEL source: mapping kept in the Profile 8.1 RPU, enhancement-layer "
                                   + "luma residual folded into its luma curve per scene", category: .session)
                    // Decided before the first report: a source opening on an unseen panel reports paused, and a
                    // base decoder that cannot open reports failed, never active first. Nothing is held yet,
                    // so the gate may start here even off a keyframe.
                    updateBypass()
                    if !bypassing { _ = openBaseDecoder(keyframe: packet) }
                }
                reportState()
            }
            if isFolding == false || (!isVideo && buffered.isEmpty) {
                return packet
            }
            if isVideo, packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                // The held GOP goes out first, then the gate is read: a keyframe is where the fold may leave
                // or rejoin, in either direction, without splitting a GOP.
                if bufferedHasVideo { release() }
                updateBypass()
            }
            if bypassing {
                convert(packet, luma: nil)
                // A GOP released just above is still queued in `ready`; the keyframe must not overtake it.
                if readyIndex < ready.count {
                    ready.append(packet)
                    continue
                }
                return packet
            }
            buffered.append(packet)
            if isVideo { bufferedHasVideo = true }
            if buffered.count >= Self.maxBufferedPackets { release() }
        }
    }

    /// Re-reads `foldIsUnseen` where a GOP can start, so the fold leaves and rejoins at a keyframe.
    private func updateBypass() {
        let unseen = foldIsUnseen()
        guard unseen != bypassing else { return }
        bypassing = unseen
        carried = nil
        carriedValid = false
        EngineLog.emit(unseen
            ? "[FelCurves] fold paused: the panel presents HDR without Dolby Vision, so the RPU does not reach "
              + "the picture; packets pass through with the stream's mapping, no GOP held back"
            : "[FelCurves] fold resumed at a keyframe", category: .session)
        reportState()
    }

    private func reportState() {
        guard let state, state != reportedState else { return }
        reportedState = state
        onState?(state)
    }

    private func convert(_ packet: UnsafeMutablePointer<AVPacket>, luma: FelCurve?) {
        guard packet.pointee.stream_index == videoStreamIndex else { return }
        // A refused RPU is dropped and the packet rebuilt without its enhancement layer, as on the plain
        // route: the frame shows its HDR10 base. Logged once, since the producer skips its own conversion.
        if !DoviRpuConverter.convertPacketToProfile81KeepingMapping(
            packet, framing: framing, rewrite: luma.map { curve in { curve.apply(to: $0, component: 0) } }) {
            conversionFailures += 1
            if conversionFailures == 1 {
                EngineLog.emit("[FelCurves] DV P7->8.1 conversion failed for a packet; dropped the RPU, "
                               + "degrading affected frames to the HDR10 base", category: .session)
            }
        }
    }

    /// Drops everything held, for a demuxer that has just been repositioned.
    func reset() {
        for i in readyIndex..<ready.count {
            var p: UnsafeMutablePointer<AVPacket>? = ready[i]
            trackedPacketFree(&p)
        }
        ready.removeAll()
        readyIndex = 0
        for packet in buffered {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&p)
        }
        buffered.removeAll()
        bufferedHasVideo = false
        carried = nil
        carriedValid = false
    }

    // MARK: - One GOP

    /// One scene's luma residual on the pivots of its first frame, and that frame's luma with it added, which
    /// stands in for a frame whose own luma curve has other pivots.
    private struct SceneFold {
        let residual: FelCurve
        let fallbackLuma: FelCurve

        func luma(for own: FelCurve?) -> FelCurve {
            own.flatMap { $0.adding(residual) } ?? fallbackLuma
        }
    }

    private struct Frame {
        let packet: UnsafeMutablePointer<AVPacket>
        let pts: Int64
        let info: FelRpuInfo?
    }

    private func release() {
        let frames = buffered.compactMap { packet -> Frame? in
            guard packet.pointee.stream_index == videoStreamIndex else { return nil }
            let pts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
            return Frame(packet: packet, pts: pts, info: Self.rpuInfo(packet, framing: framing))
        }
        let assignment = folds(for: frames)
        for (frame, fold) in zip(frames, assignment) {
            convert(frame.packet, luma: fold?.luma(for: frame.info?.luma))
        }
        ready.append(contentsOf: buffered)
        buffered.removeAll(keepingCapacity: true)
        bufferedHasVideo = false
    }

    /// The scene fold of each frame, in the order given (decode order); nil keeps the stream's mapping.
    private func folds(for frames: [Frame]) -> [SceneFold?] {
        guard !frames.isEmpty else { return [] }
        let display = frames.indices.sorted { frames[$0].pts < frames[$1].pts }
        // An undated picture can carry a scene change. Keep the stream's mapping for this GOP
        // and start a fresh fit in the next one rather than carrying a curve across that boundary.
        guard let spacing = Self.frameSpacing(forSortedTimestamps: display.map { frames[$0].pts }) else {
            carried = nil
            carriedValid = false
            return Array(repeating: nil, count: frames.count)
        }
        // A scene starts at a frame whose RPU raises scene_refresh_flag, and at the first frame shown at all.
        var starts: [Int] = display.filter { frames[$0].info?.sceneRefresh == true }
        if !starts.isEmpty { streamMarksScenes = true }
        if !carriedValid, let first = display.first, starts.first != first {
            starts.insert(first, at: 0)
        }
        // Without scene marks the GOP's keyframe (first in decode order) opens a curve of its own.
        if !streamMarksScenes, !starts.contains(0) {
            starts.append(0)
        }

        var fitted: [Int: SceneFold?] = [:]
        // A scene carried in from an earlier GOP is checked at this GOP's keyframe: its curve was fitted on
        // the scene's first picture, and a scene that brightens or darkens later drifts away from it. Only a
        // real keyframe (a GOP cut short by `maxBufferedPackets` starts mid-GOP), and only when no scene
        // starts before it in display order (an open GOP's leading pictures), since then the curve in force
        // there is that scene's fresh fit, not the carried one.
        let keyframe = frames[0]
        let check: Int? = carriedValid && !starts.contains(0)
            && keyframe.packet.pointee.flags & AV_PKT_FLAG_KEY != 0
            && !starts.contains { frames[$0].pts < keyframe.pts }
            && keyframe.info?.carriesResidual == true && keyframe.info?.luma != nil ? 0 : nil
        let needPictures = starts.filter { frames[$0].info?.carriesResidual == true && frames[$0].info?.luma != nil }
            + (check.map { [$0] } ?? [])
        let decoded = needPictures.isEmpty ? [:] : decode(frames, wanted: Set(needPictures.map { frames[$0].pts }), spacing: spacing)
        for index in starts {
            guard let info = frames[index].info else {
                fitted[index] = .some(nil)
                scenesFailed += 1
                continue
            }
            guard info.nlq?.first != nil, info.luma != nil else {
                fitted[index] = .some(nil)
                scenesWithoutResidual += 1
                continue
            }
            if let fit = fitScene(info, picture: decoded[frames[index].pts]) {
                fitted[index] = fit.fold
                scenesFitted += 1
            } else {
                fitted[index] = .some(nil)
                scenesFailed += 1
            }
        }

        var startSet = Set(starts)
        if let check, let refit = recheck(carried, at: frames[check], picture: decoded[frames[check].pts]) {
            fitted[check] = .some(refit)
            startSet.insert(check)
        }

        var result = [SceneFold?](repeating: nil, count: frames.count)
        var current = carried
        for index in display {
            if startSet.contains(index), let curves = fitted[index] { current = curves }
            result[index] = current
        }
        carried = current
        carriedValid = true
        return result
    }

    /// One picture's luma residual on that frame's pivots, its samples, and the fold built from both; nil when
    /// the picture is missing or cannot be sampled. `fold` is nil when libdovi's pivots do not add up.
    private func fitScene(_ info: FelRpuInfo, picture: PicturePair?)
        -> (fold: SceneFold?, residual: FelCurve, samples: FelCurveSamples)? {
        guard let nlq = info.nlq?.first, let luma = info.luma, let picture,
              let samples = FelCurveSampler.samples(base: picture.base, enhancement: picture.enhancement,
                                                    nlq: nlq, elBits: info.elBits) else { return nil }
        let residual = FelCurveFit.lumaResidual(samples, pivots: luma.pivots, vdrBits: info.vdrBits)
        return (luma.adding(residual).map { SceneFold(residual: residual, fallbackLuma: $0) }, residual, samples)
    }

    /// The carried curve checked on `frame`: kept (nil) while it drifts at most `refitDrift` VDR codes from a
    /// curve fitted to this picture; past that, or when this frame's luma pivots differ from the scene's
    /// first frame (whose whole mapping would otherwise stand in for every later frame), the scene goes on
    /// from the new curve. A scene whose first picture could not be fitted gets that curve here as well.
    private func recheck(_ carried: SceneFold?, at frame: Frame, picture: PicturePair?) -> SceneFold? {
        guard let info = frame.info, let fit = fitScene(info, picture: picture), let fold = fit.fold else { return nil }
        if let carried {
            if carried.residual.pivots == fit.residual.pivots {
                let drift = FelCurveFit.drift(of: carried.residual, against: fit.residual, on: fit.samples,
                                              vdrBits: info.vdrBits)
                guard drift > Self.refitDrift else { return nil }
            }
            keyframeRefits += 1
        } else {
            scenesRecovered += 1
        }
        return fold
    }

    // MARK: - Decoding

    private struct PicturePair {
        let base: CVPixelBuffer
        let enhancement: CVPixelBuffer
    }

    /// A missing time or unrepresentable gap cannot identify a scene's decoded pictures.
    static func frameSpacing(forSortedTimestamps timestamps: [Int64]) -> Int64? {
        guard timestamps.first != Int64.min else { return nil } // AV_NOPTS_VALUE
        var minimum: Int64?
        for (earlier, later) in zip(timestamps, timestamps.dropFirst()) where later > earlier {
            let (gap, overflow) = later.subtractingReportingOverflow(earlier)
            guard !overflow else { return nil }
            minimum = min(minimum ?? gap, gap)
        }
        return minimum ?? 1
    }

    /// Decodes both layers in decode order until every wanted picture has come out of both decoders.
    ///
    /// Both sessions close again once the pictures are out (AE#1209). Every decode starts at the GOP's
    /// keyframe, so nothing carries over from one fit to the next, and between fits (about one a second
    /// with the AE#1156 check) a 4K and a 1080p session would otherwise sit next to the player's own
    /// decoder for the whole film. Reopening per fit cost no measurable time on an M3 Max
    /// (dolby-vision-fel.md, "What it holds in memory").
    private func decode(_ frames: [Frame], wanted: Set<Int64>, spacing: Int64) -> [Int64: PicturePair] {
        guard let base = openBaseDecoder(keyframe: frames.first?.packet) else { return [:] }
        defer { closeDecoders() }
        // One failed open per fit, not one per enhancement packet.
        var enhancementOpenFailed = false
        pictures.begin(wanted: wanted, timeBase: timeBase, frameSpacing: spacing)
        defer { pictures.end() }
        let lastNeeded = frames.lastIndex { wanted.contains($0.pts) } ?? (frames.count - 1)
        for frame in frames[...lastNeeded] {
            guard let copy = av_packet_clone(frame.packet) else { break }
            var owned: UnsafeMutablePointer<AVPacket>? = copy
            defer { trackedPacketFree(&owned) }
            let layers = DoviRpuConverter.separateDualLayers(copy, framing: framing, extractEL: true, extractParams: false)
            var el = layers.elPacket
            defer { if el != nil { trackedPacketFree(&el) } }
            base.decode(packet: copy)
            if let el {
                if enhancementDecoder == nil, !enhancementOpenFailed {
                    // The stored sets only at a keyframe, where the enhancement layer starts an IRAP too.
                    let isKey = frame.packet.pointee.flags & AV_PKT_FLAG_KEY != 0
                    if let sets = Self.parameterSets(in: el) ?? (isKey ? enhancementParameterSets : nil),
                       openEnhancementDecoder(parameterSets: sets) == nil {
                        enhancementOpenFailed = true
                    }
                }
                enhancementDecoder?.decode(packet: el)
            }
        }
        base.flushKeepingEpoch()
        enhancementDecoder?.flushKeepingEpoch()
        return pictures.pairs()
    }

    /// Opens the base-layer decoder for a fit. `keyframe` is the packet the fit decodes first; its in-band
    /// parameter sets open the decoder when the stream's configuration record cannot.
    private func openBaseDecoder(keyframe: UnsafeMutablePointer<AVPacket>?) -> HardwareVideoDecoder? {
        if let baseDecoder { return baseDecoder }
        guard !baseDecoderFailed else { return nil }
        let decoder: HardwareVideoDecoder
        do {
            decoder = try makeBaseDecoder(keyframe: keyframe)
        } catch BaseOpenFailure.awaitingKeyframe {
            // The record failed and no in-band sets were seen yet, on a packet that is not a keyframe (the
            // eager open on the first packet, or a GOP cut short). The next keyframe decides.
            return nil
        } catch {
            // A reopen that fails mid-film costs only this fit. Its scenes keep the stream's mapping and the
            // next fit tries again, until `maxReopenFailures` in a row say the session is not coming back.
            reopenFailures += 1
            if baseDecoderOpened, reopenFailures < Self.maxReopenFailures {
                if reopenFailures == 1 {
                    EngineLog.emit("[FelCurves] base-layer decoder failed to reopen: \(error); this fit keeps "
                                   + "the stream's mapping", category: .session)
                }
                return nil
            }
            baseDecoderFailed = true
            EngineLog.emit("[FelCurves] base-layer decoder failed to open: \(error); scenes keep the mode 2 mapping",
                           category: .session)
            reportState()
            return nil
        }
        baseDecoder = decoder
        baseDecoderOpened = true
        reopenFailures = 0
        return decoder
    }

    /// The stream's configuration record first, then the keyframe's in-band VPS, SPS and PPS, as the
    /// enhancement decoder and `DualLayerVideoDecoder` open. A Profile 7 `hev1` MP4 whose `hvcC` has no
    /// parameter-set arrays fails the first with `sessionCreationFailed(-4)` and opens with the second.
    private func makeBaseDecoder(keyframe: UnsafeMutablePointer<AVPacket>?) throws -> HardwareVideoDecoder {
        let store = pictures
        let onFrame: DecodedFrameHandler = { buffer, time, _ in store.put(buffer, at: time, layer: 0) }
        func fresh() -> HardwareVideoDecoder {
            let decoder = HardwareVideoDecoder()
            decoder.appliesOutputMetadata = false
            decoder.logsOpen = !baseDecoderOpened
            return decoder
        }
        var streamError: Error?
        if !baseOpensFromParameterSets {
            let decoder = fresh()
            do {
                try decoder.open(stream: stream, onFrame: onFrame)
                baseOpenedFromRecord = true
                return decoder
            } catch {
                streamError = error
            }
        }
        // Scanned only here, so a source whose record opens never walks its keyframes.
        if let keyframe, let sets = Self.inBandBaseParameterSets(in: keyframe, framing: framing) {
            storedBaseParameterSets = sets
        }
        guard let sets = storedBaseParameterSets else {
            if !baseDecoderOpened, keyframe.map({ $0.pointee.flags & AV_PKT_FLAG_KEY == 0 }) ?? true {
                throw BaseOpenFailure.awaitingKeyframe
            }
            throw streamError ?? VideoDecoderError.noExtradata
        }
        let decoder = fresh()
        do {
            try decoder.open(parameterSets: sets, timeBase: timeBase, onFrame: onFrame)
        } catch {
            // Keep the record's error too: it is the one that says why the in-band route ran.
            guard let streamError else { throw error }
            throw BaseOpenFailure.bothRoutes(record: streamError, inBand: error)
        }
        if let streamError, !baseOpenedFromRecord {
            baseOpensFromParameterSets = true
            EngineLog.emit("[FelCurves] base-layer decoder opened from the keyframe's in-band parameter sets; "
                           + "the stream's configuration record did not open one (\(streamError))",
                           category: .session)
        }
        return decoder
    }

    enum BaseOpenFailure: Error, CustomStringConvertible {
        /// The record failed and no in-band sets are known yet, on a packet that is not a keyframe.
        case awaitingKeyframe
        /// Both routes failed. The open-failure line shows the two causes.
        case bothRoutes(record: Error, inBand: Error)

        var description: String {
            switch self {
            case .awaitingKeyframe:
                return "no in-band parameter sets before the first keyframe"
            case .bothRoutes(let record, let inBand):
                return "configuration record: \(record), in-band parameter sets: \(inBand)"
            }
        }
    }

    /// The base layer's VPS, SPS and PPS in a Profile 7 access unit, every distinct one of each kind in
    /// order (a base layer may carry several PPS ids), nil unless all three kinds are there. The enhancement
    /// layer's NALs sit inside type 63 NALs, so a top-level walk sees only the base layer's. Only the
    /// parameter sets are copied, never the slices. Only 4-byte length-prefixed framing, the one
    /// `open(parameterSets:)` decodes.
    static func inBandBaseParameterSets(in packet: UnsafeMutablePointer<AVPacket>,
                                        framing: VideoNALFraming) -> [[UInt8]]? {
        guard framing == .lengthPrefixed(size: 4), let data = packet.pointee.data else { return nil }
        var sets: [[[UInt8]]] = [[], [], []]
        A53SEIParser.forEachNAL(data, Int(packet.pointee.size), framing) { nal, len in
            let kind = Int((nal[0] >> 1) & 0x3F) - 32
            guard (0...2).contains(kind) else { return }
            let bytes = [UInt8](UnsafeBufferPointer(start: nal, count: len))
            if !sets[kind].contains(bytes) { sets[kind].append(bytes) }
        }
        guard sets.allSatisfy({ !$0.isEmpty }) else { return nil }
        return sets.flatMap { $0 }
    }

    /// True while either lookahead decoder holds a VideoToolbox session; false between fits (AE#1209).
    var holdsDecoders: Bool { baseDecoder != nil || enhancementDecoder != nil }

    private func closeDecoders() {
        baseDecoder?.close()
        baseDecoder = nil
        enhancementDecoder?.close()
        enhancementDecoder = nil
    }

    /// The enhancement-layer decoder opens on the in-band parameter sets of the fit's first enhancement
    /// packet that carries them, or at a keyframe on the last ones seen.
    private func openEnhancementDecoder(parameterSets sets: [[UInt8]]) -> HardwareVideoDecoder? {
        enhancementParameterSets = sets
        let store = pictures
        guard let decoder = Self.enhancementDecoder(parameterSets: sets, timeBase: timeBase,
                                                    logsOpen: !enhancementDecoderOpened,
                                                    onFrame: { buffer, time, _ in
            store.put(buffer, at: time, layer: 1)
        }) else { return nil }
        enhancementDecoder = decoder
        enhancementDecoderOpened = true
        return decoder
    }

    /// A decoder for the enhancement layer, opened on the VPS, SPS and PPS of `el` (an enhancement-layer
    /// keyframe with 4-byte length-prefixed NALs, as `separateDualLayers` hands it out); nil without them.
    static func enhancementDecoder(from el: UnsafeMutablePointer<AVPacket>, timeBase: AVRational,
                                   onFrame: @escaping DecodedFrameHandler) -> HardwareVideoDecoder? {
        guard let sets = parameterSets(in: el) else { return nil }
        return enhancementDecoder(parameterSets: sets, timeBase: timeBase, logsOpen: true, onFrame: onFrame)
    }

    /// The VPS, SPS and PPS of an enhancement-layer packet, nil unless it carries all three.
    static func parameterSets(in el: UnsafeMutablePointer<AVPacket>) -> [[UInt8]]? {
        guard let data = el.pointee.data else { return nil }
        var vps: [UInt8]?, sps: [UInt8]?, pps: [UInt8]?
        A53SEIParser.forEachNAL(data, Int(el.pointee.size), .lengthPrefixed(size: 4)) { nal, len in
            let bytes = [UInt8](UnsafeBufferPointer(start: nal, count: len))
            switch (nal[0] >> 1) & 0x3F {
            case 32: vps = bytes
            case 33: sps = bytes
            case 34: pps = bytes
            default: break
            }
        }
        guard let vps, let sps, let pps else { return nil }
        return [vps, sps, pps]
    }

    private static func enhancementDecoder(parameterSets: [[UInt8]], timeBase: AVRational, logsOpen: Bool,
                                           onFrame: @escaping DecodedFrameHandler) -> HardwareVideoDecoder? {
        let decoder = HardwareVideoDecoder()
        decoder.appliesOutputMetadata = false
        decoder.logsOpen = logsOpen
        do {
            try decoder.open(parameterSets: parameterSets, timeBase: timeBase, onFrame: onFrame)
        } catch {
            return nil
        }
        return decoder
    }

    /// Collects the decoders' output for the wanted presentation times; written from VideoToolbox's
    /// callback queue, read on the pump thread after both decoders have been drained.
    private final class PictureStore: @unchecked Sendable {
        private let lock = NSLock()
        private var wanted: [Int64] = []
        private var tolerance: Double = 0
        private var seconds: Double = 0
        private var layers: [[Int64: CVPixelBuffer]] = [[:], [:]]

        func begin(wanted: Set<Int64>, timeBase: AVRational, frameSpacing: Int64) {
            lock.withLock {
                self.wanted = Array(wanted)
                seconds = av_q2d(timeBase)
                tolerance = 0.45 * Double(frameSpacing) * seconds
                layers = [[:], [:]]
            }
        }

        func put(_ buffer: CVPixelBuffer, at time: CMTime, layer: Int) {
            let t = CMTimeGetSeconds(time)
            lock.withLock {
                guard t.isFinite,
                      let pts = wanted.first(where: { abs(Double($0) * seconds - t) < tolerance }) else { return }
                layers[layer][pts] = buffer
            }
        }

        func pairs() -> [Int64: PicturePair] {
            lock.withLock {
                var out: [Int64: PicturePair] = [:]
                for (pts, base) in layers[0] {
                    if let el = layers[1][pts] { out[pts] = PicturePair(base: base, enhancement: el) }
                }
                return out
            }
        }

        func end() {
            lock.withLock { layers = [[:], [:]]; wanted = [] }
        }
    }

    // MARK: - RPU

    private static func rpuElementType(_ packet: UnsafeMutablePointer<AVPacket>, framing: VideoNALFraming) -> String? {
        DoviRpuConverter.enhancementLayerType(UnsafePointer(packet), framing: framing)
    }

    private static func rpuInfo(_ packet: UnsafeMutablePointer<AVPacket>, framing: VideoNALFraming) -> FelRpuInfo? {
        guard let data = packet.pointee.data, packet.pointee.size > 4 else { return nil }
        var info: FelRpuInfo?
        A53SEIParser.forEachNAL(data, Int(packet.pointee.size), framing) { nal, len in
            guard info == nil, (nal[0] >> 1) & 0x3F == 62 else { return }
            guard let rpu = DoviRpuGuard.parse(nal, len) else { return }
            defer { dovi_rpu_free(rpu) }
            info = FelRpuInfo.read(rpu)
        }
        return info
    }
}
#endif
