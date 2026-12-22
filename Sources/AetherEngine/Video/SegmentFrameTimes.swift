import CoreMedia

/// AE#1319: the `NativeVideoFrameTime` reports of one stored segment, kept with its bytes so a session
/// that adopts it from a stopped one can report them again.
///
/// 24 bytes a frame, so about 6 MB for three hours at 24 fps. Kept only on a session that can park, and
/// dropped with the segment.
struct SegmentFrameTimes: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        let source: Int64
        let item: Int64
        let isKeyframe: Bool
    }

    let sourceScale: CMTimeScale
    let itemScale: CMTimeScale
    private var entries: [Entry] = []

    init(sourceScale: CMTimeScale, itemScale: CMTimeScale) {
        self.sourceScale = sourceScale
        self.itemScale = itemScale
    }

    var count: Int { entries.count }

    /// A segment is written by one muxer from one stream, so every frame of it shares both timescales.
    mutating func append(source: CMTime, item: CMTime, isKeyframe: Bool) {
        entries.append(Entry(source: source.value, item: item.value, isKeyframe: isKeyframe))
    }

    /// In the order they were appended, which is decode order.
    func report(segmentIndex: Int, epoch: UInt64, to observer: NativeVideoFrameTimeObserver) {
        for entry in entries {
            observer(NativeVideoFrameTime(
                source: CMTime(value: entry.source, timescale: sourceScale),
                item: CMTime(value: entry.item, timescale: itemScale),
                segmentIndex: segmentIndex, isKeyframe: entry.isKeyframe, epoch: epoch))
        }
    }
}
