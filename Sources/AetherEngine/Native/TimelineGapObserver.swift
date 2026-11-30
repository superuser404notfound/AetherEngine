import AVFoundation

/// Catches a jump into the gap in front of a `LoadOptions.timelineOrigin` stream that the engine did
/// not make: AVKit's own transport, Control Center, the lock screen and a remote all seek AVPlayer
/// directly. AVPlayer completes such a seek and then sits at rate 0 in the gap, so the host has to
/// hear about it to reopen the stream there. The engine only reports; snapping back would fight a
/// viewer who is still scrubbing.
@MainActor
final class TimelineGapObserver {

    private weak var item: AVPlayerItem?
    private var jumpObserver: NSObjectProtocol?

    init(item: AVPlayerItem, origin: Double, onGap: @escaping @MainActor (Double) -> Void) {
        self.item = item
        jumpObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let time = self?.item?.currentTime().seconds, time.isFinite,
                      let target = AetherEngine.timelineGapTarget(seekTo: time, origin: origin)
                else { return }
                onGap(target)
            }
        }
    }

    func detach() {
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
        jumpObserver = nil
        item = nil
    }
}
