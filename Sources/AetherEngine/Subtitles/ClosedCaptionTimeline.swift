import Foundation

/// The cues of one caption track of a session, in order and never overlapping (AE#1380).
///
/// A caption service shows one screen at a time, so whatever changes it at `pts` also ends the cue that
/// was up. Holding the cues to that rule is what lets a region be decoded twice: the producer is
/// restarted by seeks, and each restart is a new run over ground an earlier run may have read.
struct ClosedCaptionTimeline: Sendable {

    /// Around six hours of dense captions, a few MB. Past it the cues farthest from the run go.
    static let defaultMaxCues = 10_000
    /// Dwell of a caption nothing has ended yet; the next caption or erase trims it.
    static let provisionalDwell: Double = 12
    /// The same packet read twice carries the same timestamp, up to rounding.
    private static let sameInstantSeconds = 0.005
    /// The software path can estimate a frame's time slightly differently after a seek.
    private static let sameTextSeconds = 0.10

    private let maxCues: Int
    private(set) var cues: [SubtitleCue] = []
    private(set) var openCueID: Int?
    private var nextID = 0
    /// Cues below this id were decoded by an earlier run.
    private var runFirstID = 0

    init(maxCues: Int = ClosedCaptionTimeline.defaultMaxCues) { self.maxCues = max(1, maxCues) }

    /// The reader moved. What it decoded so far stays.
    mutating func beginRun() {
        openCueID = nil
        runFirstID = nextID
    }

    mutating func removeAll() {
        cues.removeAll(keepingCapacity: true)
        beginRun()
    }

    mutating func apply(_ action: CEA608Decoder.Action, pts: Double) {
        switch action {
        case .clear: show(nil, at: pts)
        case .display(let text): show(text, at: pts)
        }
    }

    /// The screen changed at `pts`: `text` is the caption now showing, nil when it was cleared.
    mutating func show(_ text: String?, at pts: Double) {
        guard let text, !text.isEmpty else { return endCurrent(at: pts) }
        display(text, at: pts)
    }

    /// The cues whose ids are in `ids`, or those that are not.
    func keeping(_ ids: Set<Int>, _ inside: Bool) -> ClosedCaptionTimeline {
        var kept = self
        kept.cues = cues.filter { ids.contains($0.id) == inside }
        return kept
    }

    /// Take the cues of `other` that fall where this track is silent: they start more than `silence`
    /// after the last cue here began, and overlap none.
    mutating func fillGaps(from other: ClosedCaptionTimeline, silence: Double) {
        let own = cues
        for cue in other.cues {
            let next = AetherEngine.upperBoundByStartTime(cue.startTime, in: own)
            if next > 0, own[next - 1].endTime > cue.startTime || cue.startTime - own[next - 1].startTime <= silence {
                continue
            }
            if next < own.count, own[next].startTime < cue.endTime { continue }
            cues.insert(SubtitleCue(id: nextID, startTime: cue.startTime, endTime: cue.endTime, body: cue.body),
                        at: AetherEngine.upperBoundByStartTime(cue.startTime, in: cues))
            nextID += 1
        }
    }

    private mutating func display(_ text: String, at pts: Double) {
        var end = pts + Self.provisionalDwell
        if let index = earlierRunCue(text, at: pts) {
            let earlier = cues[index]
            // A run that opens inside a caption decodes only the rest of it, so the longer text is
            // the complete one, whichever run it came from.
            if (earlier.text ?? "").count >= text.count {
                endCurrent(at: earlier.startTime)
                openCueID = earlier.id
                return
            }
            end = earlier.endTime
            cues.remove(at: index)
        }
        endCurrent(at: pts)
        let index = AetherEngine.upperBoundByStartTime(pts, in: cues)
        if index < cues.count { end = min(end, cues[index].startTime) }
        let id = nextID
        nextID += 1
        cues.insert(SubtitleCue(id: id, startTime: pts, endTime: end, body: .text(text)), at: index)
        openCueID = id
        evictIfNeeded(around: index)
    }

    /// Ends the cue on screen at `pts`. A cue that starts right there is only dropped when this run
    /// opened it; one from an earlier run is what the next action is about to show again.
    private mutating func endCurrent(at pts: Double) {
        defer { openCueID = nil }
        let index = AetherEngine.upperBoundByStartTime(pts, in: cues) - 1
        guard index >= 0 else { return }
        let cue = cues[index]
        if cue.startTime < pts {
            if cue.endTime > pts { cues[index] = cue.with(endTime: pts) }
        } else if cue.id == openCueID, cue.id >= runFirstID {
            cues.remove(at: index)
        } else if index > 0, cues[index - 1].endTime > pts {
            cues[index - 1] = cues[index - 1].with(endTime: pts)
        }
    }

    private func earlierRunCue(_ text: String, at pts: Double) -> Int? {
        var index = AetherEngine.upperBoundByStartTime(pts - Self.sameTextSeconds, in: cues)
        var sameText: Int?
        while index < cues.count, cues[index].startTime <= pts + Self.sameTextSeconds {
            let cue = cues[index]
            if cue.id < runFirstID {
                if abs(cue.startTime - pts) <= Self.sameInstantSeconds { return index }
                if sameText == nil, cue.text == text { sameText = index }
            }
            index += 1
        }
        return sameText
    }

    private mutating func evictIfNeeded(around index: Int) {
        guard cues.count > maxCues else { return }
        let excess = cues.count - maxCues * 9 / 10
        if index >= cues.count / 2 {
            cues.removeFirst(min(excess, index))
        } else {
            cues.removeLast(min(excess, cues.count - 1 - index))
        }
    }
}

/// What a caption tap has decoded and which stretches of the source it read for it. Travels with the
/// segments a stopped session parks (AE#1095), whose captions no later pump reads again.
struct ClosedCaptionHarvest: Sendable {
    /// The main caption track.
    var timeline = ClosedCaptionTimeline()
    /// CEA-708 services with a track of their own, by track id.
    var services: [Int32: ClosedCaptionTimeline] = [:]
    var coverage = SubtitleHarvestCoverage()
    /// The preference the tracks were filled under. Set when a session parks.
    var preference: EmbeddedClosedCaptionPreference = .prefer608
    /// `.prefer708`: whether 708 fed the main track's last cue. nil until the first cue.
    var mainTrackFedBy708: Bool?
    /// `.prefer708`: ids of the main track's cues that came from 708.
    var mainCuesFrom708: Set<Int> = []

    func tracks(main: Int32) -> Set<Int32> { Set(services.keys).union([main]) }

    mutating func beginRun() {
        timeline.beginRun()
        for id in services.keys { services[id]?.beginRun() }
    }

    mutating func removeAll() {
        timeline.removeAll()
        for id in services.keys { services[id]?.removeAll() }
        coverage = SubtitleHarvestCoverage()
        mainCuesFrom708 = []
    }

    /// The same captions on the tracks another preference puts them on. The parked segments are not
    /// read again, so a track that keeps the old layout would stay empty over them.
    func moved(to target: EmbeddedClosedCaptionPreference) -> ClosedCaptionHarvest {
        guard target != preference else { return self }
        var moved = self
        moved.preference = target
        moved.mainTrackFedBy708 = nil
        moved.mainCuesFrom708 = []
        let firstService = Int32(AetherEngine.cea708ClosedCaptionTrackIDBase + 1)
        switch target {
        case .prefer608:
            moved.services = [:]
        case .prefer708:
            if let first = moved.services.removeValue(forKey: firstService), !first.cues.isEmpty {
                moved.timeline = first
                moved.mainCuesFrom708 = Set(first.cues.map(\.id))
                moved.timeline.fillGaps(from: timeline, silence: ClosedCaptionTap.cea708FallbackSeconds)
                moved.mainTrackFedBy708 = true
            }
        case .both:
            let from708 = timeline.keeping(mainCuesFrom708, true)
            if !from708.cues.isEmpty {
                moved.services[firstService] = from708
                moved.timeline = timeline.keeping(mainCuesFrom708, false)
            }
        }
        return moved
    }
}
