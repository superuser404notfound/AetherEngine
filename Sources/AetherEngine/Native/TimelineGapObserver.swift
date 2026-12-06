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

    init(item: AVPlayerItem, origin: Double, settleSeconds: Double = TimelineGapObserver.settleSeconds,
         onGap: @escaping @MainActor (Double) -> Void) {
        self.item = item
        jumpObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pending?.cancel()
                // Where this jump landed, read now: AVPlayer can let the clock run on in the gap, so a
                // read after the settle would report a later point than the viewer chose.
                let landed = self.item?.currentTime().seconds ?? .nan
                self.pending = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(settleSeconds))
                    guard !Task.isCancelled, landed.isFinite,
                          let target = AetherEngine.timelineGapTarget(seekTo: landed, origin: origin)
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
