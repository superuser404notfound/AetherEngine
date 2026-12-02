import AVFoundation

extension AetherEngine {
    /// What the engine does with a failure of `item` (AE#1151).
    ///
    /// Call it from your own `AVPlayerItem.status` or `failedToPlayToEndTimeNotification` handler on
    /// `currentAVPlayer`'s items. Your handler and the engine's see the same change about a millisecond
    /// apart, and yours often runs first, so a failure the engine is about to recover in place looks
    /// like one it left to you. The answer does not depend on that order: the first of the two to ask
    /// decides the verdict for the item, and the other reads the same one.
    ///
    /// Only `.notCurrentItem` is yours to act on. Every other answer ends with a recovered item or with
    /// `state = .error`, so watching `state` covers it.
    public func failureDisposition(of item: AVPlayerItem, event: ItemFailureEvent) -> ItemFailureDisposition {
        guard let host = nativeHost, host.isCurrentItem(item) else { return .notCurrentItem }
        return host.failureRoute(for: item, event: event).disposition
    }
}
