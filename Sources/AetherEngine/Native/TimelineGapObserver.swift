import AVFoundation

/// Catches a jump into the gap in front of a `LoadOptions.timelineOrigin` stream that the engine did
/// not make: AVKit's own transport, Control Center, the lock screen and a remote all seek AVPlayer
/// directly. AVPlayer completes such a seek and then sits at rate 0 in the gap, so the host has to
/// hear about it to reopen the stream there. The engine only reports; snapping back would fight a
/// viewer who is still scrubbing.
///
/// One scrub posts many jumps. They are settled for `settleSeconds` and reported once, with where
/// the scrub ended, so the host opens one new stream and not one per frame of the drag. A scrub that
/// ends back inside the stream reports nothing.
@MainActor
final class TimelineGapObserver {

    static let settleSeconds: Double = 0.3

    private weak var item: AVPlayerItem?
    private var jumpObserver: NSObjectProtocol?
    private var pending: Task<Void, Never>?

    init(item: AVPlayerItem, origin: Double, onGap: @escaping @MainActor (Double) -> Void) {
        self.item = item
        jumpObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pending?.cancel()
                self.pending = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(Self.settleSeconds))
                    guard !Task.isCancelled, let self,
                          let time = self.item?.currentTime().seconds, time.isFinite,
                          let target = AetherEngine.timelineGapTarget(seekTo: time, origin: origin)
                    else { return }
                    onGap(target)
                }
            }
        }
    }

    func detach() {
        pending?.cancel()
        pending = nil
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
        jumpObserver = nil
        item = nil
    }
}
