import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import VideoToolbox

/// Where `AetherEngine.captureDisplayedFrame()` took its picture from.
public enum FrameCaptureRoute: String, Sendable {
    /// Read back from the video host: the frame on screen when the call ran.
    case displayed
    /// Decoded again at the playhead, from the session's resident segment (native) or a second
    /// reader of the source (software). Frame-accurate, but not a readback of the screen.
    case decoded
}

/// Which way `AetherEngine.captureDisplayedFrame(_:)` may take its picture (AE#1499).
public enum FrameCapturePolicy: Sendable {
    /// Read the frame off the screen where that works, decode it otherwise.
    case screenFirst
    /// Only decode the frame at the playhead again. Nothing is attached to the player and nothing is
    /// read from the renderer, so the picture on screen is not touched. nil when it cannot be decoded.
    case decodedOnly
}

/// What `AetherEngine.captureDisplayedFrame(_:output:)` makes of the frame (AE#1554).
public enum FrameCaptureOutput: Sendable {
    /// `CapturedFrame.image`, and the frame in its own depth and colour as `CapturedFrame.pixelBuffer`.
    case imageAndPixelBuffer
    /// Only `CapturedFrame.image`, the same one. `pixelBuffer` is nil. On the `.decoded` route it is not
    /// made at all, which saves a Dolby Vision Profile 5 frame its second conversion.
    case imageOnly
}

/// A full-resolution capture of the current frame (AE#1318).
public struct CapturedFrame: @unchecked Sendable {
    /// The picture at source resolution in sRGB, 8 bits per channel. An HDR frame is tone-mapped
    /// by CoreGraphics. A non-square-pixel source is drawn at its display aspect, so the width is
    /// the coded width and the height follows the pixel aspect.
    public let image: CGImage
    /// The decoded frame at source size, 4:2:0 in 8 or 10 bits, in its own colour space, with its colour
    /// attachments. Read-only: the renderer or the player may still hold the same surface.
    ///
    /// Dolby Vision comes as its base layer (HDR10, HLG, or SDR for Profile 8.2 and 9), without the
    /// RPU's per-frame mapping, and Profile 5 / AV1 Profile 10.0 is reshaped to 10-bit BT.2020 PQ. nil when
    /// no buffer could be made for the frame, `image` is all there is then, and with `.imageOnly`.
    public let pixelBuffer: CVPixelBuffer?
    public let route: FrameCaptureRoute
}

extension AetherEngine {

    /// How long the native readback waits for an output to vend. A paused item answers in about
    /// 20 ms and a playing one in about 300 ms (measured for AE#711); past that the output is one
    /// that vends nothing (AirPlay, some macOS apps) and the decode takes over.
    nonisolated static let frameCaptureNativeWait: Duration = .milliseconds(500)

    /// The frame on screen at source resolution, for a screenshot (AE#1318).
    ///
    /// Pause first for the exact frame. Paused, both paths read the frame the screen shows: the
    /// native path through an `AVPlayerItemVideoOutput` attached for the read, the software path
    /// from its renderer. Playing, the native read still returns the frame current at the read,
    /// and the software path falls back to decoding the frame at the playhead again, as it does
    /// while its upscaler runs, whose frames are display-sized.
    ///
    /// Dolby Vision on the native path is always decoded from the resident segment. Attaching an
    /// output switches the layer's Dolby Vision processing off, and a Profile 5 base layer is no
    /// picture without its RPU (reshaped only in a build with the `DolbyVisionStillReshaping`
    /// trait). nil when nothing is loaded, the session changed during the read, or no route had a
    /// frame: a live session whose screen cannot be read, a source that allows no second reader, or a
    /// native Dolby Vision title in its first second, before its first segment is written whole.
    ///
    /// Attaching the output can flash the picture on some devices (AE#1499, an iPhone 12 Pro Max).
    /// `.decodedOnly` never attaches one: it takes the route Dolby Vision takes for every title.
    ///
    /// A host that only saves the sRGB picture passes `.imageOnly` for `output`.
    public func captureDisplayedFrame(_ policy: FrameCapturePolicy = .screenFirst,
                                      output: FrameCaptureOutput = .imageAndPixelBuffer) async -> CapturedFrame? {
        let generation = loadGeneration
        if let host = nativeHost {
            // The source's format, not the published badge: `videoFormat` follows the display
            // handshake and still read SDR for a Dolby Vision title right after its first frame.
            // An HDR10+ source served as Dolby Vision (`convertsHDR10PlusToDolbyVision`) counts as one.
            let servedFormat = dolbyVisionConversion == nil ? sourceVideoFormat : .dolbyVision
            if Self.frameCaptureReadsNativeOutput(policy: policy, videoFormat: servedFormat,
                                                  externalPlaybackActive: Self.externalPlaybackActive(host)),
               let buffer = await host.captureDisplayedFrame(timeout: Self.frameCaptureNativeWait) {
                let captured = await Self.capturedFrameOffMain(UncheckedSendable(buffer), format: nil, copies: false, output: output)
                guard generation == loadGeneration, nativeHost === host else { return nil }
                if let captured { return captured }
            }
            guard generation == loadGeneration, nativeHost === host else { return nil }
            return await nativeSegmentCapture(itemSeconds: host.avPlayer.currentTime().seconds,
                                              generation: generation, output: output)
        }
        if let host = softwareHost {
            if policy == .screenFirst,
               !Self.heldPictureNeedsReshaping(videoFormat: sourceVideoFormat, dolbyVisionProfile: sourceDVProfile),
               let shown = host.capturableShownFrame() {
                let captured = await Self.capturedFrameOffMain(UncheckedSendable(shown.frame),
                                                               format: shown.format, copies: true, output: output)
                guard generation == loadGeneration, softwareHost === host else { return nil }
                if let captured { return captured }
            }
            return await softwareDecodedCapture(host: host, generation: generation, output: output)
        }
        return nil
    }

    /// False where the output read cannot or must not run: Dolby Vision (see
    /// `captureDisplayedFrame`) and external playback, where the item renders on the receiver.
    nonisolated static func frameCaptureReadsNativeOutput(policy: FrameCapturePolicy = .screenFirst,
                                                          videoFormat: VideoFormat,
                                                          externalPlaybackActive: Bool) -> Bool {
        policy == .screenFirst && videoFormat != .dolbyVision && !externalPlaybackActive
    }

    /// A 4K frame's copy, tone map and draw take tens of milliseconds, too long for the main actor
    /// while video plays. The buffers cross in a box: nothing writes to them meanwhile. `copies`
    /// first takes the frame out of the renderer's pool (`detachedCopy`).
    nonisolated static func capturedFrameOffMain(_ shown: UncheckedSendable<CVPixelBuffer>,
                                                 format: CMFormatDescription?,
                                                 copies: Bool,
                                                 output: FrameCaptureOutput = .imageAndPixelBuffer) async -> CapturedFrame? {
        await BlockingWork.detached(priority: .userInitiated) {
            let frame = copies ? detachedCopy(of: shown.value, format: format) : shown.value
            return UncheckedSendable(frame.flatMap { capturedFrame(displayed: $0, output: output) })
        }.value.value
    }

    nonisolated static func capturedFrame(displayed buffer: CVPixelBuffer,
                                          output: FrameCaptureOutput = .imageAndPixelBuffer) -> CapturedFrame? {
        guard let image = SoftwareStillExtractor.image(from: buffer, maxWidth: CVPixelBufferGetWidth(buffer)) else {
            return nil
        }
        return CapturedFrame(image: image, pixelBuffer: output == .imageOnly ? nil : buffer, route: .displayed)
    }

    /// The frame under the native playhead, decoded out of the segment the session already holds,
    /// so no second connection opens. VOD only: a live session's segments sit on another axis.
    private func nativeSegmentCapture(itemSeconds: Double, generation: UInt64,
                                      output: FrameCaptureOutput) async -> CapturedFrame? {
        guard !isLive, itemSeconds.isFinite, let session = nativeVideoSession, session.yieldsStills else {
            EngineLog.emit("[FrameCapture] native: no decode (live, no session or no stills)", category: .engine)
            return nil
        }
        let source = await BlockingWork.detached(priority: .userInitiated) { [session] in
            session.scrubThumbnailSource(atSeconds: itemSeconds)
        }.value
        guard let source, generation == loadGeneration, let reader = source.makeReader() else {
            EngineLog.emit("[FrameCapture] native: no resident segment at \(String(format: "%.3f", itemSeconds))s",
                           category: .engine)
            return nil
        }
        let extractor = sessionVideoTranscodeCodec == nil
            ? FrameExtractor(screenshotReader: reader, formatHint: "mp4")
            // The producer decodes this one in software for an AirPlay receiver, so the screenshot stands back.
            : FrameExtractor(reader: reader, formatHint: "mp4")
        let offset = max(0, itemSeconds - source.startSeconds)
        let captured = await Self.boundedDecode(on: extractor) {
            await $0.capture(.afterFirstFrame(offset), withBuffer: output != .imageOnly)
        }
        guard let captured, generation == loadGeneration else {
            EngineLog.emit("[FrameCapture] native: segment \(source.segmentIndex) decoded no frame", category: .engine)
            return nil
        }
        return CapturedFrame(image: captured.image, pixelBuffer: captured.pixelBuffer, route: .decoded)
    }

    /// The frame under the software playhead from a second reader of the source, on the source
    /// axis `seek(to:)` lands on. Not for live, whose source has no stable position to reopen at.
    private func softwareDecodedCapture(host: SoftwarePlaybackHost, generation: UInt64,
                                        output: FrameCaptureOutput) async -> CapturedFrame? {
        guard !isLive, let extractor = makeFrameExtractor() else { return nil }
        let source = host.sourceSeconds(forSession: currentTime)
        let captured = await Self.boundedDecode(on: extractor) {
            await $0.capture(.source(source), withBuffer: output != .imageOnly)
        }
        guard let captured, generation == loadGeneration else {
            EngineLog.emit("[FrameCapture] software: no frame decoded at \(String(format: "%.3f", source))s", category: .engine)
            return nil
        }
        return CapturedFrame(image: captured.image, pixelBuffer: captured.pixelBuffer, route: .decoded)
    }

    /// The longest a decode route runs before the capture gives up. A 4K frame decodes
    /// from its keyframe on the CPU, which takes seconds on an older device, and a second reader of a slow origin needs its open; a hung one must not leave the host waiting.
    nonisolated static let frameCaptureDecodeBudgetSeconds: Double = 10

    /// Runs `decode` on `extractor` for at most `frameCaptureDecodeBudgetSeconds`, then shuts the
    /// extractor down. A task group would wait for a decode that ignores cancellation (a blocked read,
    /// a CPU reshape), so the two race through one continuation and the loser is left to finish alone.
    /// The decode runs off the cooperative pool (`BlockingWork`): one that blocks its thread there kept
    /// the budget's own timer from running, and on a one-thread pool it gave up after 3.1 s, not 0.05.
    nonisolated static func boundedDecode(on extractor: FrameExtractor,
                                          budgetSeconds: Double = frameCaptureDecodeBudgetSeconds,
                                          _ decode: @escaping @Sendable (FrameExtractor) async -> DecodedCapture?) async -> DecodedCapture? {
        let race = FrameCaptureRace()
        let result: (capture: DecodedCapture?, finished: Bool) = await withCheckedContinuation { continuation in
            race.arm(continuation)
            let work = BlockingWork.detached(priority: .userInitiated) {
                let capture = await decode(extractor)
                race.finish((capture, true))
            }
            Task {
                try? await Task.sleep(for: .seconds(budgetSeconds))
                if race.finish((nil, false)) { work.cancel() }
            }
        }
        if result.finished {
            await extractor.shutdown()
        } else {
            EngineLog.emit("[FrameCapture] decode gave up after \(budgetSeconds)s", category: .engine)
            Task { await extractor.shutdown() }
        }
        return result.capture
    }

    /// An owned copy of a frame the renderer read back, with the colour and aspect of `format`
    /// wherever the readback has none. The readback drops the buffer's attachments, and without
    /// them a PQ frame would be read as BT.709. `format` is the description the frame itself was
    /// enqueued with, so a paused SDR frame next to an HDR10 one already queued keeps its own colour.
    /// The surface also goes back to the decoder's pool, so the host gets one the pool does not own.
    nonisolated static func detachedCopy(of shown: CVPixelBuffer, format: CMFormatDescription?) -> CVPixelBuffer? {
        var copy: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()]
        guard CVPixelBufferCreate(kCFAllocatorDefault, CVPixelBufferGetWidth(shown), CVPixelBufferGetHeight(shown),
                                  CVPixelBufferGetPixelFormatType(shown), attributes as CFDictionary,
                                  &copy) == kCVReturnSuccess, let copy else { return nil }
        var session: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr,
              let session else { return nil }
        defer { VTPixelTransferSessionInvalidate(session) }
        guard VTPixelTransferSessionTransferImage(session, from: shown, to: copy) == noErr else { return nil }
        // The CoreMedia extension keys for colour and aspect are the CoreVideo attachment keys.
        for key in frameCaptureAttachmentKeys {
            let value = CVBufferCopyAttachment(shown, key, nil)
                ?? format.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) }
            if let value { CVBufferSetAttachment(copy, key, value, .shouldPropagate) }
        }
        return copy
    }

    nonisolated static var frameCaptureAttachmentKeys: [CFString] { [
        kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey,
        kCVImageBufferPixelAspectRatioKey, kCVImageBufferChromaLocationTopFieldKey,
        kCVImageBufferMasteringDisplayColorVolumeKey, kCVImageBufferContentLightLevelInfoKey,
    ] }
}

/// Resumes the capture's continuation once, with whichever of decode and budget comes first.
private final class FrameCaptureRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(capture: DecodedCapture?, finished: Bool), Never>?

    func arm(_ continuation: CheckedContinuation<(capture: DecodedCapture?, finished: Bool), Never>) {
        lock.lock(); self.continuation = continuation; lock.unlock()
    }

    /// True for the call that resumed the continuation.
    @discardableResult
    func finish(_ result: (capture: DecodedCapture?, finished: Bool)) -> Bool {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: result)
        return pending != nil
    }
}
