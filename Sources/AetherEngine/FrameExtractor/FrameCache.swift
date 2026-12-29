import Foundation
import CoreGraphics

/// Count-bounded LRU cache keyed by mode, requested position, and requested dimensions.
/// Per-mode count limit caps the cache at `thumbnailLimit + previewLimit + snapshotLimit` CGImages.
/// Thumbnails key on their position bucket; previews and snapshots key on the exact requested time.
/// Not thread-safe; FrameExtractor owns the only instance and touches it actor-isolated.
final class FrameCache {
    private struct Key: Hashable {
        let position: Double
        let width: CGFloat
        let height: CGFloat
    }

    /// A cached picture and the time its own decode measured. Thumbnails are found by a one-second
    /// bucket, so the request that hits an entry says nothing about when its picture is from.
    struct Entry {
        let image: CGImage
        /// Source timestamp of the decoded frame, nil when it carried none.
        let decodedSeconds: Double?
    }

    private let thumbnailLimit: Int
    private let previewLimit: Int
    private let snapshotLimit: Int
    private let thumbnailBucketSeconds: Double

    // Each FrameMode case needs a matching store + order pair below, plus
    // mirroring in get/set/clear. Add both when introducing a new case.
    /// Use order per mode, front = MRU; holds keys, `store` holds payloads.
    private var thumbnailOrder: [Key] = []
    private var previewOrder: [Key] = []
    private var snapshotOrder: [Key] = []
    private var thumbnailStore: [Key: Entry] = [:]
    private var previewStore: [Key: Entry] = [:]
    private var snapshotStore: [Key: Entry] = [:]

    init(thumbnailLimit: Int, snapshotLimit: Int, thumbnailBucketSeconds: Double, previewLimit: Int = 2) {
        precondition(previewLimit >= 0, "previewLimit must not be negative")
        precondition(thumbnailBucketSeconds > 0, "thumbnailBucketSeconds must be positive")
        self.thumbnailLimit = thumbnailLimit
        self.previewLimit = previewLimit
        self.snapshotLimit = snapshotLimit
        self.thumbnailBucketSeconds = thumbnailBucketSeconds
    }

    private func key(seconds: Double, mode: FrameMode, targetWidth: Int, maxSize: CGSize?) -> Key {
        switch mode {
        case .thumbnail:
            let bucket = (max(0, seconds) / thumbnailBucketSeconds).rounded(.down)
            // Preserve the saturating thumbnail bucket for enormous finite requests.
            return Key(position: min(bucket, 0x1p62), width: CGFloat(targetWidth), height: 0)
        case .preview:
            return Key(position: max(0, seconds), width: CGFloat(targetWidth), height: 0)
        case .snapshot:
            // Any two nearby requests can straddle a frame boundary. Accurate extraction must
            // reuse only the same request, rather than guess a frame rate with a time bucket.
            let size = maxSize.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
            return Key(position: max(0, seconds), width: size?.width ?? 0, height: size?.height ?? 0)
        }
    }

    func get(mode: FrameMode, seconds: Double, targetWidth: Int = 0, maxSize: CGSize? = nil) -> Entry? {
        let key = key(seconds: seconds, mode: mode, targetWidth: targetWidth, maxSize: maxSize)
        switch mode {
        case .thumbnail:
            guard let entry = thumbnailStore[key] else { return nil }
            touch(&thumbnailOrder, key)
            return entry
        case .preview:
            guard let entry = previewStore[key] else { return nil }
            touch(&previewOrder, key)
            return entry
        case .snapshot:
            guard let entry = snapshotStore[key] else { return nil }
            touch(&snapshotOrder, key)
            return entry
        }
    }

    func set(_ image: CGImage, mode: FrameMode, seconds: Double,
             targetWidth: Int = 0, maxSize: CGSize? = nil, decodedSeconds: Double? = nil) {
        let entry = Entry(image: image, decodedSeconds: decodedSeconds)
        let key = key(seconds: seconds, mode: mode, targetWidth: targetWidth, maxSize: maxSize)
        switch mode {
        case .thumbnail:
            thumbnailStore[key] = entry
            touch(&thumbnailOrder, key)
            evict(&thumbnailOrder, &thumbnailStore, limit: thumbnailLimit)
        case .preview:
            previewStore[key] = entry
            touch(&previewOrder, key)
            evict(&previewOrder, &previewStore, limit: previewLimit)
        case .snapshot:
            snapshotStore[key] = entry
            touch(&snapshotOrder, key)
            evict(&snapshotOrder, &snapshotStore, limit: snapshotLimit)
        }
    }

    func clear() {
        thumbnailOrder.removeAll()
        previewOrder.removeAll()
        snapshotOrder.removeAll()
        thumbnailStore.removeAll()
        previewStore.removeAll()
        snapshotStore.removeAll()
    }

    private func touch(_ order: inout [Key], _ key: Key) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.insert(key, at: 0)
    }

    private func evict(_ order: inout [Key], _ store: inout [Key: Entry], limit: Int) {
        while store.count > limit, let lru = order.popLast() {
            store[lru] = nil
        }
    }
}
