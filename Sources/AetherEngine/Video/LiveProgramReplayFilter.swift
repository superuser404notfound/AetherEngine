import CryptoKit
import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Removes what a live source sends again when its connection is replaced shortly after a clock restart.
///
/// A new connection starts some seconds in the past. Right after a clock restart that is the program
/// BEFORE the restart, on that program's clock, and the source then crosses the restart a second time.
/// `LivePacketReplayGuard` looks for a repeat behind the current clock position, so it saw one more
/// clock step here, and the end of the old program and the start of the new one were played again.
///
/// This filter sits in front of it and logs, per stream, what was read, in the order it was read and
/// across clock steps. A repeat is that log read a second time from some place on. So the filter finds
/// the place where the new connection landed, and from there only moves forward: every match lies behind
/// the one before it. The log has an end, and so has a repeat.
///
/// A source that airs the same file again sends the same packets as one that steps back. Two things tell them
/// apart. When the picture being read has aired before, the source is looping, and nothing is dropped. And an
/// origin sends what is past in one piece, so what arrives at the pace of live is not a repeat for long.
///
/// Timestamps are compared modulo 2^33: libavformat can present one source time with or without its wrap
/// correction. One read loop owns an instance.
final class LiveProgramReplayFilter<Element> {
    /// Source time remembered. Connections have been seen to resume up to half a minute in the past.
    static var historySeconds: Double { 60 }
    static var maximumEntries: Int { 20_000 }
    /// How long after a new connection a repeat is looked for, and how many new pictures end the search.
    static var reconnectWindowSeconds: Double { 30 }
    static var maximumOutgoingPictures: Int { 64 }
    /// Pictures that have to match before anything is dropped, pictures that may differ before that, and how
    /// long packets are held meanwhile. A new connection gets its backlog at once.
    static var matchesToConfirm: Int { 2 }
    static var maximumMismatches: Int { 8 }
    static var checkSeconds: Double { 10 }
    /// Pictures of the program being read that end a check. The demuxer hands out a picture when the next one
    /// begins, so the old connection's last ones come out behind the new one's first sound.
    static var maximumStragglers: Int { 8 }
    /// How much of a proven repeat may be missing from the log in one piece (the first connection lost it), and
    /// how long it is held for a match behind it. Past either it is other media and goes on.
    static var missingSeconds: Double { 5 }
    /// How long the other streams get to pass the end of the repeat once the picture has.
    static var settleSeconds: Double { 10 }

    /// A repeat has to run at least this many times faster than live, measured over so many seconds.
    static var minimumPace: Double { 2 }
    static var paceSeconds: Double { 3 }
    /// Keyframes remembered to see that a source is looping, and how long ago the last airing may be for it to
    /// count. A longer loop is no loop here: a gap would have to be minutes long to look like a step back.
    static var maximumKeyframes: Int { 1_024 }
    static var loopSeconds: Double { 180 }

    private static var wrap: Int64 { HLSSegmentProducer.mpegTSWrapTicks }
    private static var second: Int64 { 90_000 }
    private static var stepTicks: Int64 { Int64(HLSSegmentProducer.discontinuityThresholdSeconds) * second }
    private static var historyTicks: Int64 { Int64(historySeconds) * second }

    /// `a - b` on a clock that wraps at 2^33.
    private static func distance(_ a: Int64, _ b: Int64) -> Int64 {
        let half = wrap / 2
        return ((a - b + half) & (wrap - 1)) - half
    }

    /// One packet, by its timestamps and bytes.
    private struct Print: Hashable { let dts: Int64; let pts: Int64; let digest: SHA256.Digest }
    /// `run` counts the programs of a stream, and `at` is the time read of the main stream.
    private struct Entry { let print: Print; let run: Int; let at: Int64 }

    /// What was read of one stream, oldest first. A place in it keeps its number when older entries go.
    private struct Log {
        private var entries: [Entry] = []
        private var base = 0, head = 0
        private var run = 0
        private var places: [Print: [Int]] = [:]

        var start: Int { base + head }
        var end: Int { base + entries.count }
        var last: Entry? { start < end ? entries.last : nil }
        subscript(place: Int) -> Entry { entries[place - base] }

        mutating func append(_ print: Print, at: Int64) {
            if entries.isEmpty || abs(distance(print.dts, entries[entries.count - 1].print.dts)) >= stepTicks { run += 1 }
            places[print, default: []].append(end)
            entries.append(Entry(print: print, run: run, at: at))
        }

        mutating func removeEntries(before at: Int64) {
            while start < end, entries[head].at < at || end - start > maximumEntries {
                let print = entries[head].print
                places[print]?.removeFirst()
                if places[print]?.isEmpty == true { places.removeValue(forKey: print) }
                head += 1
            }
            if head > 2_048, start < end {
                entries.removeFirst(head)
                base += head
                head = 0
            }
        }

        /// Forgets what was read behind the last packet at `dts`.
        mutating func removeEntries(behind dts: Int64) {
            guard let place = (start..<end).last(where: { self[$0].print.dts == dts }) else { return }
            while end - 1 > place {
                let print = entries.removeLast().print
                places[print]?.removeLast()
                if places[print]?.isEmpty == true { places.removeValue(forKey: print) }
            }
            run = self[place].run
        }

        func places(of print: Print, before limit: Int) -> [Int] { (places[print] ?? []).filter { $0 < limit } }

        func isKnown(_ print: Print) -> Bool { places[print] != nil }

        func contains(_ print: Print, run: Int) -> Bool { (places[print] ?? []).contains { self[$0].run == run } }

        /// The first and last time of every program but the current one, or of that one too.
        func earlierPrograms(includingCurrent: Bool = false) -> [(first: Int64, last: Int64)] {
            var programs: [(run: Int, first: Int64, last: Int64)] = []
            for place in start..<end {
                let entry = self[place]
                if programs.last?.run == entry.run {
                    programs[programs.count - 1].last = entry.print.dts
                } else {
                    programs.append((entry.run, entry.print.dts, entry.print.dts))
                }
            }
            return programs.dropLast(includingCurrent ? 0 : 1).map { ($0.first, $0.last) }
        }
    }

    /// Where a packet lands that does not follow a known one.
    private enum Landing {
        /// Right behind the newest packet, or elsewhere in the program being read.
        case current
        /// A packet of an earlier program, at this place of the log.
        case earlier(Int)
        /// The time of an earlier program, but not one of its packets, or before what is remembered of it.
        case changed, unseen
        case elsewhere
    }

    private enum Phase { case idle, checking, dropping }
    private struct Held { let element: Element; let print: Print?; let drops: Bool }

    private let isActive: Bool
    private let mainStream: Int32
    private let carryOverBytes: Int
    private let packetOf: (Element) -> UnsafeMutablePointer<AVPacket>

    private var logs: [Int32: Log] = [:]
    private var clock: Int64 = 0

    private var phase = Phase.idle
    private var armedUntil = -Double.infinity
    private var offeredAt = 0.0
    private var seenReconnect: Date?
    private var outgoingPictures = 0, outgoingBytes = 0

    /// Where each log ends as far as the repeat goes, the place of each stream's last match, and the streams
    /// that are past the end.
    private var limits: [Int32: Int] = [:]
    private var places: [Int32: Int] = [:]
    private var passed: Set<Int32> = []
    private var matches = 0, mismatches = 0, stragglers = 0, missing = 0, dropped = 0
    private var checkingSince = 0.0
    private var heldSince: Double?
    private var missingTicks: Int64 = 0, newestMissing: Int64 = 0
    private var mainPassedAt: Int64?
    /// The same moment on the system clock, for a picture that stops right behind the repeat.
    private var mainPassedOn = 0.0
    /// Where the repeat was, in the source time of the log, when its pace was last measured.
    private var paceMark: (time: Double, at: Int64)?

    private var keyframes: [Print] = []
    private var nextKeyframe = 0
    /// When each remembered keyframe was read last, in the source time of the log.
    private var keyframeTimes: [Print: Int64] = [:]
    /// The newest keyframe of the main stream was read before, at the same source time.
    private var isLooping = false

    private var held: [Held] = []
    private var heldBytes = 0
    private var ready: [Element] = []
    private var readyIndex = 0

    /// `isTransportClock`: the source counts on the 90 kHz clock of MPEG-TS. Any other passes through.
    /// `mainStream` is the video stream, or the audio stream of a source without video. `carryOverBytes` of
    /// the old connection can still come out of the demuxer's read buffer once the new one is being read.
    init(isTransportClock: Bool, mainStream: Int32, carryOverBytes: Int = 256 * 1024,
         packet: @escaping (Element) -> UnsafeMutablePointer<AVPacket>) {
        isActive = isTransportClock && mainStream >= 0
        self.mainStream = mainStream
        self.carryOverBytes = carryOverBytes
        packetOf = packet
    }

    deinit { release() }

    /// The other stream `LivePacketReplayGuard` compares, behind this filter. It takes a repeat inside one program
    /// out of the picture and of that stream. This filter takes it out of every other one.
    var guardedStream: Int32 = -1

    /// The connection was replaced a moment ago, so a repeat may be coming.
    var isSearching: Bool { ProcessInfo.processInfo.systemUptime < armedUntil }

    /// A repeat is being checked or dropped, so nothing may come out for a while.
    var isWorking: Bool { phase != .idle }

    /// The next packet that was held and turned out to be new.
    func nextReady() -> Element? {
        guard readyIndex < ready.count else { return nil }
        let element = ready[readyIndex]
        readyIndex += 1
        if readyIndex == ready.count { ready.removeAll(keepingCapacity: true); readyIndex = 0 }
        return element
    }

    /// Takes one packet as it was read. Returns it when it can go on, nil when it is held or was dropped.
    func offer(_ element: Element, reconnectedAt: Date?, now: Double = ProcessInfo.processInfo.systemUptime) -> Element? {
        guard isActive else { return element }
        offeredAt = now
        if let reconnectedAt, reconnectedAt != seenReconnect {
            seenReconnect = reconnectedAt
            arm(now: now)
        }
        let packet = packetOf(element)
        let stream = packet.pointee.stream_index
        guard let print = Self.print(of: packet) else {
            guard phase != .idle, !passed.contains(mainStream) else { return element }
            // Without a time it goes where the picture goes.
            return discard(element, print: nil)
        }
        let isDamaged = (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0

        if phase == .idle, now < armedUntil, !isLooping, !isDamaged, stream != mainStream, stream != guardedStream,
           let log = logs[stream], let newest = log.last, Self.distance(print.dts, newest.print.dts) <= 0,
           log.contains(print, run: newest.run) {
            free(element)
            return nil
        }
        if phase == .idle {
            // The old connection's last packet is cut in two and comes out damaged once the new one delivers.
            // It waits too: the new connection may send it again in one piece.
            guard now < armedUntil, isDamaged || startsCheck(landing(of: print, stream: stream)) else {
                return passOn(element, print: print, isDamaged: isDamaged)
            }
            begin(now: now)
        }
        let out = phase == .checking
            ? check(element, print: print, stream: stream, isDamaged: isDamaged)
            : drop(element, print: print, stream: stream, isDamaged: isDamaged)
        settle(now: now)
        return out
    }

    /// The source ended or failed. Packets held without proof are new for all that is known. True when there
    /// are any to hand out first.
    func flush() -> Bool {
        if !held.isEmpty { giveUp() }
        return readyIndex < ready.count
    }

    /// The pump ended. Frees the packets it still held and keeps the log, which its successor goes on with.
    func freePackets() { release() }

    /// Explicit positioning or a new load: nothing read before says anything about what comes.
    func reset() {
        release()
        logs.removeAll()
        clock = 0
        keyframes.removeAll()
        nextKeyframe = 0
        keyframeTimes.removeAll()
        isLooping = false
        endWork()
        armedUntil = -.infinity
    }

    /// Goes on with what `predecessor` read on a connection this one replaces. `accepted` is the last timestamp of
    /// each played stream that was used. What was read behind it went down with the predecessor and has to come again.
    func continueHistory(from predecessor: LiveProgramReplayFilter, accepted: [Int32: Int64],
                         now: Double = ProcessInfo.processInfo.systemUptime) {
        guard isActive, predecessor.isActive, mainStream == predecessor.mainStream else { return }
        logs = predecessor.logs
        clock = predecessor.clock
        keyframes = predecessor.keyframes
        nextKeyframe = predecessor.nextKeyframe
        keyframeTimes = predecessor.keyframeTimes
        isLooping = predecessor.isLooping
        for (stream, dts) in accepted where dts != Int64.min { logs[stream]?.removeEntries(behind: dts & (Self.wrap - 1)) }
        arm(now: now)
    }

    // MARK: - Where the new connection landed

    private func landing(of print: Print, stream: Int32) -> Landing {
        guard let log = logs[stream], let newest = log.last else { return .elsewhere }
        // A step back and a gap ahead look the same then, and what was not read must not be dropped.
        if isLooping { return .current }
        let ahead = Self.distance(print.dts, newest.print.dts)
        // Of a file that aired more than once, the last airing is the one that drops the least.
        let known = log.places(of: print, before: log.end).last
        if ahead > 0, ahead < Self.stepTicks {
            // The program going on, perhaps behind a gap. Files that start at the same time can read like that
            // too, unless it is the same file: then the newest packet is known from there as well. A file that
            // airs twice cannot tell a gap from a step back, and what was not read must not be dropped.
            guard let known, log[known].run != newest.run, !log.contains(newest.print, run: log[known].run) else { return .current }
            // That part of it may no longer be remembered, and then the two cannot be told apart.
            let oldest = log[log.start]
            return oldest.run == log[known].run && Self.distance(newest.print.dts, oldest.print.dts) < 0 ? .current : .earlier(known)
        }
        // The connection can be cut when the sound has crossed the restart and no whole picture has. The program
        // the picture was read to is an earlier one then too.
        let isBehind = stream == mainStream && isPictureBehindTheRestart
        if let known { return isBehind || log[known].run != newest.run ? .earlier(known) : .current }
        guard isBehind || abs(ahead) >= Self.stepTicks else { return .current }
        var isNear = false
        for program in log.earlierPrograms(includingCurrent: isBehind) {
            let behindFirst = Self.distance(print.dts, program.first), behindLast = Self.distance(print.dts, program.last)
            if behindFirst >= 0, behindLast <= 0 { return .changed }
            if behindFirst >= -Self.historyTicks, behindLast <= Self.second { isNear = true }
        }
        return isNear ? .unseen : .elsewhere
    }

    /// Another stream was read into the next program, and before that beside the picture.
    private var isPictureBehindTheRestart: Bool {
        guard let picture = logs[mainStream]?.last?.print.dts else { return false }
        return logs.contains { stream, log in
            guard stream != mainStream, let newest = log.last?.print.dts, abs(Self.distance(newest, picture)) >= Self.stepTicks,
                  let end = log.earlierPrograms().last?.last else { return false }
            return abs(Self.distance(end, picture)) < Self.stepTicks
        }
    }

    private func startsCheck(_ landing: Landing) -> Bool {
        switch landing {
        case .earlier, .changed, .unseen: return true
        case .current, .elsewhere: return false
        }
    }

    // MARK: - Checking and dropping

    /// Every packet is held until pictures prove a repeat, or that there is none.
    private func check(_ element: Element, print: Print, stream: Int32, isDamaged: Bool) -> Element? {
        guard !isDamaged else { return hold(element, print: nil, drops: true) }
        if let place = places[stream] {
            if let next = nextPlace(of: print, stream: stream, after: place) {
                places[stream] = next
                if stream == mainStream { matches += 1 }
            } else if stream == mainStream {
                mismatches += 1
            }
            return hold(element, print: print, drops: true)
        }
        let landing = landing(of: print, stream: stream)
        if case .earlier(let place) = landing {
            places[stream] = place
            if stream == mainStream { matches += 1 }
        }
        // A picture the old connection still delivered is sent again too when the repeat is proven, and whole.
        let result = hold(element, print: print, drops: stream == mainStream || startsCheck(landing))
        guard stream == mainStream else { return result }
        switch landing {
        case .current:
            // Nothing was sent again, or only from the program being read, which is the replay guard's
            // matter.
            stragglers += 1
            if stragglers >= Self.maximumStragglers { giveUp(searchesOn: true) }
        case .elsewhere:
            // With the sound in an earlier program this is the old connection's last picture, from behind the restart.
            stragglers += 1
            if places.isEmpty || stragglers >= Self.maximumStragglers { giveUp() }
        case .changed:
            mismatches += 1
        case .earlier, .unseen:
            break
        }
        return result
    }

    /// The repeat is proven. Each stream is dropped until it is past the end of its log.
    private func drop(_ element: Element, print: Print, stream: Int32, isDamaged: Bool) -> Element? {
        if passed.contains(stream) { return passOn(element, print: print, isDamaged: isDamaged) }
        if isDamaged, stream != mainStream, !isPastTheEnd(print, stream: stream) { return discard(element, print: nil) }
        if !isDamaged, let place = nextPlace(of: print, stream: stream, after: places[stream]) {
            places[stream] = place
            if stream == mainStream {
                matches += 1
                releaseMissing()
            }
            return discard(element, print: print)
        }
        if isPastTheEnd(print, stream: stream) {
            passed.insert(stream)
            if stream == mainStream {
                releaseMissing()
                mainPassedAt = clock
                mainPassedOn = offeredAt
            }
            return passOn(element, print: print, isDamaged: isDamaged)
        }
        if stream == mainStream {
            if missing == 0 {
                missingTicks = 0
            } else {
                let step = Self.distance(print.dts, newestMissing)
                if step > 0, step < Self.stepTicks { missingTicks += step }
            }
            newestMissing = print.dts
            missing += 1
        }
        // The first connection lost it, or this is other media. The next picture that matches says it was lost.
        return passed.contains(mainStream) ? discard(element, print: print) : hold(element, print: isDamaged ? nil : print, drops: true)
    }

    private func nextPlace(of print: Print, stream: Int32, after place: Int?) -> Int? {
        guard let log = logs[stream] else { return nil }
        let known = log.places(of: print, before: limits[stream] ?? 0)
        if let place { return known.first { $0 > place } }
        // The first packet of this stream in the repeat: the one read closest to where the picture is.
        guard let main = places[mainStream], let mainLog = logs[mainStream], main >= mainLog.start else { return known.last }
        let at = mainLog[main].at
        return known.min { abs(log[$0].at - at) < abs(log[$1].at - at) }
    }

    /// Whether a packet that is not in the log comes behind everything that is.
    private func isPastTheEnd(_ print: Print, stream: Int32) -> Bool {
        guard let log = logs[stream], let limit = limits[stream], limit > log.start else { return passed.contains(mainStream) }
        let newest = log[limit - 1]
        let ahead = Self.distance(print.dts, newest.print.dts)
        if places[stream] == limit - 1 { return true }
        if passed.contains(mainStream) { return ahead > 0 || ahead <= -Self.stepTicks }
        guard let place = places[stream] else { return false }
        return (ahead > 0 && (place < log.start || log[place].run == newest.run))
    }

    private func settle(now: Double) {
        switch phase {
        case .idle:
            break
        case .checking:
            if matches >= Self.matchesToConfirm {
                phase = .dropping
                let all = held
                held.removeAll()
                heldBytes = 0
                for entry in all {
                    if entry.drops { free(entry.element) } else { hand(entry) }
                }
                // The old connection's last packets among them are sent again too.
                limits = logs.mapValues(\.end)
            } else if mismatches >= Self.maximumMismatches || now - checkingSince > Self.checkSeconds || holdsTooMuch {
                giveUp()
            }
        case .dropping:
            if held.isEmpty { heldSince = nil } else if heldSince == nil { heldSince = now }
            let isTooLong = heldSince.map { now - $0 > Self.missingSeconds } ?? false
            let isTooFar = missing > 0 && Double(missingTicks) / Double(Self.second) > Self.missingSeconds
            if isTooLong || isTooFar || holdsTooMuch {
                giveUp()
            } else if isNoFasterThanLive(now: now) {
                EngineLog.emit("[LiveReplay] what looked like a repeat arrives at the pace of live: letting it go on after "
                               + "\(dropped) packets", category: .session)
                giveUp()
            } else if let mainPassedAt,
                      passed.isSuperset(of: places.keys) || clock - mainPassedAt > 5 * Self.second
                        || now - mainPassedOn > Self.settleSeconds {
                // A stream that is absent from the new program never gets past its end.
                EngineLog.emit("[LiveReplay] the new connection resumed in the program before the last clock restart: dropped "
                               + "\(dropped) packets that were already read (\(matches) pictures matched), the timeline carries on",
                               category: .session)
                endWork()
                armedUntil = -.infinity
            }
        }
    }

    private func isNoFasterThanLive(now: Double) -> Bool {
        guard mainPassedAt == nil, let place = places[mainStream], let log = logs[mainStream], place >= log.start else { return false }
        let at = log[place].at
        guard let mark = paceMark else {
            paceMark = (now, at)
            return false
        }
        guard now - mark.time >= Self.paceSeconds else { return false }
        paceMark = (now, at)
        return Double(at - mark.at) / Double(Self.second) < Self.minimumPace * (now - mark.time)
    }

    private var holdsTooMuch: Bool {
        held.count > LivePacketReplayGuard.maximumPendingPackets || heldBytes > LivePacketReplayGuard.maximumPendingBytes
    }

    // MARK: - State

    private func arm(now: Double) {
        armedUntil = now + Self.reconnectWindowSeconds
        outgoingPictures = 0
        outgoingBytes = 0
        guard phase != .idle else { return }
        // Replaced again in the middle of a repeat: the next one starts from the front. What was held behind a
        // proven repeat was not proven to be part of it.
        if phase == .dropping {
            let all = held
            held.removeAll()
            heldBytes = 0
            for entry in all { hand(entry) }
        }
        begin(now: now)
    }

    private func begin(now: Double) {
        phase = .checking
        checkingSince = now
        limits = logs.mapValues(\.end)
        places.removeAll()
        passed.removeAll()
        heldSince = nil
        paceMark = nil
        matches = 0; mismatches = 0; stragglers = 0; missing = 0
        mainPassedAt = nil
    }

    private func endWork() {
        phase = .idle
        limits.removeAll()
        places.removeAll()
        passed.removeAll()
        heldSince = nil
        paceMark = nil
        matches = 0; mismatches = 0; stragglers = 0; missing = 0; dropped = 0
        mainPassedAt = nil
    }

    /// What was held is new and goes on.
    private func giveUp(searchesOn: Bool = false) {
        let all = held
        held.removeAll()
        heldBytes = 0
        endWork()
        for entry in all { hand(entry) }
        if !searchesOn { armedUntil = -.infinity }
    }

    private func passOn(_ element: Element, print: Print, isDamaged: Bool) -> Element {
        if !isDamaged { remember(print, of: element) }
        return element
    }

    private func hand(_ entry: Held) {
        if let print = entry.print { remember(print, of: entry.element) }
        ready.append(entry.element)
    }

    private func remember(_ print: Print, of element: Element) {
        let packet = packetOf(element)
        let stream = packet.pointee.stream_index
        if stream == mainStream {
            if let newest = logs[stream]?.last {
                let step = Self.distance(print.dts, newest.print.dts)
                if step > 0, step < Self.stepTicks { clock += step }
            }
            // `Array`: iterating the dictionary itself would make every change below copy it.
            for key in Array(logs.keys) { logs[key]?.removeEntries(before: clock - Self.historyTicks) }
            if logs[stream]?.last == nil || logs[stream]?.isKnown(print) == false { outgoingPictures += 1 }
            if (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0 { rememberKeyframe(print) }
        }
        logs[stream, default: Log()].append(print, at: clock)
        // Also when the picture has stopped, and with it the clock above.
        logs[stream]?.removeEntries(before: clock - Self.historyTicks)
        outgoingBytes += Int(packet.pointee.size)
        // The new connection carries on with new pictures. A file that comes again later is no repeat.
        if phase == .idle, outgoingPictures >= Self.maximumOutgoingPictures, outgoingBytes >= carryOverBytes {
            armedUntil = -.infinity
        }
    }

    private func rememberKeyframe(_ print: Print) {
        // Behind a new connection a known keyframe is what it sends again, not another airing.
        let aired = keyframeTimes[print].map { clock - $0 <= Int64(Self.loopSeconds) * Self.second } ?? false
        if !aired { isLooping = false } else if offeredAt >= armedUntil { isLooping = true }
        let isNew = keyframeTimes.updateValue(clock, forKey: print) == nil
        guard isNew else { return }
        guard keyframes.count == Self.maximumKeyframes else { return keyframes.append(print) }
        keyframeTimes.removeValue(forKey: keyframes[nextKeyframe])
        keyframes[nextKeyframe] = print
        nextKeyframe = (nextKeyframe + 1) % Self.maximumKeyframes
    }

    private static func print(of packet: UnsafeMutablePointer<AVPacket>) -> Print? {
        guard packet.pointee.dts != Int64.min, packet.pointee.size > 0, let data = packet.pointee.data else { return nil }
        return Print(dts: packet.pointee.dts & (wrap - 1),
                     pts: packet.pointee.pts == Int64.min ? Int64.min : packet.pointee.pts & (wrap - 1),
                     digest: SHA256.hash(data: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))))
    }

    // MARK: - Packets

    private func hold(_ element: Element, print: Print?, drops: Bool) -> Element? {
        held.append(Held(element: element, print: print, drops: drops))
        heldBytes += Int(max(packetOf(element).pointee.size, 0))
        return nil
    }

    /// A packet of the repeat. Behind one that may be other media it waits for the same answer.
    private func discard(_ element: Element, print: Print?) -> Element? {
        if phase == .checking || !held.isEmpty { return hold(element, print: print, drops: true) }
        free(element)
        return nil
    }

    /// The picture matches again, or is past the end: what was held for it is part of the repeat.
    private func releaseMissing() {
        missing = 0
        for entry in held { free(entry.element) }
        held.removeAll()
        heldBytes = 0
    }

    private func free(_ element: Element) {
        dropped += 1
        var packet: UnsafeMutablePointer<AVPacket>? = packetOf(element)
        trackedPacketFree(&packet)
    }

    private func release() {
        for entry in held { free(entry.element) }
        for element in ready.dropFirst(readyIndex) { free(element) }
        held.removeAll()
        heldBytes = 0
        ready.removeAll()
        readyIndex = 0
    }
}
