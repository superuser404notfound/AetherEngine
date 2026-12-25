import CoreGraphics
import Foundation
import AetherLibavcodec

extension AetherEngine {

    /// AE#1260: the picture area this native load hands its inits to declare. The host's own
    /// `declaredPictureArea` wins. Otherwise, with `declaresDetectedPictureArea`, the source is surveyed
    /// once per load (`PictureAreaSurvey`, bounded by `pictureAreaDetectionBudgetSeconds`) and a reload
    /// reuses that answer, so the presentation size stays what the first session showed.
    func declaredPictureAreaForNativeLoad(isLive: Bool, demuxer: Demuxer?, generation: UInt64) async throws -> CGRect? {
        let options = loadedOptions
        if let area = options.declaredPictureArea { return area }
        guard options.declaresDetectedPictureArea else { return nil }
        if let known = detectedPictureArea { return Self.declarableRect(known) }
        if let reason = pictureAreaSurveySkipReason(isLive: isLive, demuxer: demuxer) {
            EngineLog.emit("[PictureArea] AE#1260 survey skipped: \(reason)", category: .engine)
            return nil
        }
        let runtime = demuxer?.duration ?? duration
        guard let extractor = makeSurveyExtractor() else {
            EngineLog.emit("[PictureArea] AE#1260 survey skipped: no independent reader for this source",
                           category: .engine)
            return nil
        }
        let budget = Duration.milliseconds(Int64(Self.clampedSurveyBudgetSeconds(options.pictureAreaDetectionBudgetSeconds) * 1000))
        let detection = await PictureAreaSurvey.run(source: extractor, duration: runtime, budget: budget)
        // A still abandoned at the deadline finishes on the extractor's queue; the shutdown waits behind it.
        Task { await extractor.shutdown() }
        try checkLoadCurrent(generation)
        detectedPictureArea = detection
        return Self.declarableRect(detection)
    }

    /// The budget as a finite number of seconds: negative or NaN is none, anything past a minute
    /// (`.infinity` included) is a minute.
    nonisolated static func clampedSurveyBudgetSeconds(_ seconds: Double) -> Double {
        guard !seconds.isNaN else { return 0 }
        return min(max(0, seconds), 60)
    }

    /// The rect a detection declares: none for an unsettled one or a full frame.
    nonisolated static func declarableRect(_ detection: PictureAreaDetection) -> CGRect? {
        guard let area = detection.area, !area.isFullFrame else { return nil }
        return area.rect
    }

    /// Why a survey would be wasted on this load, or nil when it can run. The muxer applies the same
    /// refusals again when it builds the init (`MP4SegmentMuxer.declaredApertureCrop`); these only
    /// spare the load a survey whose answer could never be declared.
    private func pictureAreaSurveySkipReason(isLive: Bool, demuxer: Demuxer?) -> String? {
        if isLive { return "live" }
        // A second reader seeking dozens of times is the parallel traffic these origins punish; same rule
        // as the Atmos confirmation pass.
        if isSourceSeekable == false { return "the source cannot seek" }
        if let reason = Self.atmosConfirmationDeclineReason(
            originSerial: !isCustomSource && loadedURL.map { OriginRequestBudget.shared.requiresSerialRequests($0) } == true,
            sequentialOrigin: loadedOptions.sequentialOrigin,
            heldSourceConnection: loadedOptions.heldSourceConnection) {
            return reason
        }
        if sourceVideoFormat != .sdr || sourceDVProfile != nil { return "not SDR (\(sourceVideoFormat))" }
        if let demuxer, let stream = demuxer.stream(at: demuxer.videoStreamIndex),
           let codecpar = stream.pointee.codecpar,
           av_packet_side_data_get(codecpar.pointee.coded_side_data, codecpar.pointee.nb_coded_side_data,
                                   AV_PKT_DATA_FRAME_CROPPING) != nil {
            return "the source declares its own crop"
        }
        let runtime = demuxer?.duration ?? duration
        if !runtime.isFinite || runtime <= 0 { return "no duration" }
        return nil
    }

    /// An extractor over the loading source that never yields: there is no playback yet to yield to,
    /// and a session-coupled one would read the missing session as starved.
    private func makeSurveyExtractor() -> FrameExtractor? {
        if isCustomSource {
            guard let clone = customReader?.makeIndependentReader() else { return nil }
            return FrameExtractor(reader: clone, formatHint: customFormatHint, selectTitleID: activeDiscTitleID,
                                  decryption: loadedOptions.decryption, yieldWhile: nil)
        }
        guard let url = loadedURL else { return nil }
        return FrameExtractor(url: url, requestHeaderStore: sessionRequestHeaders, selectTitleID: activeDiscTitleID,
                              decryption: loadedOptions.decryption, yieldWhile: nil)
    }
}
