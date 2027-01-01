import Foundation
import Metal
import AetherLibavformat
import AetherLibavutil

/// #846: the load's side of the low-resolution upscale stage. The decision reads the probe, the display
/// and the device once per load; the published status follows the stage's own events.
extension AetherEngine {

    /// `outputFrameRate` overrides the stream's rate where the frames come out at another one: under
    /// inverse telecine (#853) they arrive at 4/5 of it, and that is the per-frame budget the stage has.
    func upscaleRouteDecision(
        options: LoadOptions, videoStream: UnsafeMutablePointer<AVStream>?, dvProfile: Int?,
        wirelessAirPlayRoute: Bool, demuxedAudioLive: Bool, outputFrameRate: Double? = nil,
        costsAtmos: Bool = false
    ) -> UpscaleRouteDecision {
        // Spares the off case the display read below.
        guard options.upscalesLowResolutionVideo || options.upscalesFullHDVideo else { return .notTaken(.preferenceOff) }

        var source = SourceGeometry(width: 0, height: 0, sarNum: 0, sarDen: 0)
        var frameRate: Double?
        var isSDR = true
        var isEightBit420 = true
        var isTenBit420 = false
        if let stream = videoStream, let cp = stream.pointee.codecpar {
            let sar = PixelAspectPolicy.declaredPixelAspect(
                bitstream: cp.pointee.sample_aspect_ratio, container: stream.pointee.sample_aspect_ratio,
                width: cp.pointee.width, height: cp.pointee.height)
            source = SourceGeometry(width: Int(cp.pointee.width), height: Int(cp.pointee.height),
                                    sarNum: Int(sar?.num ?? 0), sarDen: Int(sar?.den ?? 0))
            frameRate = outputFrameRate ?? Self.detectFrameRate(stream: stream)
            isSDR = UpscaleRouteDecision.isSDR(colorTransfer: cp.pointee.color_trc)
            isEightBit420 = UpscaleRouteDecision.isEightBit420(
                pixelFormat: cp.pointee.format, bitsPerRawSample: cp.pointee.bits_per_raw_sample)
            isTenBit420 = UpscaleRouteDecision.isTenBit420(
                pixelFormat: cp.pointee.format, bitsPerRawSample: cp.pointee.bits_per_raw_sample)
        }

        var osSupportsStage = false
        #if targetEnvironment(simulator)
        let buildsAutomaticStage = false
        #else
        let buildsAutomaticStage = true
        #endif
        var mlScaleFactors: (Int, Int) -> [Float] = { _, _ in [] }
        var ewaSettings = options.ewaLanczos
        if #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *) {
            osSupportsStage = true
            // The stage is not built for the simulator, which therefore counts as a device without it.
            #if !targetEnvironment(simulator)
            mlScaleFactors = FrameUpscaler.mlScaleFactors
            if ewaSettings != nil, !FrameUpscaler.runsEWA(on: MTLCreateSystemDefaultDevice()) {
                ewaSettings = nil
                EngineLog.emit("[Upscale] EWA Lanczos does not run on this GPU "
                               + (EWAFaultMemory.faulted ? "(it hung earlier in this process)" : "(older than A11)")
                               + ", a Lanczos plan uses Lanczos-3", category: .engine)
            }
            #endif
        }

        sourceUpscaleFrameRate = frameRate
        let display = DisplayPixelSize.current() ?? .zero
        func decide(_ scaler: UpscaleScaler, preference: Bool = options.upscalesLowResolutionVideo,
                    fullHD: Bool = options.upscalesFullHDVideo,
                    ewa: EWALanczosSettings?) -> UpscaleRouteDecision {
            UpscaleRouteDecision.decide(
                preference: preference, osSupportsStage: osSupportsStage, buildsAutomaticStage: buildsAutomaticStage,
                source: source, isSDR: isSDR, isDolbyVision: dvProfile != nil, isEightBit420: isEightBit420,
                display: display,
                wirelessAirPlayRoute: wirelessAirPlayRoute, demuxedAudioLive: demuxedAudioLive,
                mlScaleFactors: mlScaleFactors, scaler: scaler, isTenBit420: isTenBit420, fullHD: fullHD,
                ewa: ewa, lineArt: options.lineArt,
                yieldsToAtmos: options.upscaleYieldsToAtmos && costsAtmos, stageFailedEarlier: { UpscaleFailureMemory.contains($0, frameRate: frameRate) })
        }
        var decision = decide(options.upscaleScaler, ewa: ewaSettings)
        // EWA that overran here before starts on the separable Lanczos-3, as its overrun falls back to.
        if let plan = decision.plan, let settings = plan.ewa,
           let overrun = EWACostMemory.overrun(covering: plan, settings: settings,
                                               frameInterval: frameRate.map { 1 / $0 }) {
            EngineLog.emit(String(format: "[Upscale] EWA Lanczos overran on this device earlier (%.1f ms at %.1f ms), "
                                  + "using Lanczos", overrun.meanMs, overrun.frameInterval * 1000), category: .engine)
            decision = decide(options.upscaleScaler, ewa: nil)
        }
        // AE#1039, AE#1317: line art that overran here before starts on the first rung no overrun covers
        // (the stage logs that), or, with every rung covered, on the scaler it fell back to.
        if let plan = decision.plan, plan.scaler == .lineArt,
           case (nil, let overrun?) = LineArtCostMemory.startingRung(for: plan, frameInterval: frameRate.map { 1 / $0 }) {
            // The fallback's own scaler, decided as if asked for: a 1080p source falls to Lanczos.
            let next = UpscaleRouteDecision.lineArtFallback(for: plan, eightBit: isEightBit420,
                                                            mlScaleFactors: mlScaleFactors)?.scaler
            let fallback = next.map { decide($0, preference: true, fullHD: false, ewa: nil) } ?? .notTaken(.stageFailedEarlier)
            EngineLog.emit(String(format: "[Upscale] line art overran on this device earlier (%.1f ms at %.1f ms), %@",
                                  overrun.meanMs, overrun.frameInterval * 1000,
                                  fallback.plan.map { $0.scaler == .lanczos ? "using Lanczos" : "using the automatic scaler" }
                                    ?? "not upscaling"),
                           category: .engine)
            return fallback
        }
        return decision
    }

    nonisolated static func upscalerHoldsSoftwarePath(
        softwareOnlyForUpscale: Bool, bitstreamsTrack: Bool, hostAskedForSoftware: Bool
    ) -> Bool {
        softwareOnlyForUpscale && !bitstreamsTrack && !hostAskedForSoftware
    }

    /// Settles `upscalerHoldsSoftwarePath`. A bitstreamed track needs the software path itself, so the native
    /// path would not get the title: asked again when the output route, the speed or the track changes. The
    /// load passes its own track, since `activeAudioTrackIndex` is not set yet while the host is built.
    func updateUpscalerHoldsSoftwarePath(audioSourceStreamIndex: Int32? = nil) {
        let holds = Self.upscalerHoldsSoftwarePath(
            softwareOnlyForUpscale: sourceSoftwareOnlyForUpscale,
            bitstreamsTrack: bitstreamPassthroughCandidate(audioSourceStreamIndex: audioSourceStreamIndex),
            hostAskedForSoftware: loadedOptions.preferredDecodePath == .software)
        if upscalerHoldsSoftwarePath != holds { upscalerHoldsSoftwarePath = holds }
    }

    /// Connects the stage `host`'s load built to `activeUpscale`. The host's load can already have run it
    /// (the first frame decodes under pause), so what the stage did before the handler existed is caught up.
    /// A disable is latched for the session (`sourceUpscaleDisabled`), so no later host builds the stage again.
    func wireUpscaleStatus(from host: SoftwarePlaybackHost) {
        #if !targetEnvironment(simulator)
        guard #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *),
              let upscaler = host.frameUpscaler as? FrameUpscaler, let plan = host.upscalePlan else { return }
        // Weak both ways: the host owns the stage, which owns this handler.
        upscaler.onEvent = { [weak self, weak host] event in
            Task { @MainActor in
                guard let self, let host, self.softwareHost === host else { return }
                switch event {
                case let .firstFrame(framePlan, degraded):
                    self.activeUpscale = UpscaleStatus.afterFirstFrame(
                        framePlan, degraded: degraded, current: self.activeUpscale)
                case let .degraded(framePlan, reason: _, stats: _):
                    // EWA that fell back stays separable for the session: a later host (an audio switch, a
                    // rebind) builds from `sourceUpscalePlan` and would start EWA, and overrun, again.
                    if framePlan.scaler == .lanczos, framePlan.ewa == nil, self.sourceUpscalePlan?.ewa != nil {
                        self.sourceUpscalePlan?.ewa = nil
                    }
                    // The same for a line-art rung that stepped down (AE#1317).
                    if framePlan.scaler == .lineArt, self.sourceUpscalePlan?.scaler == .lineArt {
                        self.sourceUpscalePlan?.lineArt = framePlan.lineArt
                    }
                    self.activeUpscale = UpscaleStatus.afterFirstFrame(
                        framePlan, degraded: true, current: self.activeUpscale)
                case let .disabled(reason: reason, stats: _):
                    self.latchUpscaleDisabled(reason: reason, plan: plan)
                case let .window(framePlan, degraded):
                    self.activeUpscale = UpscaleStatus.afterFirstFrame(
                        framePlan, degraded: degraded, current: self.activeUpscale)
                }
            }
        }
        if let delivered = upscaler.delivered {
            activeUpscale = UpscaleStatus.afterFirstFrame(delivered.plan, degraded: delivered.degraded, current: activeUpscale)
        }
        wireUpscaleWindow(to: host, upscaler: upscaler)
        if let reason = upscaler.disabledReason {
            latchUpscaleDisabled(reason: reason, plan: plan)
        }
        #endif
    }

    /// Changes the Anime4K mode and size while a session upscales with `.lineArt`, without a reload (AE#1317).
    ///
    /// Returns false, and changes nothing, when no line-art stage runs: on the native path, with another
    /// scaler, or after line art fell back because it was too slow. Turning line art on or off, or choosing
    /// another scaler, goes through `reloadAtCurrentPosition(applying:)`.
    ///
    /// The running stage keeps delivering while the new one is built, so the picture never drops to the
    /// source size. The change shows from a later frame on, `activeUpscale?.lineArt` says when. A size that
    /// was too slow on this device earlier starts on the next smaller one, as at a load.
    @discardableResult
    public func setLineArt(_ settings: LineArtSettings) -> Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        guard #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *),
              let upscaler = softwareHost?.frameUpscaler as? FrameUpscaler,
              upscaler.requestLineArt(settings) else { return false }
        setLoadedLineArt(settings)
        if sourceUpscalePlan?.scaler == .lineArt { sourceUpscalePlan?.lineArt = settings }
        return true
        #endif
    }

    private func latchUpscaleDisabled(reason: String, plan: UpscalePlan) {
        let status = UpscaleStatus.afterDisable(reason: reason, current: activeUpscale, plan: plan)
        activeUpscale = status
        sourceUpscaleDisabled = status
        UpscaleFailureMemory.record(plan, frameRate: sourceUpscaleFrameRate)
        // `plan` is what the host was built with. After EWA fell back, the separable one failed too, and it is
        // the plan the next load asks for once EWA is off for the process.
        if let ran = sourceUpscalePlan, ran != plan {
            UpscaleFailureMemory.record(ran, frameRate: sourceUpscaleFrameRate)
        }
        guard Self.upscaleDisableReturnsToNative(
            softwareOnlyForUpscale: sourceSoftwareOnlyForUpscale, isCustomSource: isCustomSource,
            isLive: loadedOptions.isLive)
        else { return }
        guard upscaleNativeReturnOwed != loadGeneration else { return }
        upscaleNativeReturnOwed = loadGeneration
        nativeReturnOwedBy = "[Upscale] stage"
        settleOwedUpscaleNativeReturn()
    }

    /// Whether a disabled stage hands the session back to the native path. Only a session the stage alone
    /// put on the software path, and only a URL VOD source: its rebuild re-runs `load()`, which no longer
    /// takes the route (`UpscaleFailureMemory`), while a custom source's rebuild keeps its backend and a
    /// live one rejoins at the edge.
    nonisolated static func upscaleDisableReturnsToNative(
        softwareOnlyForUpscale: Bool, isCustomSource: Bool, isLive: Bool
    ) -> Bool {
        softwareOnlyForUpscale && !isCustomSource && !isLive
    }

    /// Whether the software host decodes H.264 and HEVC through VideoToolbox (Sodalite#276). The host's
    /// option asks for it, and so does a session that only the upscaler, the picture processing or the
    /// 8-bit PQ rule on tvOS moved off the native path: natively VideoToolbox would have decoded it, so the
    /// hwaccel costs no extra hardware session there, and the CPU stays free for the stage. Measured on an A15 Apple TV with
    /// 1080p25 H.264 under Lanczos: 72% of a core on libavcodec, 17% through VideoToolbox.
    /// `hardwareNeedsIDREntry` rules it out: that session left the native path because of this very decoder.
    nonisolated static func softwarePathPrefersVideoToolbox(
        option: Bool, softwareOnlyForUpscale: Bool, softwareOnlyForVideoProcessing: Bool,
        softwareOnlyForEightBitPQ: Bool, hardwareNeedsIDREntry: Bool = false
    ) -> Bool {
        guard !hardwareNeedsIDREntry else { return false }
        return option || softwareOnlyForUpscale || softwareOnlyForVideoProcessing || softwareOnlyForEightBitPQ
    }

    /// Runs the owed return once no load is in flight and the session is playing or paused; called again
    /// from the load's own exit and from every state change, so a disable during a seek is not lost.
    func settleOwedUpscaleNativeReturn() {
        guard let owed = upscaleNativeReturnOwed else { return }
        guard owed == loadGeneration else { upscaleNativeReturnOwed = nil; return }
        guard !loadInFlight, state == .playing || state == .paused else { return }
        upscaleNativeReturnOwed = nil
        let by = nativeReturnOwedBy
        EngineLog.emit("\(by) disabled on a session it alone put on the software path: "
                       + "reloading at the current position on the native path", category: .engine)
        Task { @MainActor [weak self] in
            guard let self, self.loadGeneration == owed else { return }
            do {
                try await self.reloadAtCurrentPosition()
            } catch {
                EngineLog.emit("\(by) native return failed: \(error)", category: .engine)
            }
        }
    }
}
