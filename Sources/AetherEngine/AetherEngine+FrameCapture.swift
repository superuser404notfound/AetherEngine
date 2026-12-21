import Foundation
import CoreGraphics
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

/// A full-resolution capture of the current frame (AE#1318).
public struct CapturedFrame: @unchecked Sendable {
    /// The picture at source resolution in sRGB, 8 bits per channel. An HDR frame is tone-mapped
    /// by CoreGraphics. A non-square-pixel source is drawn at its display aspect, so the width is
    /// the coded width and the height follows the pixel aspect.
    public let image: CGImage
    /// The decoded frame itself, in its own pixel format and colour space, with its colour
    /// attachments. nil on the `.decoded` route, whose frame is gone once the image is drawn.
    /// Read-only: the renderer or the player may still hold the same surface.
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
    /// and the software path falls back to decoding the frame at the playhead again.
    ///
    /// Dolby Vision on the native path is always decoded from the resident segment. Attaching an
    /// output switches the layer's Dolby Vision processing off, and a Profile 5 base layer is no
    /// picture without its RPU (reshaped only in a build with the `DolbyVisionStillReshaping`
    /// trait). nil when nothing is loaded, the session changed during the read, or no route had a
    /// frame: a live session whose screen cannot be read, a source that allows no second reader, or a
    /// native Dolby Vision title in its first second, before its first segment is written whole.
    public func captureDisplayedFrame() async -> CapturedFrame? {
        let generation = loadGeneration
        if let host = nativeHost {
            // The source's format, not the published badge: `videoFormat` follows the display
            // handshake and still read SDR for a Dolby Vision title right after its first frame.
            if Self.frameCaptureReadsNativeOutput(videoFormat: sourceVideoFormat,
                                                  externalPlaybackActive: Self.externalPlaybackActive(host)),
               let buffer = await host.captureDisplayedFrame(timeout: Self.frameCaptureNativeWait) {
                guard generation == loadGeneration, nativeHost === host else { return nil }
                return Self.capturedFrame(displayed: buffer)
            }
            guard generation == loadGeneration, nativeHost === host else { return nil }
            return await nativeSegmentCapture(itemSeconds: host.avPlayer.currentTime().seconds,
                                              generation: generation)
        }
        if let host = softwareHost {
            if !Self.heldPictureNeedsReshaping(videoFormat: sourceVideoFormat, dolbyVisionProfile: sourceDVProfile),
               let buffer = host.capturableShownFrame() {
                return Self.capturedFrame(displayed: buffer)
            }
            return await softwareDecodedCapture(host: host, generation: generation)
        }
        return nil
    }

    /// False where the output read cannot or must not run: Dolby Vision (see
    /// `captureDisplayedFrame`) and external playback, where the item renders on the receiver.
    nonisolated static func frameCaptureReadsNativeOutput(videoFormat: VideoFormat,
                                                          externalPlaybackActive: Bool) -> Bool {
        videoFormat != .dolbyVision && !externalPlaybackActive
    }

    nonisolated static func capturedFrame(displayed buffer: CVPixelBuffer) -> CapturedFrame? {
        guard let image = SoftwareStillExtractor.image(from: buffer, maxWidth: CVPixelBufferGetWidth(buffer)) else {
            return nil
        }
        return CapturedFrame(image: image, pixelBuffer: buffer, route: .displayed)
    }

    /// The frame under the native playhead, decoded out of the segment the session already holds,
    /// so no second connection opens. VOD only: a live session's segments sit on another axis.
    private func nativeSegmentCapture(itemSeconds: Double, generation: UInt64) async -> CapturedFrame? {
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
        let extractor = FrameExtractor(reader: reader, formatHint: "mp4")
        let image = await extractor.snapshot(afterFirstFrameBy: max(0, itemSeconds - source.startSeconds))
        await extractor.shutdown()
        guard let image, generation == loadGeneration else {
            EngineLog.emit("[FrameCapture] native: segment \(source.segmentIndex) decoded no frame", category: .engine)
            return nil
        }
        return CapturedFrame(image: image, pixelBuffer: nil, route: .decoded)
    }

    /// The frame under the software playhead from a second reader of the source, on the source
    /// axis `seek(to:)` lands on. Not for live, whose source has no stable position to reopen at.
    private func softwareDecodedCapture(host: SoftwarePlaybackHost, generation: UInt64) async -> CapturedFrame? {
        guard !isLive, let extractor = makeFrameExtractor() else { return nil }
        let image = await extractor.snapshot(at: host.sourceSeconds(forSession: currentTime))
        await extractor.shutdown()
        guard let image, generation == loadGeneration else { return nil }
        return CapturedFrame(image: image, pixelBuffer: nil, route: .decoded)
    }

    /// An owned copy of a frame the renderer read back, with the colour and aspect attachments of
    /// `reference` where the readback has none. The readback drops the buffer's attachments, and
    /// without them a PQ frame would be read as BT.709. Its surface also goes back to the decoder's
    /// pool, so a buffer handed to the host has to be one the pool does not own.
    nonisolated static func detachedCopy(of shown: CVPixelBuffer, attachmentsFrom reference: CVPixelBuffer?) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(shown)
        let height = CVPixelBufferGetHeight(shown)
        let format = CVPixelBufferGetPixelFormatType(shown)
        var copy: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attributes as CFDictionary,
                                  &copy) == kCVReturnSuccess, let copy else { return nil }
        var session: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr,
              let session else { return nil }
        defer { VTPixelTransferSessionInvalidate(session) }
        guard VTPixelTransferSessionTransferImage(session, from: shown, to: copy) == noErr else { return nil }
        if let reference, CVPixelBufferGetWidth(reference) == width, CVPixelBufferGetHeight(reference) == height,
           CVPixelBufferGetPixelFormatType(reference) == format {
            for key in Self.frameCaptureAttachmentKeys
            where CVBufferCopyAttachment(shown, key, nil) == nil {
                if let value = CVBufferCopyAttachment(reference, key, nil) {
                    CVBufferSetAttachment(copy, key, value, .shouldPropagate)
                }
            }
        }
        return copy
    }

    nonisolated static var frameCaptureAttachmentKeys: [CFString] { [
        kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey,
        kCVImageBufferPixelAspectRatioKey, kCVImageBufferChromaLocationTopFieldKey,
        kCVImageBufferMasteringDisplayColorVolumeKey, kCVImageBufferContentLightLevelInfoKey,
    ] }
}
