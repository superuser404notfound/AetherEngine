import Foundation
import CoreMedia

/// One item the FFmpeg audio host plays, with its demuxer, its producer and where its samples sit on
/// the renderer timeline (AE#1288).
struct AudioHostItem: @unchecked Sendable {
    let demuxer: Demuxer
    let producer: any SoftwareAudioProducing
    let streamIndex: Int32
    let route: SoftwareAtmosRoute
    let takesAtmosActivator: Bool
    let duration: Double
    let normalizationGainDB: Double?
    /// nil for the item the session opened with, which publishes time through the session zero.
    let timeline: AudioJoinTimeline?
    /// `timeline.ptsOffsetSeconds` as the exact shift the demux loop stamps on every buffer.
    let ptsShift: CMTime
    /// The handover token of a joined item, nil for the item the session opened with.
    let token: String?
    /// How a network item was opened at the join, so a seek that gives it back can close it.
    var reopen: PreloadReopen? = nil
}

/// A producer the host built for an item, with the route it took.
struct AudioProducerBuild: @unchecked Sendable {
    let producer: any SoftwareAudioProducing
    let route: SoftwareAtmosRoute
    let takesAtmosActivator: Bool
}

/// Where the next item comes from.
enum AudioNextSourceOrigin: @unchecked Sendable {
    /// An open demuxer. A local file the preparation opened, or a network item the loop opened at the join.
    case demuxer(Demuxer)
    /// A network item, opened by the demux loop when the current item reaches its end of file.
    case reopen(PreloadReopen)
}

/// The next item the host continues into at the current one's end of file.
struct AudioNextSource: @unchecked Sendable {
    var origin: AudioNextSourceOrigin
    /// Set for a network item and kept after the loop opened it, so a give-back can close it again.
    let reopen: PreloadReopen?
    let audioStreamIndex: Int32
    let normalizationGainDB: Double?
    /// The engine's handover token, reported back at the crossing.
    let token: String?
    /// The loop committed to this item once and a seek gave it back. It can no longer be withdrawn.
    var committed = false
    /// Kept when a seek gives a join back, so the retake reuses it.
    var build: AudioProducerBuild?
    /// The demuxer was read past its start by a join a seek gave back.
    var needsRewind = false

    init(origin: AudioNextSourceOrigin, audioStreamIndex: Int32, normalizationGainDB: Double?, token: String?,
         committed: Bool = false, build: AudioProducerBuild? = nil, needsRewind: Bool = false) {
        self.origin = origin
        if case .reopen(let reopen) = origin { self.reopen = reopen } else { self.reopen = nil }
        self.audioStreamIndex = audioStreamIndex
        self.normalizationGainDB = normalizationGainDB
        self.token = token
        self.committed = committed
        self.build = build
        self.needsRewind = needsRewind
    }

    /// The source as a seek gives it back. A network item lets go of its reader and producer and opens
    /// again at the join, so it holds no connection while the current item plays. A local file keeps
    /// its open demuxer and is rewound at the retake.
    func givenBack() -> AudioNextSource {
        guard let reopen, case .demuxer = origin else { return self }
        close()
        return AudioNextSource(origin: .reopen(reopen), audioStreamIndex: audioStreamIndex,
                               normalizationGainDB: normalizationGainDB, token: token, committed: committed)
    }

    /// Closes what this source holds open. The demuxer is only marked here; `close()` runs detached.
    func close() {
        build?.producer.close()
        if case .demuxer(let demuxer) = origin {
            demuxer.markClosed()
            BlockingWork.detached { demuxer.close() }
        }
    }
}

extension AudioHostItem {
    /// A buffer of this item, moved onto the renderer timeline.
    func shifted(_ buffer: CMSampleBuffer) -> CMSampleBuffer {
        ptsShift == .zero ? buffer : AudioOutput.retimed(buffer, by: ptsShift)
    }

    func close() {
        producer.close()
        demuxer.markClosed()
        let demuxer = demuxer
        BlockingWork.detached { demuxer.close() }
    }
}

/// How a seek before the crossing left the next item pending (`AudioJoinChain.revertAhead`): a network
/// item as a URL to open again, a local one as its open demuxer to rewind.
enum AudioJoinRevert: Equatable, Sendable {
    case reopen
    case rewind
}

/// The items of one FFmpeg audio host session, shared by the main actor and the demux thread.
///
/// `active` is the item the clock plays and the published time describes. `ahead` is the item the demux
/// loop switched to at `active`'s end of file while the renderer still plays `active`'s queued tail; the
/// 250 ms tick promotes it once the clock passes its boundary. `pending` is the next item nobody has
/// taken yet. Every transition happens under one lock, so a seek and the loop agree on who reads what.
final class AudioJoinChain: @unchecked Sendable {

    enum CommitResult { case committed, supersededBySeek, cancelled }

    private let lock = NSLock()
    private var _active: AudioHostItem?
    private var _ahead: AudioHostItem?
    private var _pending: AudioNextSource?
    /// Bumped by every set or clear from the engine, so the loop can tell a source it took was withdrawn.
    private var _serial: UInt64 = 0
    private var _inFlight: Demuxer?
    /// The pending source's producer is being built on the main actor; the loop leaves it alone until then.
    private var _buildRunning = false
    /// The loop holds a committed source it retook after a seek, between `takePending` and its commit.
    private var _takenCommitted = false
    private var _stopped = false
    private var _commitCount = 0
    /// How the last `revertAhead` left the item pending. The pending state itself can be gone again by
    /// the time a test reads it: the loop retakes the item as soon as it reaches `active`'s end.
    private var _lastRevert: AudioJoinRevert?
    private var _lastCommittedTimeline: AudioJoinTimeline?
    /// Reverted network items the demux loop closes on its own thread, once it is out of their reads.
    private var _closing: [AudioHostItem] = []

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    var active: AudioHostItem? { locked { _active } }
    /// What the demux loop reads. That is the item it switched to, else the one the clock plays.
    var reading: AudioHostItem? { locked { _ahead ?? _active } }
    var hasAhead: Bool { locked { _ahead != nil } }
    var aheadDemuxer: Demuxer? { locked { _ahead?.demuxer } }
    var hasPending: Bool { locked { _pending != nil } }
    var pendingHoldsOpenDemuxer: Bool {
        locked {
            if case .demuxer = _pending?.origin { return true }
            return false
        }
    }
    var commitCount: Int { locked { _commitCount } }
    var lastRevert: AudioJoinRevert? { locked { _lastRevert } }
    var lastCommittedTimeline: AudioJoinTimeline? { locked { _lastCommittedTimeline } }

    func setActive(_ item: AudioHostItem) { locked { _active = item } }

    /// Returns the source it replaced, or the given one when the session already stopped, for closing,
    /// and the serial `attachBuild` names. With `building`, the loop waits for `attachBuild`.
    func setPending(_ source: AudioNextSource, building: Bool)
        -> (accepted: Bool, closing: AudioNextSource?, serial: UInt64) {
        locked {
            if _stopped || isCommittedLocked { return (false, source, _serial) }
            _serial &+= 1
            let replaced = _pending
            _pending = source
            _buildRunning = building
            return (true, replaced, _serial)
        }
    }

    /// Hands the pending source the producer built for it (nil when that failed, the loop then builds
    /// one itself). False when the source was replaced, withdrawn or taken meanwhile, and the caller
    /// closes it then.
    func attachBuild(_ build: AudioProducerBuild?, serial: UInt64) -> Bool {
        locked {
            guard serial == _serial, _buildRunning, _pending != nil else { return false }
            _pending?.build = build
            _buildRunning = false
            return true
        }
    }

    var pendingIsBuilt: Bool { locked { _pending?.build != nil } }

    /// Once the loop committed to the next item the join is final (AE#1288 review). A seek can give
    /// it back, but nothing withdraws it, so the item the engine names is the item that plays.
    var isCommitted: Bool { locked { isCommittedLocked } }

    private var isCommittedLocked: Bool {
        _ahead != nil || _takenCommitted || _pending?.committed == true
    }

    /// Withdraws the pending source. `refused` when the join is already committed.
    func clearPending() -> (refused: Bool, source: AudioNextSource?) {
        locked {
            if isCommittedLocked { return (true, nil) }
            _buildRunning = false
            _serial &+= 1
            defer { _pending = nil }
            return (false, _pending)
        }
    }

    /// The pending source, once the item the loop reads is the one the clock plays. Never while an
    /// `ahead` item waits for its crossing, so one join is in flight at a time.
    func takePending() -> (source: AudioNextSource, serial: UInt64)? {
        locked {
            guard !_stopped, _ahead == nil, !_buildRunning, let source = _pending else { return nil }
            _pending = nil
            _takenCommitted = source.committed
            return (source, _serial)
        }
    }

    /// Registers a demuxer the loop is opening, so a stop can unblock it. Returns false after a stop.
    @discardableResult
    func setInFlight(_ demuxer: Demuxer?) -> Bool {
        locked {
            _inFlight = demuxer
            return !_stopped
        }
    }

    /// The loop closed a source it took, so the join it was retaking is over.
    func releaseTaken() { locked { _takenCommitted = false } }

    func commit(_ item: AudioHostItem, serial: UInt64, seekIsCurrent: () -> Bool) -> CommitResult {
        locked {
            if _stopped || serial != _serial {
                _takenCommitted = false
                return .cancelled
            }
            if !seekIsCurrent() { return .supersededBySeek }
            _takenCommitted = false
            _ahead = item
            _commitCount += 1
            _lastCommittedTimeline = item.timeline
            return .committed
        }
    }

    /// Puts a taken source back after a seek superseded its join. False when it was withdrawn or
    /// replaced meanwhile, or the session stopped. The caller closes it then.
    func giveBack(_ source: AudioNextSource, serial: UInt64) -> Bool {
        locked {
            _takenCommitted = false
            guard !_stopped, serial == _serial, _pending == nil else { return false }
            _pending = source
            _buildRunning = false
            return true
        }
    }

    /// A seek before the crossing sends the loop back to `active`. The item it had switched to is
    /// pending again, still committed, to be retaken at `active`'s end. A local file keeps its demuxer
    /// and is rewound then. A network item is pending as a reopen again, so it holds no connection while
    /// `active` plays. Its open reader goes to the loop to close (`takeClosing`), since the loop may be
    /// inside a read on it right now. `interrupting` is that reader, for waking such a read.
    /// `displaced` is a pending source this replaced.
    func revertAhead() -> (reverted: Bool, displaced: AudioNextSource?, interrupting: Demuxer?) {
        locked {
            guard let ahead = _ahead else { return (false, nil, nil) }
            _ahead = nil
            _buildRunning = false
            let displaced = _pending
            if let reopen = ahead.reopen {
                _pending = AudioNextSource(
                    origin: .reopen(reopen), audioStreamIndex: ahead.streamIndex,
                    normalizationGainDB: ahead.normalizationGainDB, token: ahead.token, committed: true)
                _closing.append(ahead)
                _lastRevert = .reopen
                return (true, displaced, ahead.demuxer)
            }
            _pending = AudioNextSource(
                origin: .demuxer(ahead.demuxer), audioStreamIndex: ahead.streamIndex,
                normalizationGainDB: ahead.normalizationGainDB, token: ahead.token, committed: true,
                build: AudioProducerBuild(producer: ahead.producer, route: ahead.route,
                                          takesAtmosActivator: ahead.takesAtmosActivator),
                needsRewind: true)
            _lastRevert = .rewind
            return (true, displaced, nil)
        }
    }

    /// The reverted items waiting for the loop to close them.
    func takeClosing() -> [AudioHostItem] {
        locked {
            defer { _closing = [] }
            return _closing
        }
    }

    /// Promotes `ahead` once the clock reached its boundary (any clock when `force`). Returns the item
    /// it replaced, for closing, and the new active one.
    func cross(clock: Double, force: Bool = false) -> (old: AudioHostItem?, new: AudioHostItem)? {
        locked {
            guard let ahead = _ahead, let timeline = ahead.timeline,
                  force || timeline.hasCrossed(timeline: clock) else { return nil }
            let old = _active
            _active = ahead
            _ahead = nil
            return (old, ahead)
        }
    }

    /// Ends the chain. Returns everything besides `active` that is still open; the in-flight demuxer
    /// is returned only to be marked closed, the loop closes it once its open returns.
    func stop() -> (ahead: AudioHostItem?, pending: AudioNextSource?, inFlight: Demuxer?, closing: [AudioHostItem]) {
        locked {
            _stopped = true
            defer { _ahead = nil; _pending = nil; _closing = [] }
            return (_ahead, _pending, _inFlight, _closing)
        }
    }
}
