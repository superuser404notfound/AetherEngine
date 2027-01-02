import Foundation
import Combine
import CoreGraphics
import CoreMedia
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
@_spi(Diagnostics) import AetherEngine
import os
import Vision
#if canImport(AppKit)
import AppKit
#endif

/// #544: the still drill writes what it decoded, because a hit count says the call returned an image
/// and only the file says it is the right picture.
private func writeStillPNG(_ image: CGImage, to path: String) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil
    ) else { return false }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest)
}

// MARK: - play

/// A host's post-play audio-track pick, replayed on the CLI (#337). The delay is the whole
/// point: a host that applies a viewer's preferred language milliseconds after `play()`
/// rebuilds the session at `resumeAt = 0`, which is the only shape where the rebuilt
/// session's renderer can fill before the newly selected stream's first packet arrives.
struct AudioSwitchRequest {
    let index: Int
    let delayMilliseconds: Int
}

/// A host changing the teletext caption page on a channel that is already playing (#364). nil page
/// means back to libzvbi auto-detect. The delay is what makes the run a test of the runtime path
/// rather than of the load option: it has to land after a teletext track is selected and showing.
struct TeletextPageSwitchRequest {
    let page: Int?
    let delayMilliseconds: Int
}

/// A host nudging the audio delay on a session that is already playing (AE#464). Milliseconds,
/// because that is the unit a lip-sync control is reasoned about in. The delay is what makes the run
/// a test of the runtime path, which is the interesting half: at load the offset is just a number
/// handed to a muxer or a decoder, while mid-session it has to reach media the session has already
/// committed to the previous value.
struct AudioDelaySwitchRequest {
    let milliseconds: Int
    let delayMilliseconds: Int
}

/// A host changing the audio shaping on a session that is already playing (AE#923).
struct AudioShapingSwitchRequest {
    let shaping: AudioShaping
    let delayMilliseconds: Int
}

/// `off`, or a comma list of `ch=N`, `dialogue=DB`, `night` (the engine's night preset),
/// `gain=DB` (a plain gain: a 1:1 compressor with that makeup), `loudness=LUFS` (AE#1036) and
/// `lfe=DB` (the LFE level in a fold that drops it, AE#1044) and `binaural` (headphone render).
func parseAudioShapingSpec(_ spec: String) -> AudioShaping? {
    var shaping = AudioShaping()
    guard spec != "off" else { return shaping }
    for token in spec.split(separator: ",").map(String.init) {
        let kv = token.split(separator: "=", maxSplits: 1).map(String.init)
        switch (kv[0], kv.count == 2 ? kv[1] : nil) {
        case ("ch", let v?): guard let n = Int(v) else { return nil }; shaping.maxChannels = n
        case ("dialogue", let v?): guard let db = Double(v) else { return nil }; shaping.dialogueGainDB = db
        case ("night", nil): shaping.compressor = .night
        case ("gain", let v?):
            guard let db = Double(v) else { return nil }
            shaping.compressor = .init(thresholdDB: 0, ratio: 1, makeupGainDB: db)
        case ("loudness", let v?): guard let lufs = Double(v) else { return nil }; shaping.loudnessTargetLUFS = lufs
        case ("lfe", let v?): guard let db = Double(v) else { return nil }; shaping.lfeMixDB = db
        case ("binaural", nil): shaping.binaural = true
        default: return nil
        }
    }
    return shaping
}

/// A host correcting a `LoadOption` on a session that is already playing (#460). The delay is what
/// makes the run a test of the runtime path rather than of the load option: it has to land on a
/// session that is playing, or the run proves nothing the load option did not already prove.
struct LoadOptionCorrectionRequest {
    let changes: [LoadOptionChange]
    let delayMilliseconds: Int
}

/// The corrections the harness can drive. Deliberately a short list of levers whose effect is
/// visible from a CLI run, plus two that exist to drive the two ways a correction can NOT happen:
/// `isLive`, a load-identity field, which has to be observably refused rather than observably
/// ignored, and `autoplay`, which is neither refused nor applied (the rebuild takes the session's
/// own transport, AE#464 round 2) and could until round 3 only be read off the code.
enum LoadOptionChange {
    case header(name: String, value: String)
    case audioBridgeMode(AudioBridgeMode)
    case preferredAudioLanguages([String])
    case decodePath(DecodePath)
    case dolbyVisionHandling(DolbyVisionHandling)
    case untaggedVideoColor(UntaggedVideoColor)
    case preferDualLayerDolbyVision(Bool)
    case isLive(Bool)
    case autoplay(Bool)
    case closedCaptions(EmbeddedClosedCaptionPreference)

    var label: String {
        switch self {
        case .header(let name, _): return "httpHeaders[\(name)]"
        case .audioBridgeMode(let mode): return "audioBridgeMode=\(mode.rawValue)"
        case .preferredAudioLanguages(let langs): return "preferredAudioLanguages=\(langs.joined(separator: ","))"
        case .decodePath(let path): return "preferredDecodePath=\(path.rawValue)"
        case .dolbyVisionHandling(let handling): return "dolbyVisionHandling=\(handling.rawValue)"
        case .untaggedVideoColor(let color): return "untaggedVideoColor=\(color)"
        case .preferDualLayerDolbyVision(let flag): return "preferDualLayerDolbyVision=\(flag)"
        case .isLive(let value): return "isLive=\(value)"
        case .autoplay(let value): return "autoplay=\(value)"
        case .closedCaptions(let preference): return "embeddedClosedCaptionPreference=\(preference.rawValue)"
        }
    }

    func apply(to options: inout LoadOptions) {
        switch self {
        case .header(let name, let value): options.httpHeaders[name] = value
        case .audioBridgeMode(let mode): options.audioBridgeMode = mode
        case .preferredAudioLanguages(let langs): options.preferredAudioLanguages = langs
        case .decodePath(let path): options.preferredDecodePath = path
        case .dolbyVisionHandling(let handling): options.dolbyVisionHandling = handling
        case .untaggedVideoColor(let color): options.untaggedVideoColor = color
        case .preferDualLayerDolbyVision(let flag): options.preferDualLayerDolbyVision = flag
        case .isLive(let value): options.isLive = value
        case .autoplay(let value): options.autoplay = value
        case .closedCaptions(let preference): options.embeddedClosedCaptionPreference = preference
        }
    }
}

/// Full playback-session smoke test: load a URL exactly like a host app (VOD by
/// default, `--live` for the live path), autoplay, print 1 Hz transport telemetry,
/// and optionally activate an embedded subtitle track (`--subs <codec-or-lang>`)
/// and log every overlay cue that arrives. Repro harness for "loads but never
/// plays" reports and for live teletext end-to-end validation (#107).
func runPlay(url: URL, seconds: Double, live: Bool, nativeHLS: Bool = false, liveIngest: Bool = false, fastZap: Bool = false, liveStartImmediately: Bool = true, liveRebufferResume: Double? = nil, liveCushion: Double? = nil, liveJoinAtStart: Bool = false, dvrWindow: Double?, subsPick: String?, hostCalls: [String], audioStats: Bool = false, frameTap: Bool = false, liveReopenParameter: String? = nil, seekEvery: Double? = nil, seekPattern: [Double] = [], seekCount: Int? = nil, seekAfter: Int? = nil, startPosition: Double? = nil, mallocCensus: Bool = false, forceSoftware: Bool = false, softwareEscalation: Bool = true,
                    censusThresholdMB: Int? = nil, censusHz: Double? = nil, frameTimes: Bool = false, presentTimes: Bool = false, servedURL: Bool = false, pictureProbe: Bool = false, pictureOrigin: Double = 0, nativeVideoFrameDiagnostics: Bool = false, nativeVideoFrameRecovery: Bool = false,
                    sidecars: [ExternalSubtitleTrack] = [], audioSwitch: AudioSwitchRequest? = nil,
                    teletextPage: Int? = nil, closedCaptions: EmbeddedClosedCaptionPreference? = nil, teletextSwitch: TeletextPageSwitchRequest? = nil, subtitleReach: SubtitleReachRequest? = nil,
                    audioDelayMs: Int = 0, audioDelaySwitches: [AudioDelaySwitchRequest] = [],
                    audioShaping: AudioShaping = AudioShaping(), audioShapingSwitches: [AudioShapingSwitchRequest] = [],
                    pausedMount: Bool = false,
                    optionCorrection: LoadOptionCorrectionRequest? = nil,
                    sequentialOrigin: Bool = false, maxConcurrentRequests: Int? = nil, heldConnection: Bool = false, progressiveSegments: Bool = true, objectAudioRendering: ObjectAudioRendering = .off, rendersDTSX: Bool = true, declaredDuration: Double? = nil,
                    httpHeaders: [String: String] = [:],
                    decryption: ClearKeyDecryption? = nil,
                    deinterlaceFieldRate: DeinterlaceFieldRate = .field,
                    deinterlaceDecomb: Bool = false,
                    inverseTelecine: InverseTelecineMode = .auto,
                    assertDolbyVision: Bool = false,
                    preserveASSMarkup: Bool = false,
                    skipAttachments: Bool = false,
                    attachmentsAtOpen: Bool = false,
                    attachmentsAtFirstFrame: Bool = false,
                    serveIFrames: Bool = false,
                    bitmapText: Bool = false,
                    dolbyVisionHandling: DolbyVisionHandling = .automatic, convertsHDR10PlusToDolbyVision: Bool = false, preferDualLayerDolbyVision: Bool = false,
                    dualLayerRoute: DualLayerRoute = .softwareHost,
                    upscalesLowResolutionVideo: Bool = false, upscaleScaler: UpscaleScaler = .automatic, upscalesFullHDVideo: Bool = false,
                    ewaLanczos: EWALanczosSettings? = nil, lineArt: LineArtSettings = LineArtSettings(),
                    videoProcessing: VideoProcessingOptions? = nil,
                    attachSurface: Bool = false, record: URL? = nil, recordBehind: Double? = nil, readinessBudget: Double? = nil, timelineOrigin: Double? = nil) -> Int32 {
    EngineLog.handler = { print($0) }
    if mallocCensus {
        AetherEngine.setLargeAllocationCensusEnabled(
            true,
            triggerThresholdMB: censusThresholdMB ?? 32,
            triggerPollHz: censusHz ?? 8)
    }
    // AE#461: `play --sw` drives `LoadOptions.preferredDecodePath`, the shipping per-session lever,
    // rather than the process-global test hook it used before. The hook forces every session on the
    // engine, so it could never exercise the thing a host actually calls.
    if forceSoftware { print("[aetherctl] decode path: preferredDecodePath=.software (#461)") }
    if !softwareEscalation { print("[aetherctl] escalatesToSoftwarePath=false (AE#629)") }
    if let audioSwitch {
        print("[aetherctl] audio switch: selectAudioTrack(index: \(audioSwitch.index)) "
              + "\(audioSwitch.delayMilliseconds) ms after the load returns")
    }
    print(EngineLog.redacted("aetherctl play: \(url.absoluteString) (seconds=\(seconds) live=\(live) nativeHLS=\(nativeHLS) liveIngest=\(liveIngest) dvrWindow=\(dvrWindow.map { String($0) } ?? "nil") subs=\(subsPick ?? "off") hostCalls=\(hostCalls.isEmpty ? "none" : hostCalls.joined(separator: "+")) audioStats=\(audioStats) seekEvery=\(seekEvery.map { String($0) } ?? "off") seekCount=\(seekCount.map { String($0) } ?? "unbounded") seekPattern=\(seekPattern.isEmpty ? "off" : seekPattern.map { String($0) }.joined(separator: "/")) startPosition=\(startPosition.map { String($0) } ?? "0"))"))
    print("")
    // CFRunLoopRun, not a blocking semaphore: AetherEngine is @MainActor, so parking the main thread would deadlock the executor.
    let box = UncheckedBox<Int32?>(nil)
    Task { @MainActor in
        box.value = await playSmokeTest(url: url, seconds: seconds, live: live, forceSoftware: forceSoftware, softwareEscalation: softwareEscalation, nativeHLS: nativeHLS, liveIngest: liveIngest, fastZap: fastZap, liveStartImmediately: liveStartImmediately, liveRebufferResume: liveRebufferResume, liveCushion: liveCushion, liveJoinAtStart: liveJoinAtStart, dvrWindow: dvrWindow, subsPick: subsPick, hostCalls: hostCalls, audioStats: audioStats, frameTap: frameTap, liveReopenParameter: liveReopenParameter, seekEvery: seekEvery, seekPattern: seekPattern, seekCount: seekCount, seekAfter: seekAfter, startPosition: startPosition, frameTimes: frameTimes, presentTimes: presentTimes, servedURL: servedURL, pictureProbe: pictureProbe, pictureOrigin: pictureOrigin, nativeVideoFrameDiagnostics: nativeVideoFrameDiagnostics, nativeVideoFrameRecovery: nativeVideoFrameRecovery, sidecars: sidecars, audioSwitch: audioSwitch, teletextPage: teletextPage, closedCaptions: closedCaptions, teletextSwitch: teletextSwitch, subtitleReach: subtitleReach, audioDelayMs: audioDelayMs, audioDelaySwitches: audioDelaySwitches, audioShaping: audioShaping, audioShapingSwitches: audioShapingSwitches, pausedMount: pausedMount, optionCorrection: optionCorrection, sequentialOrigin: sequentialOrigin, maxConcurrentRequests: maxConcurrentRequests, heldConnection: heldConnection, progressiveSegments: progressiveSegments, objectAudioRendering: objectAudioRendering, rendersDTSX: rendersDTSX, preferDualLayerDolbyVision: preferDualLayerDolbyVision, dualLayerRoute: dualLayerRoute, upscalesLowResolutionVideo: upscalesLowResolutionVideo, upscaleScaler: upscaleScaler, upscalesFullHDVideo: upscalesFullHDVideo, ewaLanczos: ewaLanczos, lineArt: lineArt, videoProcessing: videoProcessing, attachSurface: attachSurface, declaredDuration: declaredDuration, httpHeaders: httpHeaders, decryption: decryption, deinterlaceFieldRate: deinterlaceFieldRate, deinterlaceDecomb: deinterlaceDecomb, inverseTelecine: inverseTelecine, assertDolbyVision: assertDolbyVision, preserveASSMarkup: preserveASSMarkup, skipAttachments: skipAttachments, attachmentsAtOpen: attachmentsAtOpen, attachmentsAtFirstFrame: attachmentsAtFirstFrame, serveIFrames: serveIFrames, bitmapText: bitmapText, dolbyVisionHandling: dolbyVisionHandling, convertsHDR10PlusToDolbyVision: convertsHDR10PlusToDolbyVision, record: record, recordBehind: recordBehind, readinessBudget: readinessBudget, timelineOrigin: timelineOrigin)
        CFRunLoopStop(CFRunLoopGetMain())
    }
    CFRunLoopRun()
    return box.value ?? 1
}

/// #306: the network half of the 1 Hz snapshot, appended to the transport line. Every field is
/// omitted where the snapshot has none, so the software path's numbers can be read off a run instead
/// of inferred from a memprobe half a minute wide. `ahead` is the fetched part the demuxer has not
/// consumed, and `cushion` the decoded video queued past the clock.
///
/// AE#443: `rx` and `origin` are two different links, and the run that made that worth spelling out was
/// a reporter reading a fall in `rx` as an origin socket event. `origin` is the session's pull from the
/// SOURCE, which is the one an origin question is about; `rx` is what the playback consumer pulled over
/// its own link, which on the native path is the loopback server and therefore says nothing about the
/// origin at all. Both are session totals now.
@MainActor
private func networkTelemetryFragment(_ telemetry: LiveTelemetry?) -> String {
    guard let telemetry else { return "" }
    var out = ""
    if let inst = telemetry.instantBitrateMbps { out += String(format: " inst=%.2fMbps", inst) }
    if let avg = telemetry.averageBitrateMbps { out += String(format: " avg=%.2fMbps", avg) }
    if let mbps = telemetry.networkThroughputMbps { out += String(format: " net=%.2fMbps", mbps) }
    if let rx = telemetry.networkTransferredBytes { out += String(format: " rx=%.1fMB", Double(rx) / 1_048_576) }
    out += String(format: " origin=%.1fMB", Double(telemetry.demuxerBytesFetched) / 1_048_576)
    // Shared source bytes: every reader's network MB by label (`pump`, `subs`, ...), with
    // the MB the session source byte store served it after a slash.
    let perReader = SourceReaderByteLedger.shared.snapshot()
    if !perReader.isEmpty { out += " bytes=[" + SourceReaderByteLedger.describe(perReader) + "]" }
    if let ahead = telemetry.readerWindowAheadBytes { out += String(format: " ahead=%.1fMB", Double(ahead) / 1_048_576) }
    if let cushion = telemetry.displayCushionSeconds { out += String(format: " cushion=%.2fs", cushion) }
    if let fwd = telemetry.forwardBufferSeconds { out += String(format: " fwd=%.1fs", fwd) }
    // `--atmos-bed`: active / declared objects, how many of them overhead, the bed, and any height channels.
    if let objects = telemetry.objectAudio {
        out += " obj=\(objects.activeObjects)/\(objects.objects) up=\(objects.elevatedObjects) bed=\(objects.layout.rawValue)"
        if objects.heightChannels > 0 { out += " hch=\(objects.heightChannels)" }
    }
    if let dropped = telemetry.droppedFrameCount { out += " drop=\(dropped)" }
    if let delay = telemetry.accumulatedFrameDelaySeconds { out += String(format: " delay=%.2fs", delay) }
    return out
}

/// AE#510: what reached the screen on the NATIVE path, which had no frame observable at all.
///
/// `--frame-times` reads the software renderer's own reports, so every judder report on the AVPlayer
/// route could only be argued about from `AVPlayerItemTrack.currentVideoFrameRate`, an estimate that
/// is explicitly not a frame count. This attaches an `AVPlayerItemVideoOutput` to the engine's own
/// item and counts DISTINCT presentation times, and it reports the largest gap between two of them,
/// which is the observable that separates "the picture is late" from "only the random access points
/// survive": a 29.97 fps session that presents nothing but its container keys shows a gap of one GOP.
///
/// Attaching an output gives AVPlayer a pixel-buffer consumer it would not otherwise have, so a run
/// with this flag is not byte-for-byte the run without it. It is still the same decode path.
final class PresentedFrameProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var output: AVPlayerItemVideoOutput?
    private weak var attachedItem: AVPlayerItem?
    private var attachedID: ObjectIdentifier?
    private var harvest: DispatchSourceTimer?
    private var total = 0
    private var sinceTick = 0
    private var perTick: [Int] = []
    private var last = Double.nan
    private var largestGap = 0.0
    private var largestGapAt = 0.0
    private var suspended = false

    /// The engine builds the item and can replace it, so attach to whichever one is current.
    @MainActor
    func attachIfNeeded(_ item: AVPlayerItem?) {
        guard let item else { return }
        let id = ObjectIdentifier(item)
        lock.lock()
        let already = attachedID == id
        lock.unlock()
        guard !already else { return }
        let fresh = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        if let output, let attachedItem { attachedItem.remove(output) }
        item.add(fresh)
        lock.lock()
        output = fresh
        attachedItem = item
        attachedID = id
        last = .nan
        lock.unlock()
        startHarvest()
    }

    private func startHarvest() {
        lock.lock()
        defer { lock.unlock() }
        guard harvest == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "aetherctl.presented"))
        // Poll well above the content rate: a missed poll is a frame this probe under-counts.
        timer.schedule(deadline: .now(), repeating: .milliseconds(4))
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.resume()
        harvest = timer
    }

    private func poll() {
        lock.lock()
        let current = output
        lock.unlock()
        guard let current else { return }
        let itemTime = current.itemTime(forHostTime: CACurrentMediaTime())
        guard itemTime.isValid, current.hasNewPixelBuffer(forItemTime: itemTime) else { return }
        var display = CMTime.zero
        guard current.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &display) != nil,
              display.isValid else { return }
        let seconds = display.seconds
        lock.lock()
        defer { lock.unlock() }
        guard last.isNaN || seconds > last else { return }
        if !suspended, !last.isNaN, seconds - last > largestGap {
            largestGap = seconds - last
            largestGapAt = last
        }
        last = seconds
        total += 1
        sinceTick += 1
    }

    /// A seek moves the presentation axis, so neither the jump across it nor anything presented while
    /// it is in flight is a gap in delivery. Suspending has to bracket the call, not follow it: the
    /// landing frame arrives before `seek(to:)` returns, and the first version of this recorded that
    /// jump as the session's largest gap on every run.
    func beginDiscontinuity() {
        lock.lock()
        suspended = true
        last = .nan
        lock.unlock()
    }

    func endDiscontinuity() {
        lock.lock()
        suspended = false
        last = .nan
        lock.unlock()
    }

    func drainTick() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let frames = sinceTick
        sinceTick = 0
        perTick.append(frames)
        return frames
    }

    /// Ticks before the first presented frame are the load, not a stall: they would drag every
    /// summary down and say nothing about the session that ran.
    func summary() -> (total: Int, min: Int, median: Int, max: Int, largestGap: Double, gapAt: Double) {
        lock.lock()
        defer { lock.unlock() }
        let live = Array(perTick.drop(while: { $0 == 0 }))
        let sorted = live.sorted()
        return (total,
                sorted.first ?? 0,
                sorted.isEmpty ? 0 : sorted[sorted.count / 2],
                sorted.last ?? 0,
                largestGap,
                largestGapAt)
    }

    func stop() {
        lock.lock()
        let timer = harvest
        harvest = nil
        lock.unlock()
        timer?.cancel()
    }
}

/// #311: records the software path's per-frame reports, from the decode thread. Also checks the
/// API's own claim while it is at it: these arrive past the reorder buffer, so `ooo` (a report whose
/// presentation time precedes its predecessor within one generation) must stay 0 on real media.
final class FrameTimeProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    private var sinceTick = 0
    private var last: CMTime?
    private var lastInGeneration: CMTime?
    private var generation: UInt64 = 0
    private var generations: Set<UInt64> = []
    private var outOfOrder = 0

    func record(_ frame: SoftwareVideoFrameTime) {
        lock.lock()
        defer { lock.unlock() }
        total += 1
        sinceTick += 1
        generations.insert(frame.generation)
        if frame.generation != generation {
            generation = frame.generation
            lastInGeneration = nil
        }
        if let previous = lastInGeneration, CMTimeCompare(frame.presentation, previous) < 0 {
            outOfOrder += 1
        }
        lastInGeneration = frame.presentation
        last = frame.presentation
    }

    /// Frames since the previous call, and the state at this instant.
    func drainTick() -> (frames: Int, last: CMTime?, generation: UInt64, outOfOrder: Int) {
        lock.lock()
        defer { lock.unlock() }
        let n = sinceTick
        sinceTick = 0
        return (n, last, generation, outOfOrder)
    }

    func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return "frames=\(total) outOfOrder=\(outOfOrder) generations=\(generations.sorted())"
    }
}

/// AE#1319: the table a host builds from the native reports. It keeps the newest epoch only, which is
/// the rule `NativeVideoFrameTime.epoch` documents, so a stretch nobody reported reads as a miss.
final class NativeFrameTimeProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var items: [Double] = []
    private var sinceTick = 0
    private var hits = 0
    private var reads = 0

    func record(_ frame: NativeVideoFrameTime) {
        lock.lock()
        defer { lock.unlock() }
        guard frame.epoch >= epoch else { return }
        if frame.epoch > epoch {
            epoch = frame.epoch
            items.removeAll(keepingCapacity: true)
        }
        items.append(frame.item.seconds)
        sinceTick += 1
    }

    /// Reports since the last call, and whether the table holds the frame on screen at `item`.
    func drainTick(item: Double) -> (frames: Int, hit: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let n = sinceTick
        sinceTick = 0
        let hit = items.contains { $0 <= item + 0.001 && item - $0 < 0.1 }
        reads += 1
        if hit { hits += 1 }
        return (n, hit)
    }

    func summary() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard epoch > 0 else { return nil }
        return "held=\(items.count) clockReadsWithAFrame=\(hits)/\(reads)"
    }
}

/// AE#1383: what the video frame tap delivered in the last second.
@MainActor
private final class FrameTapMonitor {
    private var frames = 0
    private var total = 0
    private var last: VideoTapFrame?
    private var lag = 0.0

    func consume(_ frame: VideoTapFrame, sourceTime: Double) {
        frames += 1
        total += 1
        last = frame
        lag = sourceTime - frame.presentationTime
    }

    func line(state: VideoFrameTapState) -> String {
        defer { frames = 0 }
        guard frames > 0, let last else { return "  FRAMETAP n=0 total=\(total) state=\(state)" }
        var sum = [0, 0, 0]
        for index in 0..<(last.width * last.height) {
            for channel in 0..<3 { sum[channel] += Int(last.rgba[index * 4 + channel]) }
        }
        let mean = sum.map { String($0 / (last.width * last.height)) }.joined(separator: "/")
        return "  FRAMETAP n=\(frames) total=\(total) \(last.width)x\(last.height) rgb=\(mean) "
            + String(format: "pts=%.3f lag=%.3f", last.presentationTime, lag) + " state=\(state)"
    }
}

/// Decoded-PCM continuity monitor fed by the engine audio tap (#95 infrastructure).
/// Tracks per-buffer source-PTS abutment (gap = next.start - prev.end) and the running
/// end-of-enqueued-audio position, so the telemetry loop can print the audio lead
/// (decoded-ahead-of-clock). A chopping report shows up as AGAP lines (decode-side holes)
/// or as the lead collapsing to ~0 (feeder starvation); a clean run shows neither.
@MainActor
private final class AudioContinuityMonitor {
    private(set) var bufferCount = 0
    private(set) var gapCount = 0
    private(set) var discontinuityCount = 0
    private(set) var maxGapMs = 0.0
    private(set) var lastEndPTS: Double?
    private var totalFrames = 0

    func consume(_ buf: AudioTapBuffer) {
        let start = buf.sourceTime
        let frames = Int(buf.buffer.frameLength)
        if let prevEnd = lastEndPTS {
            let gapMs = (start - prevEnd) * 1000
            if buf.discontinuity { discontinuityCount += 1 }
            if abs(gapMs) > 2.0 {
                gapCount += 1
                maxGapMs = max(maxGapMs, abs(gapMs))
                print(String(format: "  AGAP #%d at src=%.3f gap=%+.1fms frames=%d%@",
                             gapCount, start, gapMs, frames, buf.discontinuity ? " (disc)" : ""))
            }
        }
        lastEndPTS = start + Double(frames) / buf.buffer.format.sampleRate
        bufferCount += 1
        totalFrames += frames
    }

    var summary: String {
        String(format: "buffers=%d frames=%d gaps>2ms=%d maxGap=%.1fms discFlags=%d",
               bufferCount, totalFrames, gapCount, maxGapMs, discontinuityCount)
    }
}

/// A viewer's second scrub: seek far, and one second later, while that seek is still loading, seek
/// somewhere else. Reports how long the second seek took from its own call to its landing, which is
/// the number a viewer feels. On an origin that holds every new range for a few seconds, the second
/// seek used to wait out the first one's download (its parked read held the demuxer), then pay its
/// own. `inWindow` is the precondition, as in `seekIntentDrill`.
@MainActor
private func rescrubDrill(engine: AetherEngine, targets: [Double]) async -> String {
    // `--seek-pattern A,B` names the two targets; a source whose duration is not known yet needs it.
    let targetA = targets.count >= 2 ? targets[0] : engine.duration * 0.3
    let targetB = targets.count >= 2 ? targets[1] : engine.duration * 0.6
    guard targetA > 0, targetB > 0 else { return "INCONCLUSIVE: no duration; pass --seek-pattern A,B" }
    print(String(format: "  RESCRUB seek(to: %.2f), then seek(to: %.2f) after 1 s", targetA, targetB))
    let first = Task { @MainActor in await engine.seek(to: targetA) }
    try? await Task.sleep(nanoseconds: 1_000_000_000)
    let inWindow = engine.isSeeking
    let began = DispatchTime.now()
    await engine.seek(to: targetB)
    let ms = Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1e6
    _ = await first.value
    // What the viewer waits for: the picture moving again at the new spot, which on the software route
    // comes after `seek(to:)` returns (the reposition lands before the first bytes arrive).
    var playingMs: Double?
    for _ in 0..<600 {
        if engine.currentTime >= targetB + 0.5 {
            playingMs = Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1e6
            break
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    let clock = engine.currentTime
    print(String(format: "  RESCRUB inWindow=%@ second seek landed in %.0fms, playing again after %@, clock=%.2f (target %.2f)",
                 inWindow ? "yes" : "NO", ms, playingMs.map { String(format: "%.0fms", $0) } ?? "never (30 s)",
                 clock, targetB))
    guard let playingMs, abs(clock - targetB) < 40 else {
        return String(format: "FAIL: never played on from the second target %.2f (clock %.2f)", targetB, clock)
    }
    return String(format: "PASS: playing again at the second target %.0fms after it was asked for%@",
                  playingMs, inWindow ? "" : " (the first seek had already landed)")
}

/// #292 drill: issue a seek and make a transport call while its reposition is still in flight, then
/// report what the landing did with that intent.
///
/// The software and audio hosts park their loops for the duration of a seek by clearing `isPlaying`,
/// and since #254 the reposition that follows is awaited off the main actor, so a transport call
/// (another seek, `pause()`, `play()`) can land inside that window. `seektest` cannot reach any of
/// this: it awaits every seek, so its bursts are strictly serial.
///
/// `inWindow` is the precondition. Without it the call arrived after the landing and the run proves
/// nothing, so it reports INCONCLUSIVE rather than a green PASS.
///
/// Every drill opens by healing the session with the report's own manual workaround (pause + play)
/// and then settling into `startPlaying`, so a defect one drill provokes cannot be inherited by the
/// next: before the fix each of these leaves the session wedged, and drills run back to back on a
/// wedged session are unattributable.
@MainActor
private func seekIntentDrill(
    engine: AetherEngine,
    label: String,
    target: Double,
    startPlaying: Bool,
    expectPlaying: Bool,
    extraPrecondition: @MainActor () -> Bool = { true },
    duringReposition: @MainActor @escaping () async -> Void
) async -> String {
    engine.pause()
    engine.play()
    let healClock = engine.currentTime
    try? await Task.sleep(nanoseconds: 1_500_000_000)
    let healAdvance = engine.currentTime - healClock
    if healAdvance < 0.5 {
        return String(format: "INCONCLUSIVE %@: session did not play at drill start (%+.2fs in 1.5s)",
                      label, healAdvance)
    }
    if !startPlaying {
        engine.pause()
        try? await Task.sleep(nanoseconds: 500_000_000)
    }
    print(String(format: "  #292 DRILL %@: from %@, seek(to: %.2f), transport call mid-reposition",
                 label, startPlaying ? "playing" : "paused", target))
    let seekTask = Task { @MainActor in await engine.seek(to: target) }
    await Task.yield()                                   // let the seek reach its off-main await
    try? await Task.sleep(nanoseconds: 2_000_000)
    let inWindow = engine.isSeeking
    await duringReposition()
    _ = await seekTask.value
    let stateAtLanding = engine.state
    let clockAtLanding = engine.currentTime
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    let advanced = engine.currentTime - clockAtLanding
    let playing = advanced >= 1.0
    print(String(format: "    inWindow=%@ landed state=%@ clock=%.2f -> %.2f (%+.2fs in 3s)",
                 inWindow ? "yes" : "NO", String(describing: stateAtLanding),
                 clockAtLanding, engine.currentTime, advanced))
    guard inWindow, extraPrecondition() else {
        return "INCONCLUSIVE \(label): the transport call did not land inside the reposition window"
    }
    guard playing == expectPlaying else {
        return String(format: "FAIL %@: expected the landing to be %@, clock advanced %+.2fs",
                      label, expectPlaying ? "playing" : "paused", advanced)
    }
    guard (stateAtLanding == .playing) == expectPlaying else {
        return "FAIL \(label): engine reported \(stateAtLanding) over a host that landed "
            + (playing ? "playing" : "paused")
    }
    return "PASS \(label)"
}

@MainActor
private func playSmokeTest(url: URL, seconds: Double, live: Bool, forceSoftware: Bool = false, softwareEscalation: Bool = true, nativeHLS: Bool = false, liveIngest: Bool = false, fastZap: Bool = false, liveStartImmediately: Bool = true, liveRebufferResume: Double? = nil, liveCushion: Double? = nil, liveJoinAtStart: Bool = false, dvrWindow: Double?, subsPick: String?, hostCalls: [String], audioStats: Bool, frameTap: Bool = false, liveReopenParameter: String? = nil, seekEvery: Double? = nil, seekPattern: [Double] = [], seekCount: Int? = nil, seekAfter: Int? = nil, startPosition: Double? = nil, frameTimes: Bool = false, presentTimes: Bool = false, servedURL: Bool = false, pictureProbe: Bool = false, pictureOrigin: Double = 0, nativeVideoFrameDiagnostics: Bool = false, nativeVideoFrameRecovery: Bool = false, sidecars: [ExternalSubtitleTrack] = [], audioSwitch: AudioSwitchRequest? = nil, teletextPage: Int? = nil, closedCaptions: EmbeddedClosedCaptionPreference? = nil, teletextSwitch: TeletextPageSwitchRequest? = nil, subtitleReach: SubtitleReachRequest? = nil, audioDelayMs: Int = 0, audioDelaySwitches: [AudioDelaySwitchRequest] = [], audioShaping: AudioShaping = AudioShaping(), audioShapingSwitches: [AudioShapingSwitchRequest] = [], pausedMount: Bool = false, optionCorrection: LoadOptionCorrectionRequest? = nil, sequentialOrigin: Bool = false, maxConcurrentRequests: Int? = nil, heldConnection: Bool = false, progressiveSegments: Bool = true, objectAudioRendering: ObjectAudioRendering = .off, rendersDTSX: Bool = true, preferDualLayerDolbyVision: Bool = false, dualLayerRoute: DualLayerRoute = .softwareHost, upscalesLowResolutionVideo: Bool = false, upscaleScaler: UpscaleScaler = .automatic, upscalesFullHDVideo: Bool = false, ewaLanczos: EWALanczosSettings? = nil, lineArt: LineArtSettings = LineArtSettings(), videoProcessing: VideoProcessingOptions? = nil, attachSurface: Bool = false, declaredDuration: Double? = nil, httpHeaders: [String: String] = [:], decryption: ClearKeyDecryption? = nil, deinterlaceFieldRate: DeinterlaceFieldRate = .field, deinterlaceDecomb: Bool = false, inverseTelecine: InverseTelecineMode = .auto, assertDolbyVision: Bool = false, preserveASSMarkup: Bool = false, skipAttachments: Bool = false, attachmentsAtOpen: Bool = false, attachmentsAtFirstFrame: Bool = false, serveIFrames: Bool = false, bitmapText: Bool = false, dolbyVisionHandling: DolbyVisionHandling = .automatic, convertsHDR10PlusToDolbyVision: Bool = false, record: URL? = nil, recordBehind: Double? = nil, readinessBudget: Double? = nil, timelineOrigin: Double? = nil) async -> Int32 {
    let engine = AetherEngine()
    if let name = liveReopenParameter {
        engine.liveReopenURL = { url in liveReopenURL(url, freshening: name) }
    }
    // AE#929: the host's declared subtitle offset reach, which sizes the retained bitmap windows.
    // AE#1031: per direction when asked.
    if let subtitleReach, subtitleReach.isSet {
        subtitleReach.apply(to: engine)
        print("  SUBTITLE offset reach later=\(engine.maximumSubtitleDelaySeconds)s earlier=\(engine.maximumSubtitleAdvanceSeconds)s")
    }

    var cancellables = Set<AnyCancellable>()
    var seenCueEnds: [Int: Double] = [:]
    var cueCount = 0
    // #362 round 2: CUE and TRIM report arrivals and end changes, and a cue that LEAVES the window
    // was reported by neither, so a wrong end that was later replaced read exactly like one the
    // host still carries. `DROP` and the closing `WINDOW` dump are what make a claim about what the
    // host holds measurable, which is the shape every report of this kind arrives in.
    var presentCueIDs: Set<Int> = []
    var readCueIDs: Set<Int> = []
    var lastCues: [SubtitleCue] = []
    engine.timelineGapSeek.sink { target in
        print(String(format: "  TIMELINEGAP target=%.2f", target))
    }.store(in: &cancellables)
    engine.$subtitleCues.sink { cues in
        let ids = Set(cues.map(\.id))
        for gone in presentCueIDs.subtracting(ids).sorted() {
            print(String(format: "  DROP #%d", gone))
        }
        presentCueIDs = ids
        // The LAST NON-EMPTY window, not the last one: teardown publishes an empty array, so a
        // closing dump of `cues` reports nothing carried and hides the whole session.
        if !cues.isEmpty { lastCues = cues }
        for cue in cues {
            // AE#1114: the reading arrives as a republish of a cue already seen, so it gets its own line.
            if let read = cue.recognizedText, !readCueIDs.contains(cue.id) {
                readCueIDs.insert(cue.id)
                let lines = read.lines.map { String(format: "'%@' %.2f", $0.text, $0.confidence) }
                print(String(format: "  TEXT #%d %@ level=%@ language=%@ at=%.2f", cue.id,
                             lines.isEmpty ? "(nothing readable)" : lines.joined(separator: " | "),
                             "\(read.level)", read.language ?? "unpinned", engine.currentTime))
            }
            if let prevEnd = seenCueEnds[cue.id] {
                if prevEnd != cue.endTime {
                    seenCueEnds[cue.id] = cue.endTime
                    print(String(format: "  TRIM #%d -> end=%.2f", cue.id, cue.endTime))
                }
                continue
            }
            seenCueEnds[cue.id] = cue.endTime
            cueCount += 1
            let body: String
            switch cue.body {
            case .text(let text): body = "'\(text.replacingOccurrences(of: "\n", with: " | "))'"
            case .richText(let runs):
                let flat = runs.map(\.text).joined().replacingOccurrences(of: "\n", with: " | ")
                let colours = runs.filter { $0.color != nil }.count
                body = "'\(flat)' [\(colours) colour run(s)]"
            case .image: body = "[bitmap]"
            }
            // AE#1021: the clock at arrival, so how far ahead of the playhead a cue lands is readable.
            print(String(format: "  CUE #%d %.2f-%.2f %@ at=%.2f", cue.id, cue.startTime, cue.endTime, body,
                         engine.currentTime))
        }
    }.store(in: &cancellables)

    // AE#1022: CUE says a cue ARRIVED, which is not what a viewer sees. A cue kept across a seek
    // never arrives again, and one that arrives after its own end is never seen at all. ONSCREEN
    // samples what a host overlay draws (the cues covering the playhead) four times a second and
    // prints each change, which is the observable a landing report is measured in.
    var lastOnScreen: [Double]? = nil
    Timer.publish(every: 0.25, on: .main, in: .common).autoconnect().sink { _ in
        let playhead = engine.sourceTime
        let covering = engine.subtitleCues
            .filter { $0.startTime <= playhead && $0.endTime > playhead }
            .map(\.startTime).sorted()
        guard covering != lastOnScreen else { return }
        lastOnScreen = covering
        let starts = covering.isEmpty ? "-" : covering.map { String(format: "%.2f", $0) }.joined(separator: ",")
        print(String(format: "  ONSCREEN %@ at=%.2f", starts, playhead))
    }.store(in: &cancellables)

    // #315: the cover-lift edge, stamped from the load call. Both transitions are printed: the
    // false is the load un-latching it, the true is the running path reporting a first frame ready
    // for display. Nothing here binds a render surface, so a true means the pipeline is ready, not
    // that anything is on screen (that distinction is the property's own documentation).
    let loadStart = DispatchTime.now()
    engine.$hasFirstFrameReadyForDisplay
        .dropFirst()
        .sink { ready in
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - loadStart.uptimeNanoseconds) / 1e9
            print(String(format: "  FIRSTFRAME hasFirstFrameReadyForDisplay=%@ t+%.2fs",
                         ready ? "true" : "false", elapsed))
        }
        .store(in: &cancellables)
    // AE#1129: when the fonts land, on the same clock. Empty publications are the load's reset.
    engine.$fontAttachments
        .filter { !$0.isEmpty }
        .sink { fonts in
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - loadStart.uptimeNanoseconds) / 1e9
            let bytes = fonts.reduce(0) { $0 + $1.data.count }
            print(String(format: "  FONTS count=%d bytes=%d t+%.2fs", fonts.count, bytes, elapsed))
        }
        .store(in: &cancellables)
    // AE#1226: where the read stands, also for a file without fonts, where no FONTS line comes.
    engine.$attachmentReadState
        .removeDuplicates()
        .dropFirst()
        .sink { readState in
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - loadStart.uptimeNanoseconds) / 1e9
            print(String(format: "  ATTACHMENTS %@ t+%.2fs", String(describing: readState), elapsed))
        }
        .store(in: &cancellables)

    // AE#440: the 1 Hz tick samples `phase`, which is too coarse to tell a start signal from the
    // moment the rate actually rolls. Every edge, stamped from the same load clock as FIRSTFRAME,
    // so the two can be read against each other and against the host's timeControlStatus lines.
    engine.$playbackPhase
        .removeDuplicates()
        .dropFirst()
        .sink { phase in
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - loadStart.uptimeNanoseconds) / 1e9
            print(String(format: "  PHASE %@ t+%.2fs", String(describing: phase), elapsed))
        }
        .store(in: &cancellables)

    // AE#1168: how far each rebuffer is from resuming, as a host would draw it.
    engine.$rebufferProgress
        .removeDuplicates()
        .dropFirst()
        .sink { reading in
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - loadStart.uptimeNanoseconds) / 1e9
            func fmt(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "-" }
            guard let reading else { print(String(format: "  REBUFFER end t+%.2fs", elapsed)); return }
            print(String(format: "  REBUFFER buffered=%@ target=%@ fraction=%@ t+%.2fs",
                         fmt(reading.bufferedSeconds), fmt(reading.targetSeconds), fmt(reading.fraction), elapsed))
        }
        .store(in: &cancellables)

    // AE#658: what the engine's own decoder produced; silent on the native path, where AVPlayer decodes.
    engine.$decodedVideoFormat
        .compactMap { $0 }
        .removeDuplicates()
        .sink { d in
            print("  DECODED \(d.frame.pixelFormat ?? "?") depth=\(d.frame.bitDepth.map(String.init) ?? "?") "
                  + "primaries=\(d.frame.colorPrimaries ?? "-") transfer=\(d.frame.transfer ?? "-") "
                  + "matrix=\(d.frame.matrix ?? "-") range=\(d.frame.range ?? "-") -> \(d.pixelBufferLabel)")
        }
        .store(in: &cancellables)

    // #846: the upscale stage's own status, published on its first frame and again if it switches off.
    engine.$activeUpscale
        .compactMap { $0 }
        .removeDuplicates()
        .sink { u in
            print("  UPSCALE \(Int(u.sourceSize.width))x\(Int(u.sourceSize.height)) -> "
                  + "\(Int(u.targetSize.width))x\(Int(u.targetSize.height)) "
                  + "ml=\(u.mlScale.map { String(format: "%g", $0) } ?? "-") scaler=\(u.scaler)"
                  + (u.ewaLanczos.map { " ewa=\($0.filter.libplaceboName)" } ?? "")
                  + (u.lineArt.map { " lineArt=\($0.mode.rawValue),\($0.size)" } ?? "")
                  + (u.degraded ? " degraded" : "")
                  + (u.disabledReason.map { " disabled: \($0)" } ?? ""))
        }
        .store(in: &cancellables)

    // #957: the picture processing's own status, published on its first frame and again if it switches off.
    engine.$activeVideoProcessing
        .compactMap { $0 }
        .removeDuplicates()
        .sink { p in
            print("  PROCESSING " + p.stages.map(\.rawValue).joined(separator: "+")
                  + String(format: " %g nit (%@) -> %g nit", p.sourcePeakNits, p.sourcePeak.rawValue, p.targetPeakNits)
                  + (p.disabledReason.map { " disabled: \($0)" } ?? ""))
        }
        .store(in: &cancellables)

    var options = LoadOptions(
        suppressDisplayCriteria: true,
        httpHeaders: httpHeaders,
        decryption: decryption,
        // AE#493: the Dolby Vision claim a macOS host has to make itself, because there is no per-mode
        // capability API to read there. Without the flag a Mac run cannot exercise the DV route at all,
        // which is how the reporter ended up A/B-ing a local patch instead of a session option.
        // The base layer of a Dolby Vision source, the Dolby Vision left out of the container: the
        // harness for a record the bitstream contradicts.
        dolbyVisionHandling: dolbyVisionHandling,
        preferDualLayerDolbyVision: preferDualLayerDolbyVision,
        dualLayerRoute: dualLayerRoute,
        upscalesLowResolutionVideo: upscalesLowResolutionVideo,
        upscaleScaler: upscaleScaler, upscalesFullHDVideo: upscalesFullHDVideo,
        ewaLanczos: ewaLanczos, lineArt: lineArt,
        videoProcessing: videoProcessing,
        convertsHDR10PlusToDolbyVision: convertsHDR10PlusToDolbyVision,
        panelPresentsDolbyVision: assertDolbyVision,
        objectAudioRendering: objectAudioRendering,
        rendersDTSXObjectAudio: rendersDTSX,
        isLive: live,
        dvrWindowSeconds: dvrWindow,
        liveJoinProfile: fastZap ? .fastZap : .standard,
        liveEdgeCushionSeconds: liveCushion,
        // AE#1257: room for the rewind plus slack, so the start point is still in the ring.
        recordingLookbackSeconds: recordBehind.map { max(60, 2 * $0) } ?? 0,
        liveJoinStartsImmediately: liveStartImmediately,
        liveRebufferResumeSeconds: liveRebufferResume,
        liveJoinsAtPlaylistStart: liveJoinAtStart,                // AE#1090
        nativeRemoteHLS: nativeHLS || timelineOrigin != nil,
        nativeRemoteHLSReadinessBudgetSeconds: readinessBudget,   // AE#1123
        timelineOrigin: timelineOrigin,
        // Sodalite#156: the native WebVTT renditions, i.e. the path a host uses whenever the picture
        // leaves its own layer (PiP, AirPlay, a wired display). `serve --native-subs` could stand the
        // renditions UP and `live --force-master` could route a channel behind them, but no VOD
        // session here had ever loaded with them, so the half that matters, AVPlayer actually holding
        // a legible selection and the engine feeding it, had no harness at all. AE#359 was found the
        // day live got one; this is the same gap on the other side.
        // AE#587: the flag a host sets to drive its own ASS renderer, and the only way to see from
        // here which codecs it reaches. The cue log prints the body, so an ASS track shows the
        // nine-field event line and every other text codec shows extracted text, in one run.
        preserveASSMarkup: preserveASSMarkup,
        prepareNativeSubtitles: hostCalls.contains("nativesubs"),
        recognizesBitmapSubtitleText: bitmapText,   // AE#1114
        // AE#682: the I-frame rendition, and with it the ladder prefetching into it.
        serveIFramePlaylist: serveIFrames,
        sequentialOrigin: sequentialOrigin,
        maxConcurrentSourceRequests: maxConcurrentRequests,
        heldSourceConnection: heldConnection,
        declaredDurationSeconds: declaredDuration,
        skipsContainerAttachments: skipAttachments,
        readsContainerAttachmentsAtOpen: attachmentsAtOpen,
        readsContainerAttachmentsAtFirstFrame: attachmentsAtFirstFrame,
        externalSubtitles: sidecars,
        progressiveSegmentDelivery: progressiveSegments,
        // AE#464 round 2: the reporter's mount. A host that drives transport itself loads with
        // autoplay off and calls play() next to its own load; a rebuild the ENGINE raises has no
        // such caller, which is what made a mid-play nudge settle paused and stay there.
        autoplay: !pausedMount,
        teletextPage: teletextPage,
        embeddedClosedCaptionPreference: closedCaptions ?? .engineDefault,
        audioDelaySeconds: Double(audioDelayMs) / 1000.0,   // AE#464
        audioShaping: audioShaping,                          // AE#923
        // AE#492: the field-rate lever was reachable from no harness at all, so the one A/B that
        // separates "the deinterlaced path loses frames" from "it emits 2.5x as many of them" could
        // only be asked of a reporter. send_frame halves the output rate and changes nothing else.
        deinterlaceFieldRate: deinterlaceFieldRate,
        deinterlaceDecomb: deinterlaceDecomb,                // AE#1230
        inverseTelecine: inverseTelecine,                    // #853
        preferredDecodePath: forceSoftware ? .software : .automatic,
        escalatesToSoftwarePath: softwareEscalation,
        nativeVideoFrameDiagnostics: nativeVideoFrameDiagnostics,
        nativeVideoFrameRecovery: nativeVideoFrameRecovery
    )
    if let segments = PlayCacheOverrides.forwardBufferSegments { options.forwardBufferSegments = segments }
    if let budget = PlayCacheOverrides.sessionCacheByteBudget { options.sessionCacheByteBudget = budget }
    PlayStartOverrides.apply(to: &options)
    // AE#1095: `stopreopen` keeps the stopped session's segments; `stopreopen:off` is the control arm.
    let stopReopen = hostCalls.first(where: { $0.hasPrefix("stopreopen") }).map { call -> (tick: Double, retains: Bool) in
        let spec = call.dropFirst("stopreopen".count)
        let retains = !spec.hasSuffix(":off")
        let tick = spec.split(separator: ":").first.flatMap { $0.hasPrefix("@") ? Double($0.dropFirst()) : nil } ?? 20
        return (tick, retains)
    }
    if let stopReopen { options.retainsSessionCacheAfterStop = stopReopen.retains }
    // AE#629: the rescue a host used to see only as a route change.
    let escalationSub = engine.softwarePathEscalations.sink { event in
        let failure = event.absorbedFailure
        print(String(format: "ESCALATION at %.2fs duringStartup=%@ absorbed=%@/%@ %@",
                     event.positionSeconds, String(event.duringStartup),
                     failure.underlyingDomain ?? "-", failure.underlyingCode.map(String.init) ?? "-",
                     failure.kind.rawValue))
    }
    defer { escalationSub.cancel() }
    // `retune`: what a live host does with `liveSourceReset` (docs/api.md, the retune request). It
    // backs off, asks for the in-engine recovery, and loads the channel again when that says no.
    // One retune in flight, and 20 s between two of them, the spacing of the reference host
    // (Examples/LiveHost).
    let retuneOptions = options
    let retuneInFlight = UncheckedBox(false)
    let retunePending = UncheckedBox(false)
    let retuneLastAt = UncheckedBox<Date?>(nil)
    // Set once --audio-stats has its monitor: the tap is bound to the session it was installed on.
    let retuneReinstallsAudioTap = UncheckedBox<(() -> Void)?>(nil)
    let retuneSub = hostCalls.contains("retune") ? engine.liveSourceReset.sink { [weak engine] in
        Task { @MainActor in
            guard let engine else { return }
            print("  HOSTCALL retune: liveSourceReset")
            guard !retuneInFlight.value else {
                retunePending.value = true
                return
            }
            retuneInFlight.value = true
            defer { retuneInFlight.value = false }
            repeat {
                retunePending.value = false
                let sinceLast = retuneLastAt.value.map { Date().timeIntervalSince($0) } ?? .infinity
                let wait = max(0.5, 20 - sinceLast)
                if wait > 0.5 { print("  HOSTCALL retune: spacing, answering in \(String(format: "%.0f", wait)) s") }
                do { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) } catch { return }
                retuneLastAt.value = Date()
                if engine.retryLiveSourceRecovery() {
                    print("  HOSTCALL retune: the engine took the retry")
                    continue
                }
                print("  HOSTCALL retune: loading the channel again")
                do {
                    _ = try await engine.load(url: url, options: retuneOptions)
                    engine.play()
                    retuneReinstallsAudioTap.value?()
                } catch {
                    print("  HOSTCALL retune: load failed: \(error.localizedDescription)")
                }
            } while retunePending.value
        }
    } : nil
    defer { retuneSub?.cancel() }
    // `reloadnext`: every published state, because what a host reacts to at an episode seam is a
    // transition that lasts a millisecond and never shows up in the once-a-second status line.
    let stateTraceStart = Date()
    let stateTrace = hostCalls.contains("reloadnext") ? engine.$state.sink { state in
        print(String(format: "  STATE %@ t=%.3f", String(describing: state),
                     Date().timeIntervalSince(stateTraceStart)))
    } : nil
    defer { stateTrace?.cancel() }
    // #311: installed BEFORE the load on purpose. The engine holds it and arms the host it builds,
    // which is the documented usage and the part a host would otherwise have to re-do per load.
    let frameProbe = frameTimes ? FrameTimeProbe() : nil
    let presentProbe = presentTimes ? PresentedFrameProbe() : nil
    var servedURLItem: ObjectIdentifier?
    let picture = pictureProbe ? PictureProbe(sourceOrigin: pictureOrigin) : nil
    if let frameProbe {
        engine.setSoftwareVideoFrameTimeObserver { [weak frameProbe] frame in
            frameProbe?.record(frame)
        }
    }
    let nativeFrameProbe = frameTimes ? NativeFrameTimeProbe() : nil
    if let nativeFrameProbe {
        engine.setNativeVideoFrameTimeObserver { [weak nativeFrameProbe] frame in
            nativeFrameProbe?.record(frame)
        }
    }

    #if canImport(AppKit)
    var surfaceWindow: NSWindow?
    var surfaceView: AetherPlayerView?
    if attachSurface {
        _ = NSApplication.shared
        let pv = AetherPlayerView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "AetherEngine Dolby Vision FEL Playback"
        win.contentView = pv
        // `--cycle-el` posts the current mode here; shown as a large label over the picture and in the title.
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 44, weight: .heavy)
        label.textColor = .white
        label.drawsBackground = true
        label.backgroundColor = NSColor.black.withAlphaComponent(0.7)
        label.isHidden = true
        label.frame = NSRect(x: 24, y: 24, width: 640, height: 64)
        label.autoresizingMask = [.maxXMargin, .maxYMargin]
        pv.addSubview(label)
        NotificationCenter.default.addObserver(forName: Notification.Name("aetherctl.elmode"), object: nil, queue: .main) { note in
            let text = (note.object as? String) ?? ""
            MainActor.assumeIsolated {
                label.stringValue = " " + text + " "
                label.isHidden = false
                win.title = "AetherEngine: " + text
            }
        }
        win.orderFront(nil)
        engine.bind(view: pv)
        surfaceView = pv
        surfaceWindow = win
        print("  SURFACE attached: 1280x720 window active for display layer")
    }
    #endif

    // The first text recognition after macOS dropped Vision's compiled model takes about a minute
    // (52.99 s measured, 0.05 s right after, in a new process too). An OCR drill that starts cold
    // reads its +2/+4 tick readouts long before the pre-fill can finish and reports an empty
    // rendition that is only the compile (AE#1052).
    if hostCalls.contains(where: { $0.hasPrefix("nativerender") }) { warmUpTextRecognition() }

    do {
        let probe: SourceProbe?
        if liveIngest {
            // The shape a host uses for a live channel it ingests itself (Sodalite's direct path):
            // HLSLiveIngestReader over the upstream playlist, handed in as a custom source. Without
            // this the CLI cannot reach the ingest at all, since `--live` sends an m3u8 to the raw
            // live path by design and `hlslive` only serves local .ts files.
            probe = try await engine.load(source: .custom(HLSLiveIngestReader(playlistURL: url,
                                                                              httpHeaders: httpHeaders),
                                                          formatHint: "mpegts"),
                                          options: options)
        } else {
            probe = try await engine.load(url: url, startPosition: startPosition, options: options)
        }
        // Mirror AetherPlayer's Open URL flow: a probe-flagged live source is reloaded
        // back-to-back on the live path (same engine instance, stopInternal in between).
        if hostCalls.contains("reloadlive"), let probe, probe.isLive, !engine.isLive {
            print("  HOSTCALL reload as live (probe.isLive)")
            var liveOptions = options
            liveOptions.isLive = true
            liveOptions.dvrWindowSeconds = 1800
            try await engine.load(url: url, options: liveOptions)
        }
        // The host's episode seam: the next load on the same engine while the first is still playing,
        // with no stop() in between, so the native host is reused.
        if hostCalls.contains("reloadnext") {
            try await Task.sleep(for: .seconds(4))
            print("  HOSTCALL reload in place")
            _ = try await engine.load(url: url, startPosition: startPosition, options: options)
        }
        // AE#1095: the viewer who leaves to the detail page and presses Resume. The telemetry below
        // then describes the reopened session.
        if let stopReopen {
            try await Task.sleep(for: .seconds(stopReopen.tick))
            let position = engine.currentTime
            engine.stop()
            if stopReopen.retains {
                // The park runs in the stop's detached cleanup.
                for _ in 0..<50 where AetherEngine.retainedSessionCacheBytes == 0 {
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            print(String(format: "  HOSTCALL stopreopen: stopped at %.2fs, retained %d MiB",
                         position, AetherEngine.retainedSessionCacheBytes / (1 << 20)))
            try await Task.sleep(for: .seconds(2))
            let reopenStart = Date()
            _ = try await engine.load(url: url, startPosition: position, options: options)
            print(String(format: "  HOSTCALL stopreopen: reopened at %.2fs, load returned after %.0f ms",
                         position, Date().timeIntervalSince(reopenStart) * 1000))
            // The number a viewer feels: from the reopen to a clock that moves.
            for _ in 0..<600 where engine.currentTime < position + 0.2 {
                try await Task.sleep(for: .milliseconds(25))
            }
            print(String(format: "  HOSTCALL stopreopen: clock moving after %.0f ms (cur=%.2fs)",
                         Date().timeIntervalSince(reopenStart) * 1000, engine.currentTime))
        }
    } catch {
        print("LOAD FAILED: \(error)")
        return 1
    }
    if !sidecars.isEmpty {
        // #316: what the declaration actually became. On the bypass an id in the external range means
        // the track survived the branch at all; whether it is ALSO a rendition is in the engine's own
        // "serving N external subtitle rendition(s)" line above.
        print("  SIDECARS declared=\(sidecars.count) -> tracks: "
              + engine.subtitleTracks.map { "#\($0.id) \($0.name)(\($0.language ?? "?"))" }
                .joined(separator: ", "))
    }
    // The source identity a host stats panel reads, in one line. Printed from the session (not from a
    // separate probe) because that is the state the panel binds to, and the two can disagree: the
    // remote-HLS bypass runs no probe and fills these from the item's sample type instead.
    print("  SOURCE codec=\(engine.sourceVideoCodecName ?? "nil") "
          + "container=\(engine.sourceContainerFormat ?? "nil") "
          + "\(engine.sourceVideoWidth)x\(engine.sourceVideoHeight) "
          + "fps=\(engine.sourceVideoFrameRate.map { String(format: "%.3f", $0) } ?? "nil") "
          + "bitrate=\(engine.sourceVideoBitrate) "
          + "fmt=\(engine.sourceVideoFormat)"
          + (engine.sourceDVProfile.map { " dvProfile=\($0)" } ?? "")
          + (engine.dolbyVisionConversion.map { " dvConversion=\($0)" } ?? "")
          + (engine.dolbyVisionFoldState.map { " dvFold=\($0)" } ?? ""))

    // AE#560: record the live source to a file, from the connection this session already holds.
    // A requested recording that produces nothing is a machine-checkable failure (exit 3), not a
    // silent pass, which is the whole reason the flag exists.
    var recordingRefused = false
    if let record {
        do {
            if let behind = recordBehind {
                // AE#1257: play long enough to have something behind the edge, then record from
                // `behind` seconds back, the way a viewer who rewound and pressed Record would.
                try? await Task.sleep(for: .seconds(behind + 5))
                let from = engine.currentTime - behind
                try await engine.startRecording(to: record, from: from)
                print(String(format: "  RECORD started from=%.3f (currentTime %.3f) -> ", from, engine.currentTime)
                      + record.path)
            } else {
                try await engine.startRecording(to: record)
                print("  RECORD started -> \(record.path)")
            }
        } catch {
            print("  RECORD refused: \(error)")
            recordingRefused = true
        }
    }

    // Mimic host-app post-load calls (AetherPlayer openInternal order) to reproduce
    // host-triggered transport races the bare harness would miss.
    var frameExtractor: FrameExtractor?
    for call in hostCalls {
        switch call {
        case "play":
            print("  HOSTCALL play()")
            engine.play()
        case "extractor":
            frameExtractor = engine.makeFrameExtractor()
            print("  HOSTCALL makeFrameExtractor() -> \(frameExtractor == nil ? "nil" : "instance")")
        case "setrate":
            print("  HOSTCALL setRate(1.0)")
            engine.setRate(1.0)
        case "ratehold":
            // #436: the speed a host set has to survive the transport's own resume. Set here, paused
            // at tick 3 and resumed at tick 5 in the telemetry loop; the verdict reads the rate back
            // off the transport itself, not off anything the engine remembers.
            print("  HOSTCALL setRate(\(Issue436RateHold.rate)) (held across a pause/resume)")
            engine.setRate(Issue436RateHold.rate)
        case "pausestart":
            // Sodalite#104 round 4: a host that pauses the instant load returns, before any frame
            // exists (the foreground retune's hold-paused policy). Resumed at tick 8.
            print("  HOSTCALL pause() right after load")
            engine.pause()
        case "retune":
            break  // subscribed before the load
        case "reloadlive", "reloadnext", "seekback", "overlapseek", "rescrub", "pauseseek", "pausehold", "still", "stallclock", "pausereload", "playreload", "extplayreload":
            break  // reloadlive and reloadnext handled at load time, the rest in the telemetry loop
        case "nativesubs":
            break  // Sodalite#156, read at load time into LoadOptions.prepareNativeSubtitles
        case "subsatload":
            break  // read at load time, picks the --subs track before the first tick
        case let call where call.hasPrefix("seekfar") || call.hasPrefix("subsoff")
            || call.hasPrefix("subson") || call.hasPrefix("nativerender") || call.hasPrefix("lanreload")
            || call.hasPrefix("stopreopen"):
            break  // #433 / Sodalite#156, all in the telemetry loop; `@N` picks the tick
        default:
            print("  HOSTCALL unknown '\(call)' (use play,extractor,setrate,ratehold,pausestart,retune,reloadlive,reloadnext,seekback,seekfar,overlapseek,rescrub,pauseseek,pausehold,still,stallclock,pausereload,playreload,extplayreload,nativesubs,nativerender,subsoff,subson,subsatload,lanreload,stopreopen)")
        }
    }
    defer { if let frameExtractor { Task { await frameExtractor.shutdown() } } }

    var rateHoldAfterResume: Float?
    var rateHoldAtEnd: Float?
    // AE#549: the clock at the stall, just before the resume, and at the last tick.
    var stallClockStalled = false
    var stallClockAtStall: Double?
    var stallClockBeforeResume: Double?
    var stallClockAtEnd: Double?
    // AE#626: the clock just after the forced stage-2 reload, and at the last tick.
    var recoveryReloadClockAfter: Double?
    var recoveryReloadClockAtEnd: Double?
    var monitor: AudioContinuityMonitor?
    var tapTask: Task<Void, Never>?
    if audioStats {
        let mon = AudioContinuityMonitor()
        monitor = mon
        let stream = engine.installAudioTap()
        print("  AUDIOTAP installed (deliverySource=\(engine.audioTapHasDeliverySource))")
        tapTask = Task { @MainActor in
            for await buf in stream { mon.consume(buf) }
            // A finished stream and a stream that stopped yielding look identical from the
            // buffer counter, and they are different defects (#356).
            print("  AUDIOTAP stream finished (buffers=\(mon.bufferCount))")
        }
        retuneReinstallsAudioTap.value = {
            let restream = engine.installAudioTap()
            print("  AUDIOTAP re-installed after the retune (deliverySource=\(engine.audioTapHasDeliverySource))")
            Task { @MainActor in
                for await buf in restream { mon.consume(buf) }
            }
        }
    }

    var frameTapTask: Task<Void, Never>?
    if frameTap {
        let mon = FrameTapMonitor()
        let stream = engine.installVideoFrameTap()
        print("  FRAMETAP installed (state=\(engine.videoFrameTapState))")
        frameTapTask = Task { @MainActor in
            let ticker = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled { print(mon.line(state: engine.videoFrameTapState)) }
                }
            }
            for await frame in stream { mon.consume(frame, sourceTime: engine.sourceTime) }
            ticker.cancel()
            print("  FRAMETAP stream finished")
        }
    }

    // #364: the host changing the caption page on a channel that is already playing. Same detached
    // shape as the audio switch below, for the same reason: the delay has to be elapsed time next to
    // a running session, and here it also has to outlast the subtitle selection, or the run measures
    // the load option it was already able to measure before.
    // AE#464 round 2: repeatable, because a stepper press is repeatable. Three of them inside
    // one runloop turn is the leg that stacked three reloads and lost the playhead.
    //
    // Round 3: presses that share a delay are delivered by ONE task, in argument order, with no
    // await between them, which is what "inside one runloop turn" means. A task per press does not
    // reproduce that: three of them three milliseconds apart arrive in whatever order the scheduler
    // picks, measured as a 50/100/150 series landing 100, 150, 50, so the engine delivered 50 and
    // the arm read as a defect that was the harness. The suffix still groups them, so presses at
    // different times stay ordered by time.
    for (delay, group) in Dictionary(grouping: audioDelaySwitches, by: \.delayMilliseconds)
        .sorted(by: { $0.key < $1.key }) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: sleepNanoseconds(milliseconds: delay))
            for audioDelaySwitch in group {
                print("  HOSTCALL setAudioDelay(\(audioDelaySwitch.milliseconds) ms) at "
                      + "+\(delay) ms "
                      + "(was \(Int((engine.audioDelaySeconds * 1000).rounded())) ms, "
                      + "route=\(engine.videoRoute.rawValue), t=\(String(format: "%.2f", engine.currentTime))s)")
                engine.setAudioDelay(Double(audioDelaySwitch.milliseconds) / 1000.0)
            }
        }
    }

    // AE#923: same detached shape as the delay switch above.
    for shapingSwitch in audioShapingSwitches {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: sleepNanoseconds(milliseconds: shapingSwitch.delayMilliseconds))
            print("  HOSTCALL setAudioShaping(\(shapingSwitch.shaping.summary)) at +\(shapingSwitch.delayMilliseconds) ms "
                  + "(was \(engine.audioShaping.summary), delivery=\(engine.audioDelivery.rawValue), "
                  + "t=\(String(format: "%.2f", engine.currentTime))s)")
            engine.setAudioShaping(shapingSwitch.shaping)
        }
    }

    if let teletextSwitch {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: sleepNanoseconds(milliseconds: teletextSwitch.delayMilliseconds))
            let target = teletextSwitch.page.map(String.init) ?? "auto"
            print("  HOSTCALL setTeletextPage(\(target)) at +\(teletextSwitch.delayMilliseconds) ms "
                  + "(was \(engine.teletextPage.map(String.init) ?? "auto"))")
            engine.setTeletextPage(teletextSwitch.page)
        }
    }

    // #460: the host correcting an option on a session that is already playing, through the
    // session-preserving reload rather than a fresh load. Same detached shape as the switches
    // above. Both outcomes are printed: a correction that was applied and one that was refused are
    // exactly the pair a host's recovery ladder has to tell apart.
    if let optionCorrection {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: sleepNanoseconds(milliseconds: optionCorrection.delayMilliseconds))
            let labels = optionCorrection.changes.map(\.label).joined(separator: ", ")
            let before = engine.currentTime
            print("  HOSTCALL reloadAtCurrentPosition(applying: \(labels)) at +\(optionCorrection.delayMilliseconds) ms "
                  + "(t=\(String(format: "%.2f", before))s)")
            do {
                let outcome = try await engine.reloadAtCurrentPosition { options in
                    for change in optionCorrection.changes { change.apply(to: &options) }
                }
                // AE#464 round 4: the returned partition, printed as it comes back. A run that
                // asked for a field the session owns used to print the same `applied` line as one
                // that rebuilt, which is exactly the confusion the return value ends.
                print("  #460 outcome applied=[\(outcome.applied.joined(separator: ", "))] "
                      + "sessionOwned=[\(outcome.sessionOwned.joined(separator: ", "))] "
                      + "rebuilt=\(outcome.rebuilt)")
                guard outcome.rebuilt else {
                    print("  #460 correction complete without a rebuild, the session owns every "
                          + "field it named (t=\(String(format: "%.2f", engine.currentTime))s, "
                          + "state=\(engine.state))")
                    return
                }
                // The clock republishes on the tick after the load returns, so reading it here
                // prints 0 and reads like a restart the session never took. Let one tick land.
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                print("  #460 correction applied, session resumed at "
                      + "\(String(format: "%.2f", engine.currentTime))s from \(String(format: "%.2f", before))s "
                      + "(state=\(engine.state))")
            } catch {
                print("  #460 correction refused: \(error.localizedDescription)")
            }
        }
    }

    // #337: the host's language preference, applied while the session is still coming up. Fired
    // from a detached task so the delay is real elapsed time next to the running session, not a
    // gap the harness sleeps through before the engine ever starts.
    if let audioSwitch {
        let mon = monitor
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: sleepNanoseconds(milliseconds: audioSwitch.delayMilliseconds))
            print("  HOSTCALL selectAudioTrack(index: \(audioSwitch.index)) "
                  + "at +\(audioSwitch.delayMilliseconds) ms (was \(engine.activeAudioTrackIndex.map(String.init) ?? "none"))")
            engine.selectAudioTrack(index: audioSwitch.index)
            // The tap is bound to the software host that was live when it was installed, and the
            // switch rebuilds that host, so a run that does not re-install reports silence for the
            // whole session and cannot tell a wedge from working audio.
            if let mon {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let restream = engine.installAudioTap()
                print("  AUDIOTAP re-installed after the switch "
                      + "(deliverySource=\(engine.audioTapHasDeliverySource))")
                Task { @MainActor in
                    for await buf in restream { mon.consume(buf) }
                }
            }
        }
    }

    print("")
    // #321: route, not just backend. `.native` covers both the loopback and the remote bypass, and an
    // internal reroute can have moved this run off the route the flags asked for.
    print("backend=\(engine.playbackBackend.rawValue) route=\(engine.videoRoute.rawValue) "
          + "duration=\(String(format: "%.1f", engine.duration))s isLive=\(engine.isLive)")
    // AE#462: the typed delivery next to the human label, because they answer different questions:
    // the label names the pipeline, the delivery says whether there is one at all.
    print("audio delivery=\(engine.audioDelivery.rawValue) "
          + "pipeline=\(engine.activeAudioDecoder ?? "none") tracks=\(engine.audioTracks.count) "
          + "shaping=\(engine.audioShapingState.rawValue)")
    if frameTimes {
        if let timebase = engine.softwarePresentationTimebase {
            print(String(format: "  timebase: present, time=%.3fs rate=%.2f", timebase.time.seconds, timebase.rate))
        } else {
            print("  timebase: nil (not the software path)")
        }
    }
    for track in engine.audioTracks {
        print("  audio    id=\(track.id) codec=\(track.codec) lang=\(track.language ?? "?") ch=\(track.channels)\(track.isDefault ? " default" : "")")
    }
    for track in engine.subtitleTracks {
        print("  subtitle id=\(track.id) codec=\(track.codec) lang=\(track.language ?? "?")\(track.isDefault ? " default" : "")")
    }
    print("")

    var subsSelected = false
    // AE#1021: `--host-calls subsatload` picks the `--subs` track as soon as `load` returns, before
    // the first frame, the way a host restoring a remembered track does. The default tick-5 pick is
    // a mid-session start, which takes a different path through the prefetch and the drain.
    if let subsPick, hostCalls.contains("subsatload") {
        let match = engine.subtitleTracks.first { track in
            if let wanted = Int(subsPick) { return track.id == wanted }
            return track.codec.localizedCaseInsensitiveContains(subsPick)
                || (track.language?.localizedCaseInsensitiveContains(subsPick) ?? false)
        }
        if let match {
            print("  SELECT (at load) subtitle id=\(match.id) codec=\(match.codec) clock=\(String(format: "%.2f", engine.currentTime))")
            engine.selectSubtitleTrack(index: match.id)
            subsSelected = true
        }
    }
    var seekPatternIndex = 0
    var seekLandings: [Double] = []

    // #292 drill state. `supersededSeeks` is the PRECONDITION: without an observed supersede the two
    // seeks never interleaved and the run proves nothing, so it reports INCONCLUSIVE rather than PASS.
    let supersededSeeks = UncheckedBox<Int>(0)
    var seekEventSub: AnyCancellable?
    if hostCalls.contains("overlapseek") {
        seekEventSub = engine.seekEvents.sink { event in
            if event.outcome == .superseded { supersededSeeks.value += 1 }
        }
    }
    defer { seekEventSub?.cancel() }
    var overlapVerdicts: [String] = []
    var rescrubVerdict: String?

    // #353: sampled during the session, because the engine clears the size with the session and the
    // summary below prints after teardown. Paired with the coded dimensions read at the same moment.
    var observedDisplaySize: CGSize?
    var observedCodedSize: (Int32, Int32) = (0, 0)

    // #433: `seekfar` (optionally `seekfar@N`) picks the second the far seek is issued in, so a run can
    // put the restart on top of a reader that is deep enough into its ladder to still be parked.
    let seekFarTick: Int? = hostCalls.first(where: { $0.hasPrefix("seekfar") }).map { call in
        let parts = call.split(separator: "@")
        return parts.count == 2 ? (Int(parts[1]) ?? 15) : 15
    }

    // Sodalite#156: a host turning subtitles OFF and back ON mid-session, which is the transition the
    // native rendition path had no way to drive from here at all. `subsoff@N` / `subson@N` pick the
    // second each one fires in. Selecting a track and clearing it are two different engine calls with
    // two different async tails, and only running them against each other shows whether the legible
    // selection ends up where the host asked for it. Defaults sit far enough apart for the pre-fill
    // that gates a select to finish in between.
    let nativeRenderTick: Int? = hostCalls.first(where: { $0.hasPrefix("nativerender") }).map { call in
        let parts = call.split(separator: "@")
        return parts.count == 2 ? (Int(parts[1]) ?? 8) : 8
    }
    // AE#955: the session-preserving reload the wireless AirPlay edge starts (`reloadAtCurrentPosition`),
    // fired by hand, since a Mac run has no receiver to flip the route. `lanreload@N` picks the tick.
    let lanReloadTick: Int? = hostCalls.first(where: { $0.hasPrefix("lanreload") }).map { call in
        let parts = call.split(separator: "@")
        return parts.count == 2 ? (Int(parts[1]) ?? 10) : 10
    }
    let subsOffTick: Int? = hostCalls.first(where: { $0.hasPrefix("subsoff") }).map { call in
        let parts = call.split(separator: "@")
        return parts.count == 2 ? (Int(parts[1]) ?? 12) : 12
    }
    // `subson@N` re-picks the `--subs` track; `subson@N:lang` picks a DIFFERENT one, which is the
    // track-switch case. It read as working before this was fixable, for the same reason the off case
    // read as broken: with a selection standing and nothing ever moving it, a pick that never reached
    // the rendition still left the right language on screen.
    let subsOnSpec = hostCalls.first(where: { $0.hasPrefix("subson") })
        .map { $0.split(separator: "@").dropFirst().joined().split(separator: ":") }
    let subsOnTick: Int? = subsOnSpec.map { Int($0.first ?? "") ?? 18 }
    let subsOnLang: String? = subsOnSpec.flatMap { $0.count > 1 ? String($0[1]) : nil }

    // #544: scrub stills on the software live path, decoded out of the DVR packet ring. Three aims
    // per run (deep in the window, just behind the playhead, and at the edge), because the edge is the
    // one a live viewer sits on and the one a clamp has to cover.
    var stillAttempts = 0
    var stillHits = 0

    let ticks = max(1, Int(seconds))
    // Sodalite#104: where the playhead stood when the pause-and-hold drill parked it, so the run can
    // say whether it moved.
    var pauseHoldPlayhead: Double?
    // AE#724: a resume whose clock settles behind the anchor it was loaded at. Only judged on a run
    // nothing else repositions, so a drill's own seek cannot read as one.
    let resumeAnchor: Double? = (startPosition ?? 0) > 0 && !live && seekEvery == nil
        && hostCalls.allSatisfy { $0 == "play" } && (!pausedMount || hostCalls == ["play"])
        && audioSwitch == nil ? startPosition : nil
    var resumeLowest: Double?
    // AE#909: how far the clock ran during the run, not where it ended. A session resumed at 120 s
    // that never left loading ended at 120.00 and passed a check against the final time. Each tick
    // counts at most two seconds, so a drill's own seek forward is not mistaken for playback.
    var clockAdvance = 0.0
    // Latched here: the verdict runs after stop(), which resets both.
    var sawNativeVideo = false
    var sawFirstFrame = false
    var previousTickTime: Double? = engine.currentTime
    // The label can change after load, when the init AVPlayer asks for decides it (the JOC probe).
    var lastAudioPipeline = engine.activeAudioDecoder
    for tick in 1...ticks {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        if engine.activeAudioDecoder != lastAudioPipeline {
            lastAudioPipeline = engine.activeAudioDecoder
            print("  audio pipeline now: \(lastAudioPipeline ?? "none")")
        }
        if resumeAnchor != nil, tick <= 3 {
            resumeLowest = min(resumeLowest ?? .infinity, engine.currentTime)
        }
        let tickTime = engine.currentTime
        if let previousTickTime { clockAdvance += max(0, min(tickTime - previousTickTime, 2.0)) }
        previousTickTime = tickTime
        var line = String(format: "  t=%02d state=%@ phase=%@ cur=%.2f src=%.2f buf=%.2f dur=%.1f",
                          tick,
                          String(describing: engine.state),
                          String(describing: engine.playbackPhase),
                          engine.currentTime,
                          engine.sourceTime,
                          engine.bufferedPosition,
                          engine.duration)
        line += " rfd=\(engine.hasFirstFrameReadyForDisplay ? "y" : "n")"
        // AE#929: decoded bitmap bytes the engine retains, the quantity the budget and the reach bound.
        let retainedBitmaps = engine.subtitleCues.compactMap { cue -> Int? in
            guard case .image(let image) = cue.body else { return nil }
            return image.cgImage.bytesPerRow * image.cgImage.height
        }
        if !retainedBitmaps.isEmpty {
            line += String(format: " bmp=%d/%.1fMB", retainedBitmaps.count,
                           Double(retainedBitmaps.reduce(0, +)) / 1_000_000)
        }
        sawFirstFrame = sawFirstFrame || engine.hasFirstFrameReadyForDisplay
        sawNativeVideo = sawNativeVideo || (engine.playbackBackend == .native && engine.sourceVideoCodecName != nil)
        if let presentProbe {
            presentProbe.attachIfNeeded(engine.currentAVPlayerItem)
            line += " pres=\(presentProbe.drainTick())"
        }
        if servedURL, let item = engine.currentAVPlayerItem, ObjectIdentifier(item) != servedURLItem,
           let asset = item.asset as? AVURLAsset {
            servedURLItem = ObjectIdentifier(item)
            // Deliberately unredacted: the path token is the only way in, and this is a local harness.
            FileHandle.standardOutput.write(Data("  SERVED \(asset.url.absoluteString)\n".utf8))
        }
        // AE#441: the live rewind surfaces a host actually scales its strip on. Sampling them needed a
        // patched copy of this CLI before, which is how an over-promising lower bound stayed unseen.
        if engine.isLive {
            // Sodalite#104: `atEdge` is the flag a host draws its LIVE badge and its return-to-live
            // affordance from, and it is not readable from `behind` alone, because the tolerance it
            // is judged against follows the segment cadence. Printing the distance without the
            // verdict is what let a flag that toggles twice per cut go unnoticed here.
            line += String(format: " edge=%.2f behind=%.2f atEdge=%@",
                           engine.liveEdgeTime, engine.behindLiveSeconds,
                           engine.isAtLiveEdge ? "y" : "n")
            line += " range=" + (engine.seekableLiveRange.map {
                String(format: "%.2f...%.2f", $0.lowerBound, $0.upperBound) } ?? "nil")
        }
        if let monitor, let end = monitor.lastEndPTS {
            // Decoded-audio lead over the master clock (source axis). Near-zero = renderer starving.
            line += String(format: " alead=%.2f abufs=%d", end - engine.sourceTime, monitor.bufferCount)
        }
        line += networkTelemetryFragment(engine.liveTelemetry)
        // AE#418: the picture states its own source time, so `axisErr` is what AVPlayer did with the
        // segment rather than what the producer wrote, and `capErr` is the same error as a host
        // placing a cue at `sourceTime` would make it.
        //
        // The two errors do not have the same resolution, and only one of them says so without help.
        // `axisErr` differences two frame-grid values read out of one `copyPixelBuffer` call, so it is
        // a whole number of frames and every digit of it is a reading. `capErr` differences the same
        // frame-grid value against the engine's continuous clock, so a magnitude below one frame is
        // the sub-frame phase of the sampling instant, not an error: two sessions whose `capErr`
        // differs by less than `capFr = 1.0` made the SAME reading. Round 11 of #418 is exactly that
        // mistake made on a host-side metric (two clocks sampled at different points, differenced,
        // and a 0.050 s instrument constant reported as accuracy), so this line prints the quantum
        // next to the value rather than leaving it to be rediscovered per reader.
        if let picture {
            picture.attachIfNeeded(engine.currentAVPlayerItem)
            if let sample = picture.sample() {
                // AE#534: the picture's frame index is zero-based whatever the container's timeline
                // starts at, so on an offset source it is lifted onto the source axis before it is
                // differenced against a source time. `axisErr` needs no such lift: both of its
                // terms are on the item axis.
                let picSource = sample.pictureSourceTime + picture.sourceOrigin
                let capErr = picSource - engine.sourceTime
                line += String(format: " pic=%.3f picItem=%.3f axisErr=%+.3f capErr=%+.3f capFr=%+.2f",
                               picSource, sample.itemTime, sample.axisError,
                               capErr, capErr / picture.frameQuantum)
            } else {
                line += " pic=none"
            }
        }
        if let nativeFrameProbe, let item = engine.currentAVPlayerItem?.currentTime().seconds, item.isFinite {
            let tick = nativeFrameProbe.drainTick(item: item)
            line += " nft=\(tick.frames) nftHit=\(tick.hit ? "y" : "n")"
        }
        if let frameProbe {
            let tick = frameProbe.drainTick()
            line += " ft=\(tick.frames)"
            if let last = tick.last { line += String(format: " ftLast=%.3fs", last.seconds) }
            line += " ftGen=\(tick.generation) ooo=\(tick.outOfOrder)"
            // The clock the frames are presented against, read through the public property. Its
            // proximity to ftLast is the point: one axis, no conversion between them.
            if let timebase = engine.softwarePresentationTimebase {
                line += String(format: " tb=%.3fs", timebase.time.seconds)
            }
            // #353: the rectangle the frames land in. Read next to the coded dimensions on purpose:
            // on anamorphic content the two differ, and that difference IS the defect being watched.
            if let size = engine.softwareDisplaySize {
                line += " disp=\(Int(size.width))x\(Int(size.height))"
                observedDisplaySize = size
                observedCodedSize = (engine.sourceVideoWidth, engine.sourceVideoHeight)
            }
        }
        print(line)
        // DVR-seek smoke: rewind 20 s mid-session, then live-edge return 15 s later, so the
        // telemetry shows whether the clock and the audio look-ahead recover from both.
        if hostCalls.contains("ratehold") {
            if tick == 3 {
                print(String(format: "  HOSTCALL pause() at rate %.2f", Issue436RateHold.observedRate(engine)))
                engine.pause()
            }
            if tick == 5 {
                print("  HOSTCALL play() (no rate written by the client, which is the point)")
                engine.play()
            }
            if tick >= 6, rateHoldAfterResume == nil {
                rateHoldAfterResume = Issue436RateHold.observedRate(engine)
            }
            // Read again every tick after that: a rebuild the session runs later (an audio-track
            // switch, a live reload) builds a fresh host, and whether the speed crosses that seam is
            // the other half of the report.
            if tick >= 6 { rateHoldAtEnd = Issue436RateHold.observedRate(engine) }
        }
        if hostCalls.contains("still"), [15, 20, 25].contains(tick) {
            // The third aim is the live EDGE itself, not the playhead: a target a fraction past the
            // newest packet is the clamp case, and it is where a live viewer sits most.
            // AE#605: a VOD session aims behind the playhead (retained history), ahead of it (the
            // forward buffer) and far past what is retained, where the right answer is a MISS: the
            // frame there exists, the cache just does not hold it, and the one before it is wrong.
            let isLive = engine.isLive
            let target: Double
            let label: String
            switch (tick, isLive) {
            case (15, true):
                target = max(0, engine.currentTime - 20)
                label = "playhead-20"
            case (20, true):
                target = max(0, engine.currentTime - 5)
                label = "playhead-5"
            case (_, true):
                target = engine.seekableLiveRange?.upperBound ?? engine.currentTime
                label = "edge"
            case (15, false):
                target = max(0, engine.currentTime - 10.5)
                label = "playhead-10.5"
            case (20, false):
                target = engine.currentTime + 4.5
                label = "playhead+4.5"
            default:
                target = min(engine.currentTime + 600, max(0, engine.duration - 1))
                label = "past-frontier"
            }
            if tick == 15 {
                print("  HOSTCALL supportsCacheBackedStills -> \(engine.supportsCacheBackedStills)")
            }
            let started = Date()
            let image = isLive
                ? await engine.liveScrubThumbnail(atSessionSeconds: target, maxWidth: 320)
                : await engine.scrubThumbnail(atSeconds: target, maxWidth: 320)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            stillAttempts += 1
            if let image {
                stillHits += 1
                let path = debugOutputPath("aetherctl-still-\(tick).png")
                let written = writeStillPNG(image, to: path)
                print(String(format: "  HOSTCALL still(at: %.2f, %@) -> %dx%d in %d ms  %@",
                             target, label, image.width, image.height, ms,
                             written ? path : "(png write failed)"))
            } else {
                print(String(format: "  HOSTCALL still(at: %.2f, %@) -> MISS in %d ms", target, label, ms))
            }
        }
        if hostCalls.contains("seekback"), tick == 15 {
            let target = max(0, engine.currentTime - 20)
            print(String(format: "  HOSTCALL seek(to: %.2f) (currentTime - 20)", target))
            await engine.seek(to: target)
        }
        // #433: a seek PAST the produced window, so the landing needs a producer restart rather than
        // cached output. Paired with an origin outage, this is the reported discriminator: the restart
        // finds the old pump parked in its reconnect ladder, aborts it, and serves the rest of the
        // session from a reader the phase axis has never heard from.
        if tick == seekFarTick {
            // Past `bufferedPosition`, not merely ahead of the playhead: the producer runs tens of
            // seconds ahead, and a seek INTO its cache lands without restarting anything.
            let target = max(engine.bufferedPosition + 60, engine.duration * 0.85)
            print(String(format: "  HOSTCALL seek(to: %.2f) (past bufferedPosition %.2f, so the landing needs a producer restart)",
                         target, engine.bufferedPosition))
            await engine.seek(to: target)
        }
        if hostCalls.contains("seekback"), tick == 30 {
            print("  HOSTCALL seekToLiveEdge()")
            await engine.seekToLiveEdge()
        }
        // AE#479: a scrub that lands PAUSED. The SW pump parks in its pause wait and hears of the seek
        // only at play(), so whatever the 1 Hz `[SWDiag]` line reports for the five paused ticks after
        // the landing comes from state the seek path itself had to keep honest. `--seek-pattern`'s
        // first entry picks the target, else 20 s ahead.
        // Sodalite#104: what a live session does while it is PAUSED for longer than its DVR window.
        //
        // The question a host has to answer is whether pausing keeps recording, and what happens when
        // the recording reaches the depth the session asked for: a producer that parks stops draining
        // the origin, and a window that slides instead walks past the position the viewer is parked
        // on. Neither is reachable from a device in less than the buffer depth, which is ninety
        // minutes on a real session; with `--dvr-window 30` it is a ninety second run.
        //
        // Pauses at t=10 and resumes ten seconds before the end, so the run covers the fill, whatever
        // the engine does at the cap, and the return.
        if hostCalls.contains("pausehold") {
            if tick == 10 {
                print("  HOSTCALL pause() and HOLD (resumes at t=\(max(11, ticks - 10)))")
                engine.pause()
                pauseHoldPlayhead = engine.currentTime
            }
            if tick > 10, tick < max(11, ticks - 10) {
                let range = engine.clock.seekableLiveRange
                print(String(format:
                    "    PAUSEHOLD t=%02d playhead=%.2f (moved %+.2f) edge=%.2f window=%@ resident=%.1fs",
                    tick, engine.currentTime, engine.currentTime - (pauseHoldPlayhead ?? 0),
                    engine.clock.liveEdgeTime,
                    range.map { String(format: "%.1f...%.1f", $0.lowerBound, $0.upperBound) } ?? "none",
                    range.map { $0.upperBound - $0.lowerBound } ?? 0))
            }
            if tick == max(11, ticks - 10) {
                let held = engine.currentTime
                print(String(format: "  HOSTCALL play() after the hold (playhead %.2f, moved %+.2f while paused)",
                             held, held - (pauseHoldPlayhead ?? 0)))
                engine.play()
            }
        }
        // AE#549: stop the master clock behind the host's back at tick 4, the way an interrupted audio
        // session does, then let a plain play() try to bring it back. The interruption itself cannot be
        // staged on macOS; its outcome can.
        if hostCalls.contains("stallclock") {
            if tick == 4 {
                #if DEBUG
                stallClockStalled = engine.stallRendererClockForTesting()
                stallClockAtStall = engine.currentTime
                print(String(format: "  HOSTCALL AE#549 stopped the master clock behind the host's back at %.2f%@",
                             engine.currentTime,
                             stallClockStalled ? "" : " -- NO renderer clock on this backend"))
                #else
                print("  HOSTCALL stallclock needs a DEBUG build (its engine hooks are compiled out of Release): "
                      + "swift build --product aetherctl")
                #endif
            }
            if tick == 6 { stallClockBeforeResume = engine.currentTime }
            if tick == 7 {
                #if DEBUG
                let stalledRate = engine.rendererClockRateForTesting ?? -1
                #else
                let stalledRate: Float = -1
                #endif
                print(String(format: "  HOSTCALL play() on the stalled clock (playhead %.2f, rate %.2f)",
                             engine.currentTime, stalledRate))
                engine.play()
            }
            if tick >= 9 { stallClockAtEnd = engine.currentTime }
        }
        // AE#626: force the #93/#65 stage-2 reload on a session the host paused (`pausereload`) or
        // left playing (`playreload`), and watch whether the fresh item keeps that transport.
        let pauseReload = hostCalls.contains("pausereload")
        let externalPlayReload = hostCalls.contains("extplayreload")
        if pauseReload || externalPlayReload || hostCalls.contains("playreload") {
            if pauseReload || externalPlayReload, tick == 6 {
                print("  HOSTCALL pause()")
                engine.pause()
            }
            // The resume AVKit's transport bar or a remote command makes: straight on the player,
            // past the engine, so the engine's intent still reads paused while the player runs.
            if externalPlayReload, tick == 8 {
                print("  HOSTCALL play() straight on the AVPlayer, as AVKit does")
                engine.currentAVPlayer?.play()
            }
            if tick == 10 {
                print(String(format: "  HOSTCALL AE#626 forcing the stage-2 reload at %.2f (state=%@)",
                             engine.currentTime, String(describing: engine.state)))
                engine.forceStalledConsumerReloadForTesting()
            }
            if tick == 13 { recoveryReloadClockAfter = engine.currentTime }
            if tick >= 13 { recoveryReloadClockAtEnd = engine.currentTime }
        }
        if hostCalls.contains("pausestart"), tick == 8 {
            print(String(format: "  HOSTCALL play() after the start pause (playhead %.2f)", engine.currentTime))
            engine.play()
        }
        if hostCalls.contains("pauseseek") {
            if tick == 12 {
                print("  HOSTCALL pause()")
                engine.pause()
            }
            if tick == 15 {
                let target = seekPattern.first ?? min(engine.currentTime + 20, engine.duration * 0.9)
                print(String(format: "  HOSTCALL seek(to: %.2f) while paused (stays paused until tick 20)", target))
                await engine.seek(to: target)
                print(String(format: "  SEEKLANDED target=%.2f (clock=%.2f, state=%@)",
                             target, engine.currentTime, String(describing: engine.state)))
            }
            if tick == 20 {
                print("  HOSTCALL play()")
                engine.play()
            }
        }
        // A second far seek while the first is still loading: the newer target must not wait for
        // the older one's download (pair with a slow origin, where a new range takes seconds to start).
        if hostCalls.contains("rescrub"), tick == 8 {
            rescrubVerdict = await rescrubDrill(engine: engine, targets: seekPattern)
        }
        // #292: three transport calls that can land inside a seek's reposition window. A is the
        // reported case (a scrub arriving as two same-target seeks, the second superseding the first);
        // B and C are its siblings, a pause and a play issued while the reposition is still running.
        if hostCalls.contains("overlapseek"), tick == 8 {
            let targetA = engine.duration * 0.25
            overlapVerdicts.append(await seekIntentDrill(
                engine: engine, label: "A superseded scrub while playing", target: targetA,
                startPlaying: true, expectPlaying: true,
                extraPrecondition: { supersededSeeks.value > 0 },
                duringReposition: { await engine.seek(to: targetA) }))

            let targetB = engine.duration * 0.45
            overlapVerdicts.append(await seekIntentDrill(
                engine: engine, label: "B pause during the reposition", target: targetB,
                startPlaying: true, expectPlaying: false,
                duringReposition: { engine.pause() }))
            // The report's manual workaround: play() after the landing must resume from the target.
            let clockBeforeResume = engine.currentTime
            engine.play()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let resumed = engine.currentTime - clockBeforeResume
            print(String(format: "    B resume: play() advanced the clock %+.2fs in 2s", resumed))
            if resumed < 0.5 { overlapVerdicts.append("FAIL B resume: play() did not restart the clock") }

            let targetC = engine.duration * 0.65
            overlapVerdicts.append(await seekIntentDrill(
                engine: engine, label: "C play during the reposition", target: targetC,
                startPlaying: false, expectPlaying: true,
                duringReposition: { engine.play() }))
        }
        // #220 repro affordance: a periodic short backward seek drives the subtitle drain
        // through .resetAndDecode and re-anchors the #151 forward prefetcher, the churn a
        // rebuffering remote source produces on its own. Steady-state runs cannot reach it.
        if let seekEvery, seekEvery > 0, tick > (seekAfter ?? 10), Double(tick).truncatingRemainder(dividingBy: seekEvery) == 0,
           seekLandings.count < (seekCount ?? .max) {
            // #240: `--seek-pattern` walks a list of absolute targets instead of the short
            // backward hop, because the two exercise different machinery. A 6 s rewind lands in
            // the segment cache and never restarts the producer; a far seek restarts it, and the
            // landing budget it then runs against is what the #240 report is about. The elapsed
            // time is printed per seek, which is the number under test.
            let target: Double
            if !seekPattern.isEmpty {
                target = seekPattern[seekPatternIndex % seekPattern.count]
                seekPatternIndex += 1
            } else {
                target = max(0, engine.currentTime - 6)
            }
            print(String(format: "  SEEKCHURN seek(to: %.2f)", target))
            presentProbe?.beginDiscontinuity()
            let began = DispatchTime.now()
            await engine.seek(to: target)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1e6
            seekLandings.append(ms)
            presentProbe?.endDiscontinuity()
            print(String(format: "  SEEKLANDED target=%.2f in %.0fms (clock=%.2f)",
                         target, ms, engine.currentTime))
        }
        // Give the session a few seconds to settle before activating subtitles,
        // mirroring a user picking a track from the menu.
        if let subsPick, !subsSelected, tick >= 5 {
            let match: TrackInfo?
            if let wanted = Int(subsPick) {
                match = engine.subtitleTracks.first { $0.id == wanted }
            } else {
                match = engine.subtitleTracks.first {
                    $0.codec.localizedCaseInsensitiveContains(subsPick)
                        || ($0.language?.localizedCaseInsensitiveContains(subsPick) ?? false)
                }
            }
            if let match {
                print("  SELECT subtitle id=\(match.id) codec=\(match.codec) lang=\(match.language ?? "?")")
                engine.selectSubtitleTrack(index: match.id)
                subsSelected = true
            } else if tick == 5 {
                print("  SELECT subtitle: no track matching '\(subsPick)' (have: \(engine.subtitleTracks.map(\.codec).joined(separator: ", ")))")
            }
        }

        // Sodalite#156. The readout is taken a tick AFTER each transition, not inside it: both calls
        // finish their work on a detached MainActor task (the select waits on a cue pre-fill first),
        // so reading immediately would report the state the host asked for rather than the one the
        // item ended up in, which is the whole distinction this harness exists to make.
        // Sodalite#156: what the host does when the picture leaves its own layer. Without this the
        // renditions are merely SERVED and nothing ever holds a legible selection, which is the state
        // the first version of this harness measured and mistook for a result.
        if let t = nativeRenderTick, tick == t {
            print("  HOSTCALL setNativeSubtitleRendering(true)")
            engine.setNativeSubtitleRendering(true)
        }
        if let t = nativeRenderTick, tick == t + 2 {
            await reportLegibleSelection(engine, "after render on")
            await reportServedVTT(engine, "after render on", around: engine.currentTime, sessionStart: startPosition ?? 0)
        }
        if let t = lanReloadTick, tick == t {
            print("  HOSTCALL reloadAtCurrentPosition() (AE#955 LAN swap) active=\(engine.activeSubtitleTrackIndex.map(String.init) ?? "nil")")
            do { try await engine.reloadAtCurrentPosition() } catch { print("  reload threw \(error)") }
            print("  AE#955 after reload active=\(engine.activeSubtitleTrackIndex.map(String.init) ?? "nil")")
        }
        if let t = lanReloadTick, tick == t + 4 {
            await reportLegibleSelection(engine, "after LAN reload")
            await reportServedVTT(engine, "after LAN reload", around: engine.currentTime, sessionStart: startPosition ?? 0)
        }
        if let subsOffTick, tick == subsOffTick {
            print("  HOSTCALL subtitles off")
            engine.clearSubtitle()
        }
        if let subsOnTick, tick == subsOnTick, let wanted = subsOnLang ?? subsPick,
           let match = engine.subtitleTracks.first(where: {
               $0.codec.localizedCaseInsensitiveContains(wanted)
                   || ($0.language?.localizedCaseInsensitiveContains(wanted) ?? false)
           }) {
            print("  HOSTCALL subtitles on id=\(match.id)")
            engine.selectSubtitleTrack(index: match.id)
        }
        // Four ticks, not one. A deselect is one hop, but a SELECT waits on the cue pre-fill that
        // exists so AVPlayer fetches a populated rendition instead of racing the reader, and that is
        // seconds rather than a runloop turn. Reading at +1 caught the off correctly and reported
        // every on as a failure, which is the harness lying in the more expensive direction.
        if let t = subsOffTick, tick == t + 1 { await reportLegibleSelection(engine, "after off") }
        if let t = subsOnTick, tick == t + 4 {
            await reportLegibleSelection(engine, "after on")
            await reportServedVTT(engine, "after on", around: engine.currentTime, sessionStart: startPosition ?? 0)
        }
    }

    let finalTime = engine.currentTime
    let endState = engine.state
    // #316: the settled list, after any late rendition discovery. Read it rather than the load-time
    // one when the question is what a host's picker ends up showing.
    let finalSubtitleTracks = engine.subtitleTracks
    let finalActiveSubtitle = engine.activeSubtitleTrackIndex
    // The settled stats-panel identity. The SOURCE line at load prints before the remote-HLS bypass has
    // read anything back from AVPlayer's item, so it reads empty there by construction.
    let settledSource = "SOURCE codec=\(engine.sourceVideoCodecName ?? "nil") "
        + "\(engine.sourceVideoWidth)x\(engine.sourceVideoHeight) "
        + "fmt=\(engine.sourceVideoFormat) stream=\(engine.sourceVideoStreamFormat.map { String(describing: $0) } ?? "nil")"
    let settledAudio = engine.audioTracks.map {
        "#\($0.id) \($0.name) codec=\($0.codec) ch=\($0.channels) sr=\($0.sampleRate)"
            + "\($0.profile.map { " profile=\($0)" } ?? "")\($0.isAtmos ? " atmos" : "")"
    }.joined(separator: ", ")
    let settledActiveAudio = engine.activeAudioTrackIndex
    if record != nil {
        await engine.stopRecording()
        print("  RECORD final state: \(engine.recordingState)")
    }
    let recordingState = engine.recordingState
    engine.stop()
    tapTask?.cancel()
    frameTapTask?.cancel()
    print("")
    print("=== PLAY RESULT ===")
    if !seekLandings.isEmpty {
        let sorted = seekLandings.sorted()
        print(String(format: "seek landings: n=%d min=%.0fms median=%.0fms max=%.0fms (%@)",
                     sorted.count, sorted[0], sorted[sorted.count / 2], sorted[sorted.count - 1],
                     sorted.map { String(format: "%.0f", $0) }.joined(separator: ", ")))
    }
    if let monitor {
        print("audio continuity: \(monitor.summary)")
    }
    if let presentProbe {
        presentProbe.stop()
        let p = presentProbe.summary()
        print(String(format: "presented frames: total=%d perSecond min/median/max=%d/%d/%d largestGap=%.3fs at %.3fs",
                     p.total, p.min, p.median, p.max, p.largestGap, p.gapAt))
    }
    if let native = nativeFrameProbe?.summary() {
        print("native frame times: \(native)")
    }
    if let frameProbe {
        print("frame times: \(frameProbe.summary())")
        // #353: coded next to settled. Equal on square-pixel sources, and on anamorphic content the
        // gap is exactly what a host laying out against `sourceVideoWidth` would have got wrong.
        if let size = observedDisplaySize {
            print("display size: \(Int(size.width))x\(Int(size.height)) "
                  + "(coded \(observedCodedSize.0)x\(observedCodedSize.1))")
        } else {
            print("display size: never published (not the software path, or no frame built)")
        }
    }
    if !finalSubtitleTracks.isEmpty {
        let listed = finalSubtitleTracks
            .map { "#\($0.id) \($0.name)(\($0.language ?? "?"))\($0.isExternal ? "*" : "")" }
            .joined(separator: ", ")
        print("subtitle tracks (* = external): \(listed)")
        print("active subtitle: \(finalActiveSubtitle.map(String.init) ?? "none")")
    }
    print("settled \(settledSource)")
    let readerBytes = SourceReaderByteLedger.shared.snapshot()
    print("bytes: " + (readerBytes.isEmpty ? "none" : readerBytes.keys.sorted().map { label in
        let c = readerBytes[label]!
        return "\(label)=\(c.network)" + (c.store > 0 ? " \(label).store=\(c.store)" : "")
    }.joined(separator: " ")) + " network=\(SourceReaderByteLedger.shared.totalNetworkBytes)"
        + " store=\(SourceReaderByteLedger.shared.totalStoreBytes)")
    print("audio tracks: \(settledAudio.isEmpty ? "none" : settledAudio) active=\(settledActiveAudio.map(String.init) ?? "none")")
    print("final t=\(String(format: "%.2f", finalTime))s state=\(String(describing: endState)) cues=\(cueCount)")
    let closingWindow = await MainActor.run { lastCues }
    print("WINDOW \(closingWindow.count) cues in the last published window")
    for cue in closingWindow {
        print(String(format: "  HELD #%d %.2f-%.2f", cue.id, cue.startTime, cue.endTime))
    }
    if case .error(let message) = endState {
        print("VERDICT: session ended in error: \(message)")
        return 2
    }
    if hostCalls.contains("still") {
        print("#544 scrub stills: \(stillHits) of \(stillAttempts) hit")
        if stillAttempts == 0 {
            print("VERDICT: #544 drill inconclusive (session ended before the first still tick)")
            return 5
        }
        if stillHits == 0 {
            print("VERDICT: #544 reproduced (the live scrub preview has no frame to show)")
            return 6
        }
    }
    if hostCalls.contains("ratehold") {
        let observed = rateHoldAfterResume
        print(String(format: "#436 rate hold: requested %.2f, transport reported %.2f after the resume",
                     Issue436RateHold.rate, observed ?? -1))
        guard let observed else {
            print("VERDICT: #436 drill inconclusive (session ended before the resume tick)")
            return 5
        }
        if abs(observed - Issue436RateHold.rate) > 0.01 {
            print("VERDICT: #436 reproduced (the resume discarded the rate)")
            return 4
        }
        if let atEnd = rateHoldAtEnd, abs(atEnd - Issue436RateHold.rate) > 0.01 {
            print(String(format: "VERDICT: #436 held across the resume but lost later (%.2f at the last tick); "
                         + "a rebuild in between dropped it", atEnd))
            return 4
        }
    }
    if hostCalls.contains("pausereload") || hostCalls.contains("playreload")
        || hostCalls.contains("extplayreload") {
        guard let after = recoveryReloadClockAfter, let atEnd = recoveryReloadClockAtEnd else {
            print("VERDICT: AE#626 drill inconclusive (run it for at least 20 s)")
            return 5
        }
        let moved = atEnd - after
        print(String(format: "AE#626 after the reload: %.2f, at the last tick %.2f (%+.2f s), state=%@",
                     after, atEnd, moved, String(describing: endState)))
        if hostCalls.contains("pausereload"), moved > 0.25 {
            print("VERDICT: AE#626 reproduced (the reload of a paused session played it)")
            return 4
        }
        if hostCalls.contains("playreload") || hostCalls.contains("extplayreload"), moved <= 0.25 {
            print("VERDICT: AE#626 regression (the reload of a playing session came back stopped)")
            return 4
        }
    }
    if hostCalls.contains("stallclock") {
        guard stallClockStalled, let atStall = stallClockAtStall,
              let beforeResume = stallClockBeforeResume, let atEnd = stallClockAtEnd else {
            print("VERDICT: AE#549 drill inconclusive (no renderer clock to stall, "
                  + "or the session ended before the resume)")
            return 5
        }
        print(String(format: "AE#549 stalled clock: %.2f at the stall, %.2f before the resume, %.2f at the last tick",
                     atStall, beforeResume, atEnd))
        if beforeResume > atStall + 0.25 {
            print("VERDICT: AE#549 drill inconclusive (the clock kept running through the stall)")
            return 5
        }
        if atEnd <= beforeResume + 0.25 {
            print("VERDICT: AE#549 reproduced (play() could not restart a clock the host did not stop)")
            return 4
        }
    }
    if hostCalls.contains("rescrub") {
        print("rescrub drill: \(rescrubVerdict ?? "not run (session ended before tick 8)")")
        if rescrubVerdict?.hasPrefix("FAIL") == true {
            print("VERDICT: the session never played on from the second seek's target")
            return 4
        }
        if rescrubVerdict == nil || rescrubVerdict?.hasPrefix("INCONCLUSIVE") == true {
            print("VERDICT: rescrub drill did not run (no duration and no --seek-pattern, or the session ended first)")
            return 5
        }
    }
    if hostCalls.contains("overlapseek") {
        print("#292 seek-window drills:")
        for verdict in overlapVerdicts { print("  \(verdict)") }
        if overlapVerdicts.isEmpty { print("  not run (session ended before tick 8)") }
        if overlapVerdicts.contains(where: { $0.hasPrefix("FAIL") }) {
            print("VERDICT: #292 reproduced (the seek window swallowed a transport call)")
            return 4
        }
        if overlapVerdicts.isEmpty || overlapVerdicts.contains(where: { $0.hasPrefix("INCONCLUSIVE") }) {
            print("VERDICT: #292 drill inconclusive; widen the reposition window (--throttle-kbps, remote source)")
            return 5
        }
    }
    if let resumeAnchor, let resumeLowest, resumeLowest < resumeAnchor - 1.0 {
        print(String(format: "VERDICT: resume clock fell behind its anchor (loaded at %.2fs, read %.2fs); "
                     + "the first sample re-anchored the session backwards", resumeAnchor, resumeLowest))
        return 2
    }
    // A mount held paused with nothing to start it is meant to stand still (the AE#724 paused-only arm).
    let clockShouldRun = !pausedMount || hostCalls.contains("play")
    if clockShouldRun, clockAdvance <= 3.0 {
        if let audioSwitch {
            // #337: the wedge signature. state stays .playing with a first frame on screen, so the
            // only thing that separates it from a healthy session is this clock.
            print("VERDICT: clock never left \(String(format: "%.2f", finalTime))s after "
                  + "selectAudioTrack(index: \(audioSwitch.index)) at +\(audioSwitch.delayMilliseconds) ms "
                  + "(state=\(String(describing: endState))); the rebuilt session never armed its clock")
            return 2
        }
        print("VERDICT: clock did not advance (t=\(String(format: "%.2f", finalTime))s, "
              + "ran \(String(format: "%.2f", clockAdvance))s); transport stalled after load")
        return 2
    }
    // #938: an init.mp4 the decoder cannot start from plays audio with a running clock and never
    // presents a frame, which every check above passes.
    if clockShouldRun, sawNativeVideo, !sawFirstFrame {
        print("VERDICT: clock advanced \(String(format: "%.2f", clockAdvance))s but no video frame "
              + "ever became ready for display (black picture)")
        return 2
    }
    if let audioSwitch {
        print("audio switch: index=\(audioSwitch.index) at +\(audioSwitch.delayMilliseconds) ms, "
              + "clock reached \(String(format: "%.2f", finalTime))s")
    }
    if subsPick != nil && !subsSelected {
        print("VERDICT: playback OK but requested subtitle track was never found")
        return 3
    }
    if subsPick != nil && cueCount == 0 {
        print("VERDICT: playback OK, subtitle track selected, but no cues arrived")
        return 3
    }
    // AE#560: same shape as the subtitle verdicts above. A requested capability that produces
    // nothing is a failure the harness can check, not a green run someone has to read the log for.
    if recordingRefused {
        print("VERDICT: playback OK but the requested recording was refused")
        return 3
    }
    if let record {
        switch recordingState {
        case .failed(let failure):
            print("VERDICT: playback OK but the recording failed: \(failure)")
            return 3
        case .ended, .recording, .idle:
            let bytes = (try? FileManager.default
                .attributesOfItem(atPath: record.path)[.size] as? Int64) ?? nil
            guard let bytes, bytes > 0 else {
                print("VERDICT: playback OK but the recording produced no bytes")
                return 3
            }
            print("recording: \(bytes) B at \(record.path)")
        }
    }
    #if canImport(AppKit)
    _ = surfaceWindow
    _ = surfaceView
    #endif
    print("VERDICT: OK")
    return 0
}


/// #436: reading the rate back off the transport, whichever one is serving. The native paths run an
/// AVPlayer; the software paths run their own synchronizer, and its timebase is the only place their
/// effective rate exists. Neither is a value the engine caches, which is what makes the drill's
/// answer worth having.
enum Issue436RateHold {
    static let rate: Float = 1.5

    @MainActor
    static func observedRate(_ engine: AetherEngine) -> Float {
        if let player = engine.currentAVPlayer { return player.rate }
        if let timebase = engine.softwarePresentationTimebase {
            return Float(CMTimebaseGetRate(timebase))
        }
        return -1
    }
}

/// Sodalite#156: what the item's legible media selection actually holds right now.
///
/// This is the observable the native rendition path never had from the CLI. `nativeSubtitleTracks`
/// and `activeSubtitleTrackIndex` say what the ENGINE thinks; the legible selection is what an
/// AVPlayer, and therefore an AirPlay receiver, renders. Those two came apart in the field report:
/// the readers had been cancelled while the receiver was still fetching the rendition it had been
/// handed, which is a caption box with nothing in it.
@MainActor
private func reportLegibleSelection(_ engine: AetherEngine, _ label: String) async {
    guard let item = engine.currentAVPlayer?.currentItem else {
        print("  LEGIBLE \(label): no item")
        return
    }
    guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else {
        print("  LEGIBLE \(label): no legible group")
        return
    }
    let selection = item.currentMediaSelection.selectedMediaOption(in: group)
    let name = selection.map { $0.displayName } ?? "none"
    print("  LEGIBLE \(label): selected=\(name) options=\(group.options.count) "
          + "engineActive=\(engine.activeSubtitleTrackIndex.map(String.init) ?? "nil")")
}

/// Sodalite#156 round 2: what the RECEIVER would actually get, which is not the same question as
/// whether a selection is held.
///
/// The first version of this harness asked `currentMediaSelection` and called a run green when it
/// read back the language the host picked. On the device the same transition produced a caption box
/// with no text in it, so the selection was held and the payload behind it was empty. AVKit fetches
/// the whole forward window in one burst at selection and never re-fetches a segment it already has,
/// which makes the payload at that instant the only thing that matters.
///
/// So this fetches the served WebVTT the way a receiver does: master -> the selected rendition's
/// media playlist -> the segments covering the playhead, and counts CUE TEXT, not segments.
private enum Self_VTT {}
extension AetherEngine {
    /// `HH:MM:SS.mmm` or `MM:SS.mmm` as seconds.
    static func vttSeconds(_ s: String) -> Double? {
        let parts = s.split(separator: ":").map(String.init)
        guard !parts.isEmpty, let last = Double(parts.last!) else { return nil }
        var total = last
        if parts.count >= 2 { total += (Double(parts[parts.count - 2]) ?? 0) * 60 }
        if parts.count >= 3 { total += (Double(parts[parts.count - 3]) ?? 0) * 3600 }
        return total
    }
}

@MainActor
private func reportServedVTT(_ engine: AetherEngine, _ label: String, around playhead: Double,
                             sessionStart: Double) async {
    guard let item = engine.currentAVPlayerItem,
          let asset = item.asset as? AVURLAsset else {
        print("  VTT \(label): no item")
        return
    }
    let master = asset.url
    func get(_ url: URL) async -> String? {
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    guard let masterBody = await get(master) else {
        print("  VTT \(label): master unreachable at \(master.absoluteString)")
        return
    }
    // The rendition AVPlayer is on, named by the legible selection so the harness follows the same
    // pick the receiver does rather than guessing an ordinal.
    var wantedName: String?
    if let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) {
        wantedName = item.currentMediaSelection.selectedMediaOption(in: group)?.displayName
    }
    let renditions: [(name: String, uri: String)] = masterBody
        .split(separator: "\n")
        .filter { $0.hasPrefix("#EXT-X-MEDIA:TYPE=SUBTITLES") }
        .compactMap { line in
            func field(_ key: String) -> String? {
                guard let r = line.range(of: "\(key)=\"") else { return nil }
                let rest = line[r.upperBound...]
                guard let end = rest.firstIndex(of: "\"") else { return nil }
                return String(rest[..<end])
            }
            guard let name = field("NAME"), let uri = field("URI") else { return nil }
            return (name, uri)
        }
    guard let pick = renditions.first(where: { $0.name == wantedName }) ?? renditions.first else {
        print("  VTT \(label): no SUBTITLES rendition in the master")
        return
    }
    guard let media = await get(master.deletingLastPathComponent().appendingPathComponent(pick.uri)) else {
        print("  VTT \(label): \(pick.uri) unreachable")
        return
    }
    // Walk EXTINF rather than assuming a uniform grid. A source with irregular keyframes (scene cuts,
    // which is most real content) has segments of unequal length, and the reporter's log shows exactly
    // that: `planSource` and `sourceStart` 1.96 s apart on every segment. Dividing the playhead by a
    // nominal 4 s picked nothing there, and a harness that checks zero segments reports a clean run.
    var offsets: [(name: String, start: Double)] = []
    var acc = 0.0
    var pending: Double?
    for line in media.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("#EXTINF:") {
            pending = Double(line.dropFirst(8).split(separator: ",").first ?? "") ?? 0
        } else if line.hasSuffix(".vtt") {
            offsets.append((String(line), acc))
            acc += pending ?? 0
            pending = nil
        }
    }
    // The playlist is the WHOLE VOD from segment 0, not a window around the mount, so the accumulated
    // EXTINF is absolute item time and the playhead is read directly. Subtracting the session start
    // here picked `subs_0_2.vtt`, eight seconds into the film, and reported it empty, which is true
    // and says nothing: a harness that checks the wrong segments fails the same way it would succeed.
    let relative = max(0, playhead)
    let startIndex = offsets.lastIndex(where: { $0.start <= relative }) ?? 0
    var checked = 0, nonEmpty = 0, cues = 0, misplaced = 0
    var firstMismatch: String?
    for (name, start) in offsets[startIndex...] where checked < 8 {
        checked += 1
        guard let body = await get(master.deletingLastPathComponent().appendingPathComponent(name)) else { continue }
        // A cue is a timestamp line plus text under it; counting "-->" counts cues without parsing.
        let c = body.components(separatedBy: "-->").count - 1
        cues += c
        if c > 0 { nonEmpty += 1 }
        // Sodalite#156: a POPULATED segment whose cues sit outside the window the playlist declares for
        // it is as invisible as an empty one, and it reads identically in every count above. The device
        // capture ruled the empty case out (nothing served empty, 22 segments fetched, still a blank
        // box), and irregular keyframes make segments as much as 7.5 s long against a nominal 4, so the
        // declared window and the cue times are exactly the pair worth comparing.
        let end = offsets.first(where: { $0.start > start })?.start ?? (start + 4)
        for line in body.split(separator: "\n") where line.contains("-->") {
            let parts = line.split(separator: " ")
            guard let t = parts.first.map(String.init), let cueStart = AetherEngine.vttSeconds(t) else { continue }
            if cueStart < start - 1 || cueStart > end + 1 {
                misplaced += 1
                if firstMismatch == nil {
                    firstMismatch = String(format: "%@ declares [%.1f,%.1f) but carries a cue at %.1f",
                                           name, start, end, cueStart)
                }
            }
            break
        }
    }
    print("  VTT \(label): rendition=\(pick.name) segments=\(checked) nonEmpty=\(nonEmpty) cues=\(cues)"
          + (misplaced > 0 ? " MISPLACED=\(misplaced) \(firstMismatch ?? "")" : "")
          + " picked=\(offsets[startIndex...].prefix(2).map(\.name).joined(separator: ",")) "
          + "of=\(offsets.count) relative=\(String(format: "%.1f", relative)) playhead=\(String(format: "%.1f", playhead))"
          + (checked > 0 && nonEmpty == 0 ? "   <- a caption box with nothing in it" : ""))
}

/// AE#1031: `--subtitle-offset-reach` sets both directions, `--subtitle-delay-reach` and
/// `--subtitle-advance-reach` override one each.
struct SubtitleReachRequest {
    var offset: Double?
    var delay: Double?
    var advance: Double?

    var isSet: Bool { offset != nil || delay != nil || advance != nil }

    @MainActor
    func apply(to engine: AetherEngine) {
        if let offset { engine.maximumSubtitleOffsetSeconds = offset }
        if let delay { engine.maximumSubtitleDelaySeconds = delay }
        if let advance { engine.maximumSubtitleAdvanceSeconds = advance }
    }
}

/// One recognition on a blank image, so Vision's model is compiled before the session needs it.
private func warmUpTextRecognition() {
    guard let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return }
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
    guard let image = ctx.makeImage() else { return }
    let began = Date()
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    try? VNImageRequestHandler(cgImage: image).perform([request])
    print("  OCR warm-up: Vision text recognition ready after \(String(format: "%.2f", Date().timeIntervalSince(began))) s")
}

private let liveReopenCounter = OSAllocatedUnfairLock(initialState: 0)

/// AE#1100: `url` with the query parameter `name` set to a value no earlier open used.
func liveReopenURL(_ url: URL, freshening name: String) -> URL? {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    let n = liveReopenCounter.withLock { value -> Int in value += 1; return value }
    var items = parts.queryItems ?? []
    let base = items.first(where: { $0.name == name })?.value ?? ""
    items.removeAll { $0.name == name }
    items.append(URLQueryItem(name: name, value: "\(base)r\(n)"))
    parts.queryItems = items
    print("  LIVEREOPEN \(name) -> \(base)r\(n)")
    return parts.url
}

/// AE#1109: `play --forward-buffer-segments N --session-cache-mb N`, kept out of the long parameter
/// list because only the prefetch repro reads them.
enum PlayCacheOverrides {
    nonisolated(unsafe) static var forwardBufferSegments: Int?
    nonisolated(unsafe) static var sessionCacheByteBudget: Int?
}

/// The VOD start and seek levers of `LoadOptions`, for an A/B against a throttled origin. Out of the
/// parameter list for the same reason as `PlayCacheOverrides`.
enum PlayStartOverrides {
    nonisolated(unsafe) static var vodSegmentDuration: Double?
    nonisolated(unsafe) static var vodStartsPromptly = false
    nonisolated(unsafe) static var sourceTailPrefetchBytes: Int?
    nonisolated(unsafe) static var boundsResumedHeadFetch = false
    nonisolated(unsafe) static var sharesSourceBytes = false
    nonisolated(unsafe) static var sourceByteStoreMemoryBytes: Int?
    nonisolated(unsafe) static var prefersHLSIngest = false
    nonisolated(unsafe) static var hlsIngestTimestampOrigin: Double?

    static func apply(to options: inout LoadOptions) {
        options.vodSegmentDuration = vodSegmentDuration
        options.vodStartsPromptly = vodStartsPromptly
        options.sourceTailPrefetchBytes = sourceTailPrefetchBytes
        options.boundsResumedHeadFetch = boundsResumedHeadFetch
        options.sharesSourceBytes = sharesSourceBytes
        options.sourceByteStoreMemoryBytes = sourceByteStoreMemoryBytes
        options.prefersHLSIngest = prefersHLSIngest
        options.hlsIngestTimestampOrigin = hlsIngestTimestampOrigin
    }
}
