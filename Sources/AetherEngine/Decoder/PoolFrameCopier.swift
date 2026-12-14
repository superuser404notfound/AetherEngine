import Foundation
import CoreVideo
import VideoToolbox

/// A frame from FFmpeg's VideoToolbox pool, handed to a GPU stage without the copy into the decoder's own
/// pool, and the copy the stage's pass-through frames take instead.
///
/// The display layer must never get a buffer from FFmpeg's pool: on tvOS the direct video plane wedges on
/// the first one (#107). A stage only reads its input and writes its own pool, so when one follows the
/// decoder the copy is needed only for a frame the stage delivers as decoded. `PipelinedFrameStage` calls
/// `copyIfMarked` on such a frame before it reaches the renderer.
final class PoolFrameCopier: @unchecked Sendable {
    /// Set on a buffer the decoder handed over uncopied. Never propagated, so a stage's output, which
    /// carries its input's attachments, does not inherit it.
    static var markKey: CFString { "AetherEngine.FFmpegPoolFrame" as CFString }

    static func mark(_ buffer: CVPixelBuffer) {
        CVBufferSetAttachment(buffer, markKey, kCFBooleanTrue, .shouldNotPropagate)
    }

    static func isMarked(_ buffer: CVPixelBuffer) -> Bool {
        CVBufferCopyAttachment(buffer, markKey, nil) != nil
    }

    /// What keeps a handed-over buffer from being reused while the stage still reads it, keyed by the
    /// buffer. A deinterlace graph frame comes from FFmpeg's `AVBufferPool`, which hands its buffer to the
    /// next field once the last `AVFrame` reference is gone, whatever else retains the `CVPixelBuffer`. The
    /// decoder parks a reference to the frame here before delivery; the stage takes it for as long as it
    /// holds the frame. Not an attachment: the frame owns the buffer, so that would be a cycle.
    private static let holdsLock = NSLock()
    nonisolated(unsafe) private static var holds: [UnsafeMutableRawPointer: AnyObject] = [:]

    private static func key(_ buffer: CVPixelBuffer) -> UnsafeMutableRawPointer {
        Unmanaged.passUnretained(buffer).toOpaque()
    }

    static func hold(_ owner: AnyObject, for buffer: CVPixelBuffer) {
        holdsLock.lock(); holds[key(buffer)] = owner; holdsLock.unlock()
    }

    /// The hold parked for `buffer`, removed from the table. The decoder calls it again after delivery,
    /// so a hold nothing took does not outlive the frame's delivery.
    static func takeHold(for buffer: CVPixelBuffer) -> AnyObject? {
        holdsLock.lock(); defer { holdsLock.unlock() }
        return holds.removeValue(forKey: key(buffer))
    }

    /// Holds parked and not yet taken (tests).
    static var parkedHolds: Int { holdsLock.lock(); defer { holdsLock.unlock() }; return holds.count }

    private let lock = NSLock()
    private var session: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolKey: (width: Int, height: Int, format: OSType)?

    /// `buffer` itself unless it carries the mark; then a copy in a pool of the same size and format, with
    /// the decoder pool's attributes. Nil when the copy fails: the caller then shows nothing rather than
    /// a buffer that can wedge the display.
    func copyIfMarked(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        guard Self.isMarked(buffer) else { return buffer }
        lock.lock()
        defer { lock.unlock() }
        if session == nil {
            var created: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &created)
                    == noErr else { return nil }
            session = created
        }
        let key = (width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                   format: CVPixelBufferGetPixelFormatType(buffer))
        if pool == nil || poolKey?.width != key.width || poolKey?.height != key.height || poolKey?.format != key.format {
            pool = Self.makePool(width: key.width, height: key.height, format: key.format)
            poolKey = key
        }
        guard let session, let pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let copy = out,
              VTPixelTransferSessionTransferImage(session, from: buffer, to: copy) == noErr else { return nil }
        CVBufferPropagateAttachments(buffer, copy)
        return copy
    }

    /// The attributes the decoder's own pool has always used, which the display path accepts.
    static func makePool(width: Int, height: Int, format: OSType) -> CVPixelBufferPool? {
        let poolAttrs: NSDictionary = [kCVPixelBufferPoolMinimumBufferCountKey: 6]
        let pbAttrs: NSDictionary = [
            kCVPixelBufferPixelFormatTypeKey: format,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs, pbAttrs, &pool)
        return pool
    }
}
