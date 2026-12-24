import CoreGraphics
import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Coded picture size plus sample aspect ratio, the geometry the upscale decision works from.
struct SourceGeometry: Equatable {
    var width: Int
    var height: Int
    var sarNum: Int
    var sarDen: Int

    /// A SAR of 0/0 or 0/x counts as 1:1.
    var effectiveSAR: (num: Int, den: Int) {
        sarNum > 0 && sarDen > 0 ? (sarNum, sarDen) : (1, 1)
    }
}

/// What the upscale stage does for one source: a first pass (the ML pass, coded size times `mlScale`, or the
/// line-art 2x), then the rest of the way to the target, which is the display aspect fitted into the display
/// box: Lanczos-3 after the ML pass, a bilinear resample after the line-art pass. A `.lanczos` plan is one
/// pass straight to the target. An `.automatic` plan always has its ML pass; without one it is a `.lanczos`
/// plan (`makePlan`, `withoutMLPass`).
struct UpscalePlan: Hashable, Sendable {
    var sourceWidth: Int
    var sourceHeight: Int
    /// The VT super-resolution factor of an `.automatic` plan, nil for every other scaler.
    var mlScale: Float?
    /// The first pass's output: the ML output, twice the source for `.lineArt`, the target for `.lanczos`,
    /// else the source size.
    var mlOutputWidth: Int
    var mlOutputHeight: Int
    var targetWidth: Int
    var targetHeight: Int
    var displayWidth: Int
    var displayHeight: Int
    var scaler: UpscaleScaler = .automatic
    /// A `.lanczos` plan's EWA settings (`LoadOptions.ewaLanczos`); nil runs the separable Lanczos-3.
    var ewa: EWALanczosSettings?
    /// The rung a `.lineArt` plan runs (`LoadOptions.lineArt`, AE#1317); ignored for every other scaler.
    /// An overrun steps it down (`LineArtSettings.cheaper`).
    var lineArt = LineArtSettings()
    /// The part of the source this plan scales to the target, nil for all of it. Only a separable
    /// `.lanczos` plan has one (`UpscaleRouteDecision.windowPlan`).
    var window: UpscaleWindow?

    /// `settings` when this plan's ratio repeats (`EWATaps.repeats`), else nil: the separable Lanczos-3.
    func ewaIfRepeating(_ settings: EWALanczosSettings?) -> EWALanczosSettings? {
        guard let settings,
              EWATaps.repeats(sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                              targetWidth: targetWidth, targetHeight: targetHeight) else { return nil }
        return settings
    }

    /// The EWA settings a `.lanczos` plan runs: `ewaIfRepeating` above SD, nil at SD. An SD source runs
    /// Lanczos only where the automatic route has no ML pass, and that stays the separable Lanczos-3.
    func ewaAboveSD(_ settings: EWALanczosSettings?) -> EWALanczosSettings? {
        guard scaler == .lanczos, UpscaleRouteDecision.isAboveSD(width: sourceWidth, height: sourceHeight)
        else { return nil }
        return ewaIfRepeating(settings)
    }

    /// Whether an ML output of this size can be taken the rest of the way to the target. Lanczos only scales
    /// up, and VT can round its output past the plan's estimate on an axis.
    func fitsTarget(mlOutputWidth width: Int, height: Int) -> Bool {
        width <= targetWidth && height <= targetHeight
    }

    /// An `.automatic` plan whose ML output is not the target yet: Lanczos takes it the rest of the way.
    var needsFinalScale: Bool {
        scaler == .automatic && (mlOutputWidth != targetWidth || mlOutputHeight != targetHeight)
    }

    /// The same source and target with Lanczos-3 straight there: what an `.automatic` plan runs without its
    /// ML pass (no factor on this device, a refused pass, an ML overrun). Separable, since it is a fallback.
    var withoutMLPass: UpscalePlan {
        var p = self
        p.scaler = .lanczos
        p.mlScale = nil
        p.mlOutputWidth = targetWidth
        p.mlOutputHeight = targetHeight
        p.ewa = nil
        return p
    }

    /// No axis shrinks. Lanczos is built for upscaling only (`LanczosTaps`), and a stage that cannot be
    /// built would have moved the title off its native route for nothing.
    var scalesUpOnly: Bool { targetWidth >= sourceWidth && targetHeight >= sourceHeight }
}

/// The part of the source picture one upscale pass scales to its target, in source samples (coded, before
/// the pixel aspect ratio), fractional. Set while the picture is zoomed (Fill or Fit past painted bars), so
/// the visible part goes to the screen in one Lanczos pass instead of Lanczos for the whole frame and then
/// the compositor's bilinear zoom on top (Sodalite#118 follow-up, `docs/measurements.md`).
struct UpscaleWindow: Hashable, Sendable, CustomStringConvertible {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    /// The window normalized to a `width` x `height` picture, the form the view lays its layer out from.
    func normalized(toWidth width: Int, height: Int) -> CGRect {
        CGRect(x: x / Double(width), y: y / Double(height),
               width: self.width / Double(width), height: self.height / Double(height))
    }

    var description: String {
        String(format: "%.1fx%.1f @ %.2f,%.2f", width, height, x, y)
    }
}

/// Which scaler each source size gets from the two upscale options, for the load and for a mid-stream
/// size change (an adaptive ladder, a live channel switching between 720p and 1080i).
struct UpscaleSizePolicy: Equatable, Sendable {
    var lowResolution: Bool
    var requested: UpscaleScaler
    var fullHD: Bool
    /// What a Lanczos plan runs: EWA with these settings, or the separable Lanczos-3 when nil.
    var ewa: EWALanczosSettings?
    /// What a line-art plan runs (`LoadOptions.lineArt`).
    var lineArt: LineArtSettings

    init(lowResolution: Bool, requested: UpscaleScaler, fullHD: Bool, ewa: EWALanczosSettings? = nil,
         lineArt: LineArtSettings = LineArtSettings()) {
        self.lowResolution = lowResolution
        self.requested = requested
        self.fullHD = fullHD
        self.ewa = ewa
        self.lineArt = lineArt
    }

    init(_ options: LoadOptions) {
        self.init(lowResolution: options.upscalesLowResolutionVideo, requested: options.upscaleScaler,
                  fullHD: options.upscalesFullHDVideo, ewa: options.ewaLanczos, lineArt: options.lineArt)
    }

    /// Line art where it is asked for and the size allows; else Lanczos for a 1080p source under
    /// `upscalesFullHDVideo` (it beats the ML pass on cropped 1080p the automatic route would also take); else
    /// Lanczos for an automatic source above SD (AE#1229); else the requested scaler where
    /// `upscalesLowResolutionVideo` covers the size; else nil. An unknown size counts as covered, the
    /// geometry check refuses it.
    func scaler(width: Int, height: Int) -> UpscaleScaler? {
        let low = lowResolution && UpscaleRouteDecision.sizeAllowed(width: width, height: height, scaler: requested)
        if low, requested == .lineArt { return .lineArt }
        if fullHD, UpscaleRouteDecision.isFullHDClass(width: width, height: height) { return .lanczos }
        if low, requested == .automatic, UpscaleRouteDecision.isAboveSD(width: width, height: height) { return .lanczos }
        return low ? requested : nil
    }

    /// Whether the options still ask for `plan`'s scaler on its source, for an in-session rebuild. A
    /// Lanczos plan counts as line art's (its overrun fallback) and as the automatic route's (SD without
    /// an ML pass).
    func covers(_ plan: UpscalePlan) -> Bool {
        let wanted = scaler(width: plan.sourceWidth, height: plan.sourceHeight)
        return wanted == plan.scaler || (plan.scaler == .lanczos && (wanted == .lineArt || wanted == .automatic))
    }
}

/// Whether a load takes the low-resolution upscale route, and if not, why. Pure so every exit is
/// unit-testable; the load asks it once and logs `logLine`.
enum UpscaleRouteDecision: Equatable {

    case taken(UpscalePlan)
    case notTaken(Reason)

    /// Every reason the route is not taken, in the order the checks run.
    enum Reason: Equatable {
        case preferenceOff
        case unsupportedOS
        /// The simulator builds no stage. The automatic route is refused there, as it was while it needed
        /// MetalFX, which the simulator lacks.
        case stageNotBuilt
        case hdrOrDolbyVision
        case notEightBit420
        /// `.lineArt` and `.lanczos`: neither 8 nor 10-bit 4:2:0.
        case notFourTwoZero
        case geometryUnknown
        case notBelow1080p
        /// `.lineArt`, `.lanczos` and `upscalesFullHDVideo`: wider than 1920 or taller than 1080.
        case largerThan1080p
        /// Only `upscalesFullHDVideo` is on, and the source is 1280x720 or smaller.
        case belowFullHD
        case displayNotLarger
        case wirelessAirPlayRoute
        case demuxedAudioLive
        /// `LoadOptions.upscaleYieldsToAtmos`: the native path sends this track to the receiver as Atmos.
        case atmosOnNativePath
        case stageFailedEarlier
    }

    /// Whether an upscale would cost the title its Atmos (`LoadOptions.upscaleYieldsToAtmos`): the native
    /// path would play it, on a platform whose software path decodes E-AC-3 JOC, `softwareRoute` is not the
    /// decode into a bed, and nothing decodes the track on the native path either. The compressed route counts
    /// as a loss: tvOS plays it silent (`ObjectAudioRendering.apac` asks for it). `profile` is the
    /// probe's: only a decoded frame sets it, so a probe that ended before one leaves an Atmos track
    /// unrecognised, and it is upscaled.
    static func costsAtmos(
        audioCodecID: AVCodecID, audioProfile: Int32, routedSoftware: Bool, shapingActive: Bool,
        softwareRoute: SoftwareAtmosRoute, softwarePathDecodesJOC: Bool = SoftwareAtmosRoute.decodesJOCOnThisPlatform
    ) -> Bool {
        if case .decodedEAC3JOC = softwareRoute { return false }
        return softwarePathDecodesJOC && !routedSoftware && !shapingActive
            && audioCodecID == AV_CODEC_ID_EAC3 && audioProfile == 30
    }

    static func decide(
        preference: Bool, osSupportsStage: Bool, buildsAutomaticStage: Bool = true,
        source: SourceGeometry, isSDR: Bool, isDolbyVision: Bool, isEightBit420: Bool,
        display: CGSize, wirelessAirPlayRoute: Bool, demuxedAudioLive: Bool,
        mlScaleFactors: (Int, Int) -> [Float],
        scaler requested: UpscaleScaler = .automatic, isTenBit420: Bool = false, fullHD: Bool = false,
        ewa: EWALanczosSettings? = nil, lineArt: LineArtSettings = LineArtSettings(),
        yieldsToAtmos: Bool = false, stageFailedEarlier: (UpscalePlan) -> Bool = { _ in false }
    ) -> UpscaleRouteDecision {
        guard preference || fullHD else { return .notTaken(.preferenceOff) }
        guard osSupportsStage else { return .notTaken(.unsupportedOS) }
        guard isSDR, !isDolbyVision else { return .notTaken(.hdrOrDolbyVision) }
        let sized = UpscaleSizePolicy(lowResolution: preference, requested: requested, fullHD: fullHD)
            .scaler(width: source.width, height: source.height)
        switch sized ?? (preference ? requested : .lanczos) {
        case .automatic: guard isEightBit420 else { return .notTaken(.notEightBit420) }
        case .lineArt, .lanczos: guard isEightBit420 || isTenBit420 else { return .notTaken(.notFourTwoZero) }
        }
        guard source.width > 0, source.height > 0 else { return .notTaken(.geometryUnknown) }
        guard let scaler = sized else {
            return .notTaken(sizeRefusal(source, preference: preference, requested: requested, fullHD: fullHD))
        }
        guard var plan = makePlan(source: source, display: display, mlScaleFactors: mlScaleFactors, scaler: scaler),
              plan.targetWidth > source.width || plan.targetHeight > source.height,
              plan.scaler != .lanczos || plan.scalesUpOnly
        else { return .notTaken(.displayNotLarger) }
        plan.ewa = plan.ewaAboveSD(ewa)
        // Only a line-art plan carries the rung: `UpscaleFailureMemory` matches plans by equality, and a
        // remembered Lanczos failure must not stop matching because the host changed an unrelated option.
        if plan.scaler == .lineArt { plan.lineArt = lineArt }
        guard scaler != .automatic || buildsAutomaticStage else { return .notTaken(.stageNotBuilt) }
        // Any wireless AirPlay route, not only a receiver that shows video: the stage moves a session the
        // native path would play onto the software path, and there the sound goes to the speakers alone.
        guard !wirelessAirPlayRoute else { return .notTaken(.wirelessAirPlayRoute) }
        guard !demuxedAudioLive else { return .notTaken(.demuxedAudioLive) }
        guard !yieldsToAtmos else { return .notTaken(.atmosOnNativePath) }
        guard !stageFailedEarlier(plan) else { return .notTaken(.stageFailedEarlier) }
        return .taken(plan)
    }

    /// Why no scaler takes the source's size.
    private static func sizeRefusal(_ source: SourceGeometry, preference: Bool, requested: UpscaleScaler,
                                    fullHD: Bool) -> Reason {
        if sizeAllowed(width: source.width, height: source.height, scaler: .lanczos) {
            return preference ? .notBelow1080p : .belowFullHD
        }
        return preference && requested == .automatic && !fullHD ? .notBelow1080p : .largerThan1080p
    }

    /// Larger than 1280x720 on either axis, at most 1920x1080: the sources `upscalesFullHDVideo` takes. Not
    /// "1920 or 1080 exactly", because most 1080p rips are cropped (1916x1036, 1904x800, 1920x800).
    static func isFullHDClass(width: Int, height: Int) -> Bool {
        sizeAllowed(width: width, height: height, scaler: .lanczos) && (width > 1280 || height > 720)
    }

    /// The largest SD frame: PAL's 720x576, and 1024 across for a square-pixel 16:9 PAL picture.
    static let sdMaxWidth = 1024
    static let sdMaxHeight = 576

    /// Wider than 1024 or taller than 576: 720p and the like. The automatic route scales these with
    /// Lanczos (EWA where `ewaLanczos` asks), without the VT super-resolution pass (AE#1229). Measured on 13
    /// scenes, 720p to 2160p, VMAF NEG on an M1: the ML chain 63.7 clean and 58.0 at x264 CRF 20, Lanczos-3
    /// 83.6 and 67.3, EWA 82.5 and 66.8. The ML pass sharpens past the truth and halos at 1.5x, and costs
    /// ten times as much. SD keeps it: on MPEG-2 compressed DVD frames it scored 49.2 against 46.0, because
    /// it smooths the compression damage that Lanczos keeps.
    static func isAboveSD(width: Int, height: Int) -> Bool {
        width > sdMaxWidth || height > sdMaxHeight
    }

    /// What a line-art plan falls back to when it overruns (AE#1039): the automatic plan for the same
    /// source and display where it has a VT super-resolution pass (below 1080p), else Lanczos straight to
    /// the target, which costs about a third of line art.
    /// The automatic route takes 8-bit only, so `eightBit` false goes to Lanczos at every size. The pixel
    /// aspect comes from the plan's own target.
    static func lineArtFallback(for plan: UpscalePlan, eightBit: Bool = true,
                                mlScaleFactors: (Int, Int) -> [Float]) -> UpscalePlan? {
        guard plan.scaler == .lineArt else { return nil }
        var num = plan.targetWidth * plan.sourceHeight, den = plan.targetHeight * plan.sourceWidth
        guard num > 0, den > 0 else { return nil }
        var a = num, b = den
        while b != 0 { (a, b) = (b, a % b) }
        num /= a; den /= a
        let source = SourceGeometry(width: plan.sourceWidth, height: plan.sourceHeight, sarNum: num, sarDen: den)
        let display = CGSize(width: plan.displayWidth, height: plan.displayHeight)
        if lineArtFallbackScaler(width: plan.sourceWidth, height: plan.sourceHeight, eightBit: eightBit) == .automatic,
           let automatic = makePlan(source: source, display: display, mlScaleFactors: mlScaleFactors, scaler: .automatic),
           automatic.mlScale != nil {
            return automatic
        }
        return makePlan(source: source, display: display, mlScaleFactors: mlScaleFactors, scaler: .lanczos)
            .flatMap { $0.scalesUpOnly ? $0 : nil }
    }

    /// The scaler a stage that fell back from line art runs at a size: the automatic route (VT super
    /// resolution, then Lanczos) for 8-bit SD, Lanczos for everything else, 720p included (AE#1229). The
    /// fallback itself and every later size change of that session use it.
    static func lineArtFallbackScaler(width: Int, height: Int, eightBit: Bool) -> UpscaleScaler {
        eightBit && sizeAllowed(width: width, height: height, scaler: .automatic) && !isAboveSD(width: width, height: height)
            ? .automatic : .lanczos
    }

    /// Below 1080p for `.automatic` (VT super resolution does not take 1080p); up to and including 1080p for
    /// `.lineArt`, whose 2x then fills a UHD display, and for `.lanczos`.
    static func sizeAllowed(width: Int, height: Int, scaler: UpscaleScaler) -> Bool {
        switch scaler {
        case .automatic: return width < 1920 && height < 1080
        case .lineArt, .lanczos: return width <= 1920 && height <= 1080
        }
    }

    /// The plan for `source` on `display`, or nil when either size is not positive. Also used to rebuild
    /// the plan when the decoded size changes mid-stream. An `.automatic` source with no ML factor that
    /// fits gets the `.lanczos` plan: after the ML pass the automatic route finishes with Lanczos anyway,
    /// and without it Lanczos scores what MetalFX did at a quarter of the cost (`docs/measurements.md`,
    /// Which scaler below 1080p).
    static func makePlan(
        source: SourceGeometry, display: CGSize, mlScaleFactors: (Int, Int) -> [Float],
        scaler: UpscaleScaler = .automatic
    ) -> UpscalePlan? {
        let displayW = Int(display.width.rounded(.down))
        let displayH = Int(display.height.rounded(.down))
        guard source.width > 0, source.height > 0, displayW > 0, displayH > 0 else { return nil }

        let sar = source.effectiveSAR
        let aspect = Double(source.width * sar.num) / Double(source.height * sar.den)
        var targetW = displayW
        var targetH = Int((Double(displayW) / aspect).rounded(.down))
        if targetH > displayH {
            targetH = displayH
            targetW = Int((Double(displayH) * aspect).rounded(.down))
        }
        targetW = even(min(targetW, displayW))
        targetH = even(min(targetH, displayH))
        guard targetW > 0, targetH > 0 else { return nil }

        if scaler == .lanczos {
            return UpscalePlan(
                sourceWidth: source.width, sourceHeight: source.height, mlScale: nil,
                mlOutputWidth: targetW, mlOutputHeight: targetH,
                targetWidth: targetW, targetHeight: targetH, displayWidth: displayW, displayHeight: displayH,
                scaler: .lanczos)
        }
        if scaler == .lineArt {
            return UpscalePlan(
                sourceWidth: source.width, sourceHeight: source.height, mlScale: nil,
                mlOutputWidth: source.width * 2, mlOutputHeight: source.height * 2,
                targetWidth: targetW, targetHeight: targetH, displayWidth: displayW, displayHeight: displayH,
                scaler: .lineArt)
        }

        var mlScale: Float?
        var mlW = source.width
        var mlH = source.height
        for factor in mlScaleFactors(source.width, source.height).sorted(by: >) where factor > 1 {
            let w = even(Int((Float(source.width) * factor).rounded(.down)))
            let h = even(Int((Float(source.height) * factor).rounded(.down)))
            if w <= targetW, h <= targetH {
                mlScale = factor
                mlW = w
                mlH = h
                break
            }
        }
        let plan = UpscalePlan(
            sourceWidth: source.width, sourceHeight: source.height, mlScale: mlScale,
            mlOutputWidth: mlW, mlOutputHeight: mlH, targetWidth: targetW, targetHeight: targetH,
            displayWidth: displayW, displayHeight: displayH)
        return mlScale == nil ? plan.withoutMLPass : plan
    }

    private static func even(_ value: Int) -> Int { value & ~1 }

    /// The one-pass plan for a zoomed picture: separable Lanczos-3 from the part of the source that shows in
    /// `box` straight to the screen pixels it covers. `area` and `scaling` are the engine's fill zoom
    /// (`PictureFillGeometry`, with the source's presentation size as the plane and `box` as the bounds),
    /// `box` the pixel size of the view the picture fills, at most the display. nil keeps the whole-frame
    /// plan: the zoom changes nothing (the rule that greys out the host's menu), or the visible part would
    /// have to shrink on an axis (a view smaller than the source).
    ///
    /// The target is the visible rectangle rounded to even pixels, and the window is sized from the target
    /// so the ratio is exact; it stays centred where the zoom puts the screen's centre, moved back inside
    /// the picture if rounding pushed it past an edge.
    static func windowPlan(source: SourceGeometry, area: CGRect, scaling: PictureScaling, box: CGSize,
                           display: CGSize) -> UpscalePlan? {
        guard source.width > 0, source.height > 0, box.width >= 2, box.height >= 2 else { return nil }
        let sar = source.effectiveSAR
        let presentation = CGSize(width: Double(source.width * sar.num) / Double(sar.den), height: Double(source.height))
        guard PictureFillGeometry.changesPicture(presentationSize: presentation, area: area, bounds: box,
                                                 scaling: scaling) else { return nil }
        let zoomed = PictureFillGeometry.planeRect(presentationSize: presentation, area: area, bounds: box,
                                                   scaling: scaling)
        let visible = zoomed.intersection(CGRect(origin: .zero, size: box))
        guard !visible.isNull, visible.width >= 2, visible.height >= 2 else { return nil }
        let targetW = even(Int(visible.width.rounded())), targetH = even(Int(visible.height.rounded()))
        // Screen pixels per source sample on each axis.
        let kx = Double(zoomed.width) / Double(source.width), ky = Double(zoomed.height) / Double(source.height)
        guard targetW >= 2, targetH >= 2, kx >= 1, ky >= 1 else { return nil }
        func span(centre: Double, target: Int, k: Double, extent: Int) -> (start: Double, length: Double) {
            let length = min(Double(target) / k, Double(extent))
            let start = min(max(centre - length / 2, 0), Double(extent) - length)
            return (start, length)
        }
        let h = span(centre: Double(visible.midX - zoomed.minX) / kx, target: targetW, k: kx, extent: source.width)
        let v = span(centre: Double(visible.midY - zoomed.minY) / ky, target: targetH, k: ky, extent: source.height)
        let window = UpscaleWindow(x: h.start, y: v.start, width: h.length, height: v.length)
        return UpscalePlan(
            sourceWidth: source.width, sourceHeight: source.height, mlScale: nil,
            mlOutputWidth: targetW, mlOutputHeight: targetH, targetWidth: targetW, targetHeight: targetH,
            displayWidth: Int(display.width.rounded(.down)), displayHeight: Int(display.height.rounded(.down)),
            scaler: .lanczos, ewa: nil, window: window)
    }

    /// Only PQ and HLG count as HDR here; an unspecified or unknown transfer is treated as SDR.
    static func isSDR(colorTransfer: AVColorTransferCharacteristic) -> Bool {
        colorTransfer != AVCOL_TRC_SMPTE2084 && colorTransfer != AVCOL_TRC_ARIB_STD_B67
    }

    /// 10-bit 4:2:0 decoder output, which only the line-art stage takes. Same rules as `isEightBit420`.
    static func isTenBit420(pixelFormat: Int32, bitsPerRawSample: Int32) -> Bool {
        let format = AVPixelFormat(rawValue: pixelFormat)
        guard format != AV_PIX_FMT_NONE, let desc = av_pix_fmt_desc_get(format) else {
            return bitsPerRawSample == 10
        }
        let d = desc.pointee
        let excluded = UInt64(AV_PIX_FMT_FLAG_RGB) | UInt64(AV_PIX_FMT_FLAG_HWACCEL) | UInt64(AV_PIX_FMT_FLAG_PAL)
        return d.nb_components >= 3 && d.comp.0.depth == 10 && d.log2_chroma_w == 1 && d.log2_chroma_h == 1
            && d.flags & excluded == 0
    }

    /// The stage takes 8-bit 4:2:0 decoder output only. A known pixel format decides; without one the raw
    /// sample depth does, and an unknown depth counts as not 8-bit.
    static func isEightBit420(pixelFormat: Int32, bitsPerRawSample: Int32) -> Bool {
        let format = AVPixelFormat(rawValue: pixelFormat)
        guard format != AV_PIX_FMT_NONE, let desc = av_pix_fmt_desc_get(format) else {
            return (1...8).contains(bitsPerRawSample)
        }
        let d = desc.pointee
        let excluded = UInt64(AV_PIX_FMT_FLAG_RGB) | UInt64(AV_PIX_FMT_FLAG_HWACCEL) | UInt64(AV_PIX_FMT_FLAG_PAL)
        return d.nb_components >= 3 && d.comp.0.depth == 8 && d.log2_chroma_w == 1 && d.log2_chroma_h == 1
            && d.flags & excluded == 0
    }

    /// What an in-session rebuild hands the next software host, and the status it republishes before that
    /// host's first frame. The option turned off builds no stage and publishes nothing; a stage that
    /// disabled itself stays off for the session and keeps its disabled status.
    static func forRebuild(
        sessionPlan: UpscalePlan?, optionOn: Bool, disabled: UpscaleStatus?
    ) -> (plan: UpscalePlan?, status: UpscaleStatus?) {
        guard optionOn, let sessionPlan else { return (nil, nil) }
        if let disabled { return (nil, disabled) }
        return (sessionPlan, nil)
    }

    var plan: UpscalePlan? {
        if case let .taken(plan) = self { return plan }
        return nil
    }

    /// The one diagnostic line for a load, or nil when the preference is off.
    var logLine: String? {
        switch self {
        case .notTaken(.preferenceOff):
            return nil
        case let .taken(plan) where plan.scaler == .lanczos:
            return "[Upscale] taken: \(plan.sourceWidth)x\(plan.sourceHeight) -> \(plan.targetWidth)x\(plan.targetHeight) "
                + (plan.ewa.map { "(EWA Lanczos: \($0.logDescription))" } ?? "(Lanczos)")
        case let .taken(plan) where plan.scaler == .lineArt:
            let rest = plan.mlOutputWidth == plan.targetWidth && plan.mlOutputHeight == plan.targetHeight
                ? "" : ", then bilinear"
            return "[Upscale] taken: \(plan.sourceWidth)x\(plan.sourceHeight) -> \(plan.targetWidth)x\(plan.targetHeight) "
                + "(line art 2x to \(plan.mlOutputWidth)x\(plan.mlOutputHeight)\(rest))"
        case let .taken(plan):
            let ml = plan.mlScale.map {
                "ML \(String(format: "%g", $0))x to \(plan.mlOutputWidth)x\(plan.mlOutputHeight)"
            }
            let stages = [ml, plan.needsFinalScale ? "Lanczos" : nil].compactMap { $0 }.joined(separator: ", then ")
            return "[Upscale] taken: \(plan.sourceWidth)x\(plan.sourceHeight) -> "
                + "\(plan.targetWidth)x\(plan.targetHeight) (\(stages))"
        case let .notTaken(reason):
            return "[Upscale] not taken (\(reason.text))"
        }
    }
}

extension EWALanczosSettings {
    /// libplacebo's name for the filter, then the anti-ringing and sigmoid in effect: `ewa_lanczos`,
    /// `ewa_lanczos4sharpest, antiringing 0.8`, `ewa_lanczossharp, sigmoid`.
    var logDescription: String {
        let taps = EWATaps(self)
        return [filter.libplaceboName,
                taps.antiringing > 0 ? String(format: "antiringing %g", taps.antiringing) : nil,
                sigmoid ? "sigmoid" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}

extension EWALanczosSettings.Filter {
    /// The filter's name in libplacebo (and mpv's `scale=`): `ewa_lanczos`, `ewa_lanczossharp`,
    /// `ewa_lanczos4sharpest`.
    public var libplaceboName: String {
        switch self {
        case .ewaLanczos: return "ewa_lanczos"
        case .ewaLanczosSharp: return "ewa_lanczossharp"
        case .ewaLanczos4Sharpest: return "ewa_lanczos4sharpest"
        }
    }
}

extension UpscaleRouteDecision.Reason {
    var text: String {
        switch self {
        case .preferenceOff: return "upscalesLowResolutionVideo and upscalesFullHDVideo are off"
        case .unsupportedOS: return "needs OS 26"
        case .stageNotBuilt: return "the upscale stage is not built for the simulator"
        case .hdrOrDolbyVision: return "HDR or Dolby Vision source"
        case .notEightBit420: return "source is not 8-bit 4:2:0"
        case .notFourTwoZero: return "source is not 8 or 10-bit 4:2:0"
        case .geometryUnknown: return "source size unknown"
        case .notBelow1080p: return "source is not below 1080p"
        case .largerThan1080p: return "source is larger than 1920x1080"
        case .belowFullHD: return "source is 720p or smaller and upscalesLowResolutionVideo is off"
        case .displayNotLarger: return "display is not larger than the source"
        case .wirelessAirPlayRoute: return "a wireless AirPlay receiver holds the audio route"
        case .demuxedAudioLive: return "live stream with demuxed audio"
        case .atmosOnNativePath: return "the Dolby Digital Plus track carries Atmos, which only the native path would keep"
        case .stageFailedEarlier: return "the stage disabled itself for this plan earlier in this process"
        }
    }
}

/// The plans whose stage disabled itself, remembered for the process so a reload or a later title with the
/// same geometry stays on the route it would have taken without the stage. Keyed with the frame rate, like
/// `MLCostMemory`: a stage that gave up at one rate blocks the same plan at that rate or faster, not
/// a slower title it might have kept up with. An unknown rate on either side counts as a match.
enum UpscaleFailureMemory {
    private struct Entry: Hashable {
        let plan: UpscalePlan
        let frameRate: Double?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var failed: Set<Entry> = []

    static func record(_ plan: UpscalePlan, frameRate: Double?) {
        lock.lock(); failed.insert(Entry(plan: key(plan), frameRate: frameRate)); lock.unlock()
    }

    /// The line-art rung is left out (AE#1317): a stage that failed on one rung fails on the others, and
    /// the rung a session runs moves with its overruns, which `LineArtCostMemory` keeps.
    private static func key(_ plan: UpscalePlan) -> UpscalePlan {
        var key = plan
        key.lineArt = LineArtSettings()
        return key
    }

    /// 1% slack, so 23.976 counts as at least as fast as 24.
    static func contains(_ plan: UpscalePlan, frameRate: Double?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let plan = key(plan)
        return failed.contains { entry in
            guard entry.plan == plan else { return false }
            guard let failedAt = entry.frameRate, let frameRate else { return true }
            return frameRate >= failedAt * 0.99
        }
    }

    static func reset() {
        lock.lock(); failed.removeAll(); lock.unlock()
    }
}

// MARK: - Process-wide line-art cost

/// Here and not beside `FrameUpscaler` because the load reads it on every platform, the simulator included,
/// where the stage itself is not built.
/// Line-art overruns seen in this process (AE#1039, AE#1317). Each one names the rung that overran by its
/// cost (`LineArtSettings.multiplyAdds`), so it covers every rung at least as heavy, for a later source at
/// least as large at a frame interval no longer. A stage starts on the first rung of its ladder no overrun
/// covers (`startingRung`); when every rung is covered, the load decides for the fallback scaler instead.
///
/// An overrun counts for later stages only once it happened twice (`strikesToRemember`). One window over
/// budget can be the device rather than the stage: a GPU still clocked down after a pause, a burst of other
/// GPU work, a thermal dip. That costs the stage it happened in, and the next stage tries again; a stage
/// that cannot keep up overruns there too and is then remembered.
enum LineArtCostMemory {
    /// Overruns of a stage this one covers before a later stage starts on the fallback.
    static let strikesToRemember = 2

    struct Overrun: Equatable, Sendable {
        var width: Int, height: Int
        var frameInterval: Double
        var meanMs: Double
        /// The cost per pixel of what overran: a line-art rung's multiply-adds. 0 for a ledger whose
        /// entries all cost the same per pixel (`EWACostMemory` folds its cost into the pixels).
        var work = 0
        /// How often an overrun this entry stands for was recorded.
        var strikes = 1
        var pixels: Int { width * height }

        init(width: Int, height: Int, frameInterval: Double, meanMs: Double, work: Int = 0, strikes: Int = 1) {
            self.width = width
            self.height = height
            self.frameInterval = frameInterval
            self.meanMs = meanMs
            self.work = work
            self.strikes = strikes
        }

        /// 1% slack, so 24 fps counts as at least as fast as 23.976.
        func covers(pixels other: Int, frameInterval interval: Double, work otherWork: Int = 0) -> Bool {
            other >= pixels && interval <= frameInterval * 1.01 && otherWork >= work
        }

        /// This entry takes `other`'s strike: the same work, on at most as many pixels at an interval at
        /// least as long. Strikes stay per work level, as they were per rung: a stage that walks down its
        /// whole ladder in one session is one strike on each rung, not several on the lowest.
        func standsFor(_ other: Overrun) -> Bool {
            pixels <= other.pixels && frameInterval >= other.frameInterval && work == other.work
        }
    }

    final class Ledger: @unchecked Sendable {
        private let lock = NSLock()
        private var overruns: [Overrun] = []

        func withOverruns<T>(_ body: (inout [Overrun]) -> T) -> T {
            lock.lock(); defer { lock.unlock() }
            return body(&overruns)
        }
    }

    /// One for the process. A test binds its own, so a parallel test's reset cannot empty it.
    @TaskLocal static var ledger = Ledger()

    /// `rung` overran on `plan`'s source at `frameInterval`.
    static func record(plan: UpscalePlan, rung: LineArtSettings, frameInterval: Double, meanMs: Double) {
        let overrun = Overrun(width: plan.sourceWidth, height: plan.sourceHeight, frameInterval: frameInterval,
                              meanMs: meanMs, work: rung.multiplyAdds)
        ledger.withOverruns { record(overrun, into: &$0) }
    }

    /// The strike rule every overrun ledger shares (this one and `EWACostMemory`).
    static func record(_ overrun: Overrun, into list: inout [Overrun]) {
        // One already standing for this one (as light and as slow, or lighter and slower) takes the strike.
        if let i = list.firstIndex(where: { $0.standsFor(overrun) }) {
            list[i].strikes += 1
            return
        }
        // Entries this one stands for give it their strikes.
        let carried = list.filter { overrun.standsFor($0) }.reduce(0) { $0 + $1.strikes }
        list.removeAll { overrun.standsFor($0) }
        var entry = overrun
        entry.strikes = max(overrun.strikes, 1) + carried
        list.append(entry)
    }

    /// The remembered entry of `list` covering `pixels` of `work` at `frameInterval` (unknown counts as
    /// covered by any rate, like `UpscaleFailureMemory`).
    static func remembered(in list: [Overrun], pixels: Int, frameInterval: Double?, work: Int = 0) -> Overrun? {
        list.first { o in
            guard o.strikes >= strikesToRemember else { return false }
            guard let frameInterval else { return pixels >= o.pixels && work >= o.work }
            return o.covers(pixels: pixels, frameInterval: frameInterval, work: work)
        }
    }

    /// The overrun covering `rung` on `plan`'s source at `frameInterval`, nil when it may run.
    static func overrun(covering plan: UpscalePlan, rung: LineArtSettings, frameInterval: Double?) -> Overrun? {
        ledger.withOverruns {
            remembered(in: $0, pixels: plan.sourceWidth * plan.sourceHeight, frameInterval: frameInterval,
                       work: rung.multiplyAdds)
        }
    }

    /// The first rung of `plan.lineArt`'s ladder no overrun covers, nil when every rung is (the load then
    /// falls back), and the overrun that moved it below the requested rung, if one did.
    static func startingRung(for plan: UpscalePlan, frameInterval: Double?) -> (rung: LineArtSettings?, overrun: Overrun?) {
        var moved: Overrun?
        for rung in plan.lineArt.ladder {
            guard let overrun = overrun(covering: plan, rung: rung, frameInterval: frameInterval) else {
                return (rung, moved)
            }
            moved = moved ?? overrun
        }
        return (nil, moved)
    }

    static func reset() {
        ledger.withOverruns { $0.removeAll() }
    }
}

/// Every process-wide memory of an upscale stage that overran or switched itself off, forgotten together
/// when the viewer turns the stage on again by hand.
enum UpscaleCostMemories {
    static func forget() {
        UpscaleFailureMemory.reset()
        LineArtCostMemory.reset()
        #if !targetEnvironment(simulator)
        MLCostMemory.reset()
        #endif
        EWACostMemory.reset()
    }
}

/// EWA Lanczos overruns seen in this process: a later Lanczos plan with at least as much EWA work, at a
/// frame interval no longer, starts on the separable Lanczos-3 instead. Counted like `LineArtCostMemory`:
/// one overrun costs the stage it happened in, a second one covering the same plan is remembered, so a
/// GPU clock that dropped during a pause does not cost EWA for the rest of the process.
///
/// The work is output samples times the filter's footprint, not source pixels: EWA reads the same window
/// for every output sample, so 720p and 1080p to 4K cost about the same (5.3 and 6.0 ms on an A15), and a
/// wider filter costs more at the same size.
enum EWACostMemory {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var overruns: [LineArtCostMemory.Overrun] = []

    /// Output samples times the filter's radius squared (in hundredths), which the taps per sample follow.
    static func work(of plan: UpscalePlan, settings: EWALanczosSettings) -> Int {
        let radius = EWATaps(settings).cutRadius
        return plan.targetWidth * plan.targetHeight * Int((radius * radius * 100).rounded())
    }

    static func record(plan: UpscalePlan, settings: EWALanczosSettings, frameInterval: Double, meanMs: Double) {
        lock.lock(); defer { lock.unlock() }
        // `pixels` stands for the work here: width carries it, height is 1.
        LineArtCostMemory.record(LineArtCostMemory.Overrun(width: work(of: plan, settings: settings), height: 1,
                                                           frameInterval: frameInterval, meanMs: meanMs),
                                 into: &overruns)
    }

    static func overrun(covering plan: UpscalePlan, settings: EWALanczosSettings,
                        frameInterval: Double?) -> LineArtCostMemory.Overrun? {
        lock.lock(); defer { lock.unlock() }
        return LineArtCostMemory.remembered(in: overruns, pixels: work(of: plan, settings: settings),
                                            frameInterval: frameInterval)
    }

    static func reset() {
        lock.lock(); overruns.removeAll(); lock.unlock()
    }
}
