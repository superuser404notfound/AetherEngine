import Foundation

/// AE#1497: how the software read-ahead goes on after its source read failed while packets are still
/// stored. It seeks back to the last stored video keyframe and reads forward again, and this drops what
/// the store already has. Used on the producer thread only.
struct SoftwareSourceResume {

    /// The newest packet of one stream that went into the store and can be placed, and how many without a
    /// position or a time came after it. MPEG-TS gives the second picture of one PES neither.
    private struct Mark {
        let pts: Int64
        let dts: Int64
        let position: Int64
        var unplacedAfter = 0
        var reached = false

        init(_ packet: SoftwareStoredPacket) {
            pts = packet.pts
            dts = packet.dts
            position = packet.position
        }

        enum Order { case before, same, after }

        /// Where `packet` stands to this one, nil when nothing says. Video comes in decode order, so its place in
        /// the file and its decode time order it. Several packets of another stream can share one place
        /// (Matroska lacing), and there the time decides.
        func order(of packet: SoftwareStoredPacket, isVideo: Bool) -> Order? {
            let unknown = Int64.min
            if packet.position >= 0, position >= 0, isVideo || packet.position != position {
                return Self.order(packet.position, position)
            }
            if isVideo { return packet.dts != unknown && dts != unknown ? Self.order(packet.dts, dts) : nil }
            if packet.pts != unknown, pts != unknown { return Self.order(packet.pts, pts) }
            if packet.dts != unknown, dts != unknown { return Self.order(packet.dts, dts) }
            return packet.position >= 0 && position >= 0 ? .same : nil
        }

        private static func order(_ a: Int64, _ b: Int64) -> Order { a < b ? .before : a == b ? .same : .after }
    }

    typealias Stream = SoftwarePacketReadAhead.Stream

    private let video: Stream
    private let audio: Stream?
    private var epoch: UInt64 = 0
    private var newest: [Int32: Mark] = [:]
    private var keyframePTS: Int64?
    /// Streams whose packets are still ones the store has, after a resume.
    private var repeating: [Int32: Mark] = [:]
    private var awaitsFirstVideo = false
    /// Tries that came back behind the last stored picture. Each one aims further back.
    private var stepsBack: Int64 = 0

    enum Admission: Equatable {
        case store
        /// Already stored before the read failed.
        case drop
        /// The source came back behind the last stored picture, so storing it would leave a hole.
        case landedPastEnd
    }

    init(video: Stream, audio: Stream?) {
        self.video = video
        self.audio = audio
    }

    mutating func noteStored(_ packet: SoftwareStoredPacket, epoch: UInt64) {
        startEpoch(epoch)
        stepsBack = 0
        if packet.position < 0, packet.pts == Int64.min, packet.dts == Int64.min {
            newest[packet.streamIndex]?.unplacedAfter += 1
            return
        }
        newest[packet.streamIndex] = Mark(packet)
        if packet.streamIndex == video.index, packet.flags & 1 != 0, packet.pts != Int64.min {
            keyframePTS = packet.pts
        }
    }

    /// The time the source is asked to go back to, in the video's time base: the newest stored keyframe, or the
    /// newest stored sound when that is a little older. MP4 puts every stream at one time, and sound that was not
    /// read yet must not fall in front of it.
    var aimPTS: Int64? {
        guard let keyframePTS, video.numerator > 0, video.denominator > 0 else { return nil }
        let second = Double(video.denominator) / Double(video.numerator)
        var aim = keyframePTS
        if let audio, audio.denominator > 0, let sound = newest[audio.index]?.pts, sound != Int64.min {
            let seconds = Double(sound) * Double(audio.numerator) / Double(audio.denominator)
            let behind = Double(keyframePTS) / second - seconds
            if behind > 0, behind < Self.interleaveSeconds { aim = Int64((seconds * second).rounded(.down)) }
        }
        return aim - stepsBack * Int64(Self.stepBackSeconds * second)
    }

    /// Sound further behind the picture than this has ended or pauses.
    static let interleaveSeconds = 10.0
    static let stepBackSeconds = 2.0
    /// Tries in a row that store nothing new. A paused viewer's store does not drain, so nothing else ends them.
    static let maximumTries = 60

    mutating func beginResume() {
        repeating = newest
        awaitsFirstVideo = true
    }

    mutating func admit(_ packet: SoftwareStoredPacket, epoch: UInt64) -> Admission {
        startEpoch(epoch)
        let index = packet.streamIndex
        guard let mark = repeating[index] else { return .store }
        let isVideo = index == video.index
        switch mark.order(of: packet, isVideo: isVideo) {
        case .before:
            break
        case .same:
            repeating[index]?.reached = true
        case .after:
            if isVideo, awaitsFirstVideo {
                stepsBack += 1
                return .landedPastEnd
            }
            repeating[index] = nil
            return .store
        case nil:
            guard mark.reached else { return .drop }
            guard mark.unplacedAfter > 0 else {
                repeating[index] = nil
                return .store
            }
            repeating[index]?.unplacedAfter -= 1
            return .drop
        }
        if isVideo { awaitsFirstVideo = false }
        return .drop
    }

    private mutating func startEpoch(_ epoch: UInt64) {
        guard epoch != self.epoch else { return }
        self = SoftwareSourceResume(video: video, audio: audio)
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
