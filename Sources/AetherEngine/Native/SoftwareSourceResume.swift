import Foundation

/// AE#1497: how the software read-ahead goes on after its source read failed while packets are still
/// stored. It seeks back to the last stored video keyframe and reads forward again, and this drops what
/// the store already has. Used on the producer thread only.
struct SoftwareSourceResume {

    /// The newest packet of one stream that went into the store.
    struct Mark: Equatable {
        let pts: Int64
        let dts: Int64
        let position: Int64

        init(_ packet: SoftwareStoredPacket) {
            pts = packet.pts
            dts = packet.dts
            position = packet.position
        }
    }

    private let videoIndex: Int32
    private var epoch: UInt64 = 0
    private var newest: [Int32: Mark] = [:]
    /// Where the source is asked to go: presentation time of the newest stored video keyframe.
    private(set) var keyframePTS: Int64?
    /// Streams whose packets are still ones the store has, after a resume.
    private var repeating: [Int32: Mark] = [:]
    private var awaitsFirstVideo = false

    enum Admission: Equatable {
        case store
        /// Already stored before the read failed.
        case drop
        /// The source came back behind the last stored picture, so storing it would leave a hole.
        case landedPastEnd
    }

    init(videoIndex: Int32) { self.videoIndex = videoIndex }

    mutating func noteStored(_ packet: SoftwareStoredPacket, epoch: UInt64) {
        startEpoch(epoch)
        newest[packet.streamIndex] = Mark(packet)
        if packet.streamIndex == videoIndex, packet.flags & 1 != 0, packet.pts != Int64.min {
            keyframePTS = packet.pts
        }
    }

    mutating func beginResume() {
        repeating = newest
        awaitsFirstVideo = true
    }

    mutating func admit(_ packet: SoftwareStoredPacket, epoch: UInt64) -> Admission {
        startEpoch(epoch)
        guard let mark = repeating[packet.streamIndex] else { return .store }
        let isVideo = packet.streamIndex == videoIndex
        let repeats = Self.repeats(packet, mark: mark, isVideo: isVideo)
        if isVideo, awaitsFirstVideo {
            guard repeats else { return .landedPastEnd }
            awaitsFirstVideo = false
        }
        guard !repeats else { return .drop }
        repeating[packet.streamIndex] = nil
        return .store
    }

    /// Video comes in decode order, so only its place in the file orders it. Every other stream is
    /// ordered by time, and several of its packets can share one place (Matroska lacing).
    static func repeats(_ packet: SoftwareStoredPacket, mark: Mark, isVideo: Bool) -> Bool {
        let byPosition = packet.position >= 0 && mark.position >= 0
        let byPTS = packet.pts != Int64.min && mark.pts != Int64.min
        let byDTS = packet.dts != Int64.min && mark.dts != Int64.min
        if isVideo {
            if byPosition { return packet.position <= mark.position }
            if byDTS { return packet.dts <= mark.dts }
        }
        if byPTS { return packet.pts <= mark.pts }
        if byDTS { return packet.dts <= mark.dts }
        return byPosition && packet.position <= mark.position
    }

    private mutating func startEpoch(_ epoch: UInt64) {
        guard epoch != self.epoch else { return }
        self = SoftwareSourceResume(videoIndex: videoIndex)
        self.epoch = epoch
    }

    /// Seconds to leave the source alone before asking it again. The reader has just spent its own
    /// reconnect ladder, so with plenty stored the next try can wait. Near the end of the store the
    /// tries come close together, because after it there are none.
    static func delay(attempt: Int, storedSeconds: Double?) -> TimeInterval {
        if let storedSeconds, storedSeconds < 10 { return 2 }
        let ladder: [TimeInterval] = [5, 10, 20, 30]
        return ladder[min(max(attempt, 0), ladder.count - 1)]
    }
}
