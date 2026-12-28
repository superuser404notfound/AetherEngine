import Foundation
import CoreMedia

/// AE#395: the axis the renderers and their synchronizer run on, as distinct from the source axis.
///
/// Everything above the renderers (demuxer, decoders, the host's clock reads, subtitle cues, frame
/// times) stays on the source axis. Only the stamps handed to `AVSampleBufferAudioRenderer`,
/// `AVSampleBufferVideoRenderer` and the synchronizer are moved, by `origin`, so `renderer = source -
/// origin`. Measured on a Belkin AirPlay 2 receiver from tvOS 27.0: one capture, offset to start at
/// 0 and 40002 s, played; offset to 50002 s, and at its original 59670 s, it was silent, renderer
/// rendering and clock at 1.00 throughout. The line sits at 2^31 samples of 48 kHz (44739 s), so a
/// live channel whose PTS carries a broadcast clock never reaches that receiver. A Sonos fed the same
/// sessions played all of them, which is why only the renderer stamps move and nothing else.
///
/// The origin latches at the session's first stamp, from whichever of the clock anchor, the first
/// audio buffer and the first video frame comes first, and holds for the whole session: buffers
/// already queued keep the stamps they were given, so it can never move under them.
///
/// A live session that starts below zero (a join just before the 33-bit PTS wrap) is moved as well.
/// `AVSampleBufferDisplayLayer` on a screen does not hold its queue to a length while the stamps are
/// negative: at 25 fps `isReadyForMoreMediaData` let it fill to 5.4 s instead of 0.24 s, and it dropped 58
/// of 156 frames. The same frames from 6 s or 10794 s on lost none (macOS 27.3, 2026-12-28).
///
/// Varispeed bends the axis on top: while it runs, a second of the renderers is `factor` seconds of the source.
final class RendererTimeline: @unchecked Sendable {

    private let lock = NSLock()
    private var _origin: Double?
    private var isLive = false

    /// Set by the software host before the session's first stamp.
    func setLive(_ live: Bool) {
        lock.lock()
        isLive = live
        lock.unlock()
    }

    /// Source seconds the renderers call zero, nil until the first stamp.
    var origin: Double? {
        lock.lock()
        defer { lock.unlock() }
        return _origin
    }

    /// The renderer stamp for a source time, latching the origin on first use. An invalid or
    /// non-numeric time passes through unchanged and latches nothing.
    func rendererTime(forSource time: CMTime) -> CMTime {
        guard time.isNumeric else { return time }
        let offset = latchedOffset(firstSourceSeconds: CMTimeGetSeconds(time))
        return bent(offset == .zero ? time : CMTimeSubtract(time, offset))
    }

    /// The source time for a renderer stamp or clock reading. Never latches: a read before the first
    /// stamp has no origin to apply.
    func sourceTime(forRenderer time: CMTime) -> CMTime {
        let time = held(unbent(time), atRenderer: time.seconds)
        guard time.isNumeric, let origin, origin != 0 else { return time }
        return CMTimeAdd(time, Self.cmTime(origin))
    }

    /// The source time for a renderer stamp in seconds, the counterpart for lines that only log.
    func sourceSeconds(forRenderer seconds: Double) -> Double {
        unbent(seconds) + (origin ?? 0)
    }

    /// Offset to subtract from every stamp in a sample buffer, latching the origin from its first
    /// presentation stamp.
    func offset(latchingFrom sampleBuffer: CMSampleBuffer) -> CMTime {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric else { return origin.map(Self.cmTime) ?? .zero }
        return latchedOffset(firstSourceSeconds: CMTimeGetSeconds(pts))
    }

    private func latchedOffset(firstSourceSeconds seconds: Double) -> CMTime {
        lock.lock()
        let origin: Double
        let latchedNow: Bool
        if let existing = _origin {
            origin = existing
            latchedNow = false
        } else {
            origin = RendererTimelinePolicy.origin(firstSourceSeconds: seconds, isLive: isLive)
            _origin = origin
            latchedNow = true
        }
        lock.unlock()
        if latchedNow, origin != 0 {
            EngineLog.emit(
                "[AudioOutput] AE#395 renderer timeline origin \(String(format: "%.3f", origin))s "
                + "(first stamp \(String(format: "%.3f", seconds))s, renderers start at "
                + "\(String(format: "%.3f", seconds - origin))s)",
                category: .swPlayback)
        }
        return origin == 0 ? .zero : Self.cmTime(origin)
    }

    // MARK: - Varispeed

    /// From `renderer` on, the sound of `unbent` (the renderer time it had without varispeed) plays at
    /// `factor`. One per change of speed, and they join up.
    private struct Bend {
        let renderer: Double
        let unbent: Double
        let factor: Double
    }
    private var bends: [Bend] = []

    /// The varispeed stage stamped the sound of `unbent` at `renderer`, `now` being the clock.
    func bend(at renderer: Double, unbent: Double, factor: Double, now: Double) {
        lock.lock()
        defer { lock.unlock() }
        if bends.isEmpty { bends = [Bend(renderer: 0, unbent: 0, factor: 1)] }
        let played = bends.prefix { $0.renderer <= now }.count
        bends.removeFirst(max(0, played - 1))
        // A second engage throws away queued sound that had already bent the axis ahead of the clock.
        bends.removeAll { $0.renderer > now && $0.renderer >= renderer }
        if let last = bends.last, last.factor == factor,
           abs(last.unbent + (renderer - last.renderer) * factor - unbent) < 0.0005 { return }
        bends.append(Bend(renderer: renderer, unbent: unbent, factor: factor))
    }

    #if DEBUG
    /// The varispeed of the sound that plays at a renderer time.
    func varispeed(atRenderer seconds: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        return bends.last { $0.renderer <= seconds }?.factor ?? 1
    }
    #endif

    /// The queue the bends described is gone.
    func straighten() {
        lock.lock()
        bends.removeAll()
        soundEnd = nil
        lock.unlock()
    }

    /// Where the queued sound ends, unbent. With varispeed the renderers' clock does not wait for sound, so
    /// after a seek or in a stall it runs on alone, and the published time has to stop here.
    private var soundEnd: Double?

    func holdPublishedTime(at unbent: Double) {
        lock.lock()
        soundEnd = unbent
        lock.unlock()
    }

    /// Not past the sound that comes next either: a late chunk, or the first one, is stamped a while ahead.
    private func held(_ unbent: CMTime, atRenderer seconds: Double) -> CMTime {
        lock.lock()
        defer { lock.unlock() }
        guard unbent.isNumeric, let soundEnd else { return unbent }
        let limit = bends.first { $0.renderer > seconds }?.unbent ?? soundEnd
        return unbent.seconds > limit ? Self.cmTime(limit) : unbent
    }

    func unbent(_ time: CMTime) -> CMTime {
        guard time.isNumeric else { return time }
        let seconds = time.seconds
        let result = unbent(seconds)
        return result == seconds ? time : Self.cmTime(result)
    }

    private func unbent(_ seconds: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        guard let bend = bends.last(where: { $0.renderer <= seconds }) ?? bends.first else { return seconds }
        return bend.unbent + (seconds - bend.renderer) * bend.factor
    }

    private func bent(_ time: CMTime) -> CMTime {
        lock.lock()
        defer { lock.unlock() }
        let seconds = time.seconds
        guard time.isNumeric, let bend = bends.last(where: { $0.unbent <= seconds }) ?? bends.first else { return time }
        return Self.cmTime(bend.renderer + (seconds - bend.unbent) / bend.factor)
    }

    static func cmTime(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 90000)
    }
}

/// AE#395: where the renderer axis starts for a session, pure so it can be checked without a renderer.
///
/// A source that starts within `headroomSeconds` of zero keeps origin 0, so an ordinary file plays on
/// exactly the stamps it always had. Anything later starts its renderers at `headroomSeconds`, which
/// leaves that much room for a seek back (a DVR window) before the stamps go negative, and about 9.4
/// hours of forward play before they reach the 44739 s line again. A live session that starts below zero
/// is placed the same way, so its stamps stay positive across the wrap and on a seek back in front of it.
/// On demand such a start keeps origin 0: its clock starts at zero, and nothing before that is shown.
enum RendererTimelinePolicy {

    static let headroomSeconds: Double = 3 * 3600

    static func origin(firstSourceSeconds seconds: Double, isLive: Bool = false) -> Double {
        guard seconds.isFinite, seconds > headroomSeconds || (isLive && seconds < 0) else { return 0 }
        return (seconds - headroomSeconds).rounded(.down)
    }
}
