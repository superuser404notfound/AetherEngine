import Foundation
import Testing
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// A connection that is replaced just after a clock restart and resumes in the program before it: the end of
/// that program, the restart and the start of the new program arrive a second time.
@Suite("Live connection replaced behind a clock restart", .timeLimit(.minutes(3)))
struct LiveProgramReplayFilterTests {
    private struct Sent: Equatable { let stream: Int32; let ticks: Int64; let media: Int }
    private typealias Filter = LiveProgramReplayFilter<UnsafeMutablePointer<AVPacket>>
    private static let wrap: Int64 = 8_589_934_592

    /// `seconds` of a program from `start` on: 25 pictures and 50 packets of sound a second. `media` tells
    /// one program's bytes from another's.
    private static func program(from start: Double, seconds: Double, media: Int, lift: Int64 = 0) -> [Sent] {
        (0..<Int(seconds * 50)).flatMap { index -> [Sent] in
            let ticks = Int64((start + Double(index) / 50) * 90_000) + lift
            let sound = Sent(stream: 1, ticks: ticks, media: media)
            return index.isMultiple(of: 2) ? [Sent(stream: 0, ticks: ticks, media: media), sound] : [sound]
        }
    }

    private static func packet(_ sent: Sent, damaged: Bool = false) -> UnsafeMutablePointer<AVPacket> {
        let packet = av_packet_alloc()!
        _ = av_new_packet(packet, 24)
        packet.pointee.stream_index = sent.stream
        packet.pointee.pts = sent.ticks
        packet.pointee.dts = sent.ticks
        if damaged { packet.pointee.flags |= AV_PKT_FLAG_CORRUPT }
        // A keyframe a second.
        if sent.stream == 0, ((sent.ticks & (wrap - 1)) + 900) / 1_800 % 50 == 20 { packet.pointee.flags |= AV_PKT_FLAG_KEY }
        let words = [Int64(sent.media), (sent.ticks & (wrap - 1)), Int64(sent.stream)]
        words.withUnsafeBytes { packet.pointee.data!.update(from: $0.bindMemory(to: UInt8.self).baseAddress!, count: 24) }
        return packet
    }

    /// Reads `first`, then `second` on a new connection when `reconnects`. Returns what came out.
    private static func read(_ first: [Sent], then second: [Sent], reconnects: Bool = true, damagedEnd: Sent? = nil,
                             filter given: Filter? = nil, secondsPerPacket: Double = 0) -> [Sent] {
        let filter = given ?? Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        filter.guardedStream = 1
        var out: [Sent] = []
        var now = 100.0
        func take(_ packet: UnsafeMutablePointer<AVPacket>) {
            let media = packet.pointee.data!.withMemoryRebound(to: Int64.self, capacity: 1) { Int($0.pointee) }
            out.append(Sent(stream: packet.pointee.stream_index, ticks: packet.pointee.dts, media: media))
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&owned)
        }
        func offer(_ sent: Sent, at: Date?, damaged: Bool = false) {
            if let passed = filter.offer(packet(sent, damaged: damaged), reconnectedAt: at, now: now) { take(passed) }
            while let ready = filter.nextReady() { take(ready) }
        }
        for sent in first { offer(sent, at: nil) }
        let reconnected = reconnects ? Date() : nil
        if let damagedEnd { offer(damagedEnd, at: reconnected, damaged: true) }
        for sent in second { now += secondsPerPacket; offer(sent, at: reconnected) }
        if filter.flush() { while let ready = filter.nextReady() { take(ready) } }
        return out
    }

    private static let old = program(from: 1_320, seconds: 25, media: 1)
    private static let new = program(from: 1.4, seconds: 30, media: 2)
    private static func count(_ seconds: Double) -> Int { Int(seconds * 50) / 2 * 3 }

    @Test("a repeat that starts in the old program is dropped, the second restart included",
          arguments: [3.0, 8.0, 15.0], [1.0, 9.0, 17.0])
    func repeatAcrossTheRestart(readOfNew: Double, backInOld: Double) {
        let first = Self.old + Self.new.prefix(Self.count(readOfNew))
        let second = Array(Self.old.suffix(Self.count(backInOld)) + Self.new)
        #expect(Self.read(first, then: second) == Self.old + Self.new)
    }

    @Test("the same when libavformat lifts only one of the two passes by the 33-bit wrap")
    func repeatWithAnotherLift() {
        let lifted = Self.program(from: 1.4, seconds: 30, media: 2, lift: Self.wrap)
        let out = Self.read(Self.old + lifted.prefix(Self.count(8)), then: Array(Self.old.suffix(Self.count(9)) + Self.new))
        #expect(out == Self.old + lifted.prefix(Self.count(8)) + Self.new.dropFirst(Self.count(8)))
    }

    @Test("a repeat that starts before the place where the session joined is dropped too")
    func repeatFromBeforeTheJoin() {
        let joined = Array(Self.old.suffix(Self.count(6)))
        let first = joined + Self.new.prefix(Self.count(5))
        #expect(Self.read(first, then: Self.old + Self.new) == joined + Self.new)
    }

    @Test("a repeat ends on the clock when its picture stops and a stream never comes back")
    func pictureStopsBehindTheRepeat() {
        let filter = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        let first = Self.old + Self.new.prefix(Self.count(3))
        // The sound of the new program is absent behind the repeat.
        let repeated = Array(Self.old.suffix(Self.count(6)) + Self.new.prefix(Self.count(3)))
        let onePictureOn = Self.new.dropFirst(Self.count(3)).first { $0.stream == 0 }!
        _ = Self.read(first, then: repeated + [onePictureOn], filter: filter)
        #expect(filter.isWorking)
        func other(at now: Double) {
            guard let passed = filter.offer(Self.packet(Sent(stream: 2, ticks: onePictureOn.ticks, media: 9)),
                                            reconnectedAt: nil, now: now) else { return }
            var owned: UnsafeMutablePointer<AVPacket>? = passed
            trackedPacketFree(&owned)
        }
        other(at: 100 + Filter.settleSeconds)
        #expect(filter.isWorking)
        other(at: 100.1 + Filter.settleSeconds)
        #expect(!filter.isWorking)
    }

    @Test("the picture the old connection was cut in comes from the new one")
    func pictureCutInTwo() {
        let first = Self.old + Self.new.prefix(Self.count(8))
        let cut = Self.new[Self.count(8)]
        #expect(cut.stream == 0)
        let second = Array(Self.old.suffix(Self.count(9)) + Self.new)
        #expect(Self.read(first, then: second, damagedEnd: Sent(stream: 0, ticks: cut.ticks, media: 9)) == Self.old + Self.new)
    }

    @Test("other media on the old program's clock is kept whole")
    func otherMediaIsKept() {
        let first = Self.old + Self.new.prefix(Self.count(8))
        for start in [1_300.0, 1_330.0, 1_344.0, 7_000.0] {
            let other = Self.program(from: start, seconds: 40, media: 3)
            #expect(Self.read(first, then: other) == first + other)
        }
    }

    @Test("without a new connection nothing is dropped: a source may play a file again")
    func sourceThatRepeatsAFile() {
        let first = Self.old + Self.new.prefix(Self.count(8))
        let second = Array(Self.old.suffix(Self.count(9)) + Self.new)
        #expect(Self.read(first, then: second, reconnects: false) == first + second)
    }

    @Test("a repeat inside one program is left to the replay guard")
    func repeatInsideOneProgram() {
        let second = Array(Self.new.dropFirst(Self.count(4)))
        let first = Self.old + Self.new.prefix(Self.count(12))
        #expect(Self.read(first, then: second) == first + second)
    }

    @Test("the program after next is new media")
    func anotherRestartBehindTheRepeat() {
        let first = Self.old + Self.new.prefix(Self.count(8))
        let third = Self.program(from: 1.4, seconds: 12, media: 4)
        let second = Array(Self.old.suffix(Self.count(9)) + Self.new) + third
        #expect(Self.read(first, then: second) == Self.old + Self.new + third)
    }

    @Test("a session that continues on a fresh reader takes the history along")
    func historyIsContinued() {
        let before = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        let first = Self.old + Self.new.prefix(Self.count(8))
        _ = Self.read(first, then: [], filter: before)
        let after = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        after.continueHistory(from: before, accepted: [:], now: 100)
        #expect(Self.read([], then: Array(Self.old.suffix(Self.count(9)) + Self.new), filter: after)
                == Array(Self.new.dropFirst(Self.count(8))))
    }

    @Test("what the predecessor read and did not use is not a repeat")
    func unusedPacketsComeAgain() {
        let before = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        _ = Self.read(Self.old + Self.new.prefix(Self.count(8)), then: [], filter: before)
        let used = Self.new.prefix(Self.count(6))
        let after = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        after.continueHistory(from: before, accepted: [0: used.last { $0.stream == 0 }!.ticks, 1: used.last { $0.stream == 1 }!.ticks],
                              now: 100)
        #expect(Self.read([], then: Array(Self.old.suffix(Self.count(9)) + Self.new), filter: after)
                == Array(Self.new.dropFirst(Self.count(6))))
    }

    @Test("a file that comes again after the new connection has carried on is kept")
    func fileThatComesAgainLater() {
        let first = Self.old + Self.new.prefix(Self.count(8))
        let second = Array(Self.new.dropFirst(Self.count(8)).prefix(Self.count(5))) + Self.old
        #expect(Self.read(first, then: second) == first + second)
    }

    @Test("other media behind a proven repeat is kept whole")
    func otherMediaBehindTheRepeat() {
        let first = Self.old + Self.new.prefix(Self.count(20))
        let other = Self.program(from: 1.4, seconds: 30, media: 5)
        #expect(Self.read(first, then: Array(Self.old.suffix(Self.count(9)) + other)) == first + other)
    }

    @Test("a hole in the first pass does not end the repeat")
    func holeInTheFirstPass() {
        let hole = Self.count(17)..<Self.count(19)
        let first = Array(Self.old[..<hole.lowerBound] + Self.old[hole.upperBound...]) + Self.new.prefix(Self.count(8))
        let out = Self.read(first, then: Array(Self.old.suffix(Self.count(12)) + Self.new))
        #expect(out == first + Self.new.dropFirst(Self.count(8)))
    }

    @Test("files that all start at the same time are told apart", arguments: [5.0, 12.0, 24.0, 27.0])
    func filesOnTheSameTimestamps(backInOld: Double) {
        let files = (1...3).map { Self.program(from: 1.4, seconds: 28, media: $0) }
        let first = files[0] + files[1].prefix(Self.count(8))
        let tail: [Sent] = Array(files[0].suffix(Self.count(backInOld)))
        let second: [Sent] = tail + files[1] + files[2]
        #expect(Self.read(first, then: second) == files[0] + files[1] + files[2])
    }

    @Test("a file that plays twice in a row goes on after a new connection")
    func fileThatPlaysTwice() {
        let file = Self.program(from: 1.4, seconds: 28, media: 1)
        let first = file + file.prefix(Self.count(8))
        #expect(Self.read(first, then: Array(file.dropFirst(Self.count(8)))) == file + file)
    }

    @Test("packets are held for ten seconds at most when the proof does not come")
    func holdIsBounded() throws {
        let first = Array(Self.old.suffix(Self.count(3))) + Self.new.prefix(Self.count(8))
        // From before the join on, in real time: nothing there was ever read, so nothing can match.
        let unseen = Self.program(from: 1_290, seconds: 12, media: 1)
        let perSecond = Double(Self.count(1))
        let again = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        _ = Self.read(first, then: [], filter: again)
        let reconnected = Date()
        var passedAt: Double?
        for (index, sent) in unseen.enumerated() {
            let now = 100 + Double(index) / perSecond
            if let passed = again.offer(Self.packet(sent), reconnectedAt: reconnected, now: now) {
                var owned: UnsafeMutablePointer<AVPacket>? = passed
                trackedPacketFree(&owned)
            }
            while let ready = again.nextReady() {
                if passedAt == nil { passedAt = now }
                var owned: UnsafeMutablePointer<AVPacket>? = ready
                trackedPacketFree(&owned)
            }
        }
        let released = try #require(passedAt)
        #expect(released > 110 && released < 110.1)
    }

    @Test("half a minute after a new connection a repeat is no longer looked for")
    func windowEnds() {
        let filter = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        let first = Self.old + Self.new.prefix(Self.count(8))
        _ = Self.read(first, then: [], filter: filter)
        // Sound only, for longer than the window. The picture would have ended it before.
        let sound = Self.program(from: 9.4, seconds: 31, media: 2).filter { $0.stream == 1 }
        let second: [Sent] = sound + Array(Self.old.suffix(Self.count(9)))
        #expect(Self.read([], then: second, filter: filter, secondsPerPacket: 0.02) == second)
    }

    @Test("nothing of a file that airs over and over is dropped", arguments: [false, true], [0.0, 3.0, 9.0, 20.0])
    func loopedFile(isCut: Bool, back: Double) {
        let file = Self.program(from: 1.4, seconds: 28, media: 1)
        let airings: [Sent] = file + file + file + file
        let read = Self.count(28 + 8)
        let cut: Sent? = isCut ? airings[read] : nil
        let second: [Sent] = Array(airings[(read - Self.count(back))...])
        let out = Self.read(Array(airings[..<read]), then: second, damagedEnd: cut.map { Sent(stream: $0.stream, ticks: $0.ticks, media: 9) })
        let good = out.filter { $0.media != 9 }
        #expect(good == Array(airings[..<read]) + second)
    }

    @Test("a hole in the program being read does not end the repeat", arguments: [0.04, 0.5, 2.0])
    func holeInTheCurrentProgram(seconds: Double) {
        let hole = Self.count(3)..<(Self.count(3) + max(3, Self.count(seconds)))
        let first: [Sent] = Self.old + Array(Self.new[..<hole.lowerBound]) + Array(Self.new[hole.upperBound..<Self.count(20)])
        let second: [Sent] = Array(Self.old.suffix(Self.count(9))) + Self.new
        #expect(Self.read(first, then: second) == first + Array(Self.new.dropFirst(Self.count(20))))
    }

    @Test("a connection that is replaced again in the middle of a repeat", arguments: [2.0, 9.0, 12.0])
    func replacedAgain(readOfTheSecond: Double) {
        let filter = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        let first: [Sent] = Self.old + Array(Self.new.prefix(Self.count(8)))
        let again: [Sent] = Array(Self.old.suffix(Self.count(9))) + Self.new
        var out = Self.read(first, then: Array(again.prefix(Self.count(readOfTheSecond))), filter: filter)
        out += Self.read([], then: again, filter: filter)
        #expect(out == Self.old + Self.new)
    }

    @Test("pictures of the old connection behind the seam do not end the search")
    func oldPicturesBehindTheSeam() {
        let filter = Filter(isTransportClock: true, mainStream: 0, packet: { $0 })
        let first: [Sent] = Self.old + Array(Self.new.prefix(Self.count(8)))
        // Four more seconds, 100 pictures, were still in the read buffer.
        let carried = Array(Self.new[Self.count(8)..<Self.count(12)])
        let second: [Sent] = carried + Array(Self.old.suffix(Self.count(9))) + Self.new
        #expect(Self.read(first, then: second, filter: filter) == Self.old + Self.new)
    }

    @Test("sound of other media behind a repeat is kept from its first packet on")
    func soundOfOtherMedia() {
        let first: [Sent] = Self.old + Array(Self.new.prefix(Self.count(20)))
        let other = Self.program(from: 1.4, seconds: 30, media: 5)
        let soundFirst: [Sent] = Array(other.filter { $0.stream == 1 }.prefix(10)) + [other[0]] + Array(other.dropFirst(16))
        #expect(Self.read(first, then: Array(Self.old.suffix(Self.count(9))) + soundFirst) == first + soundFirst)
    }

    @Test("the old connection's last pictures come out behind the new one's first sound", arguments: [1, 2, 4])
    func stragglers(pictures: Int) {
        let read = Self.count(8)
        let first: [Sent] = Self.old + Array(Self.new.prefix(read))
        let last = Array(Self.new.dropFirst(read).filter { $0.stream == 0 }.prefix(pictures))
        let again: [Sent] = Array(Self.old.suffix(Self.count(9))) + Self.new
        let sound = Array(again.prefix(12).filter { $0.stream == 1 }), rest = again.prefix(12).filter { $0.stream == 0 }
        let second: [Sent] = sound + last + rest + Array(again.dropFirst(12))
        let out = Self.read(first, then: second, damagedEnd: Sent(stream: 0, ticks: last[0].ticks - 3_600, media: 9))
        #expect(out.filter { $0.stream == 0 } == (Self.old + Self.new).filter { $0.stream == 0 })
        #expect(out.filter { $0.stream == 1 } == (Self.old + Self.new).filter { $0.stream == 1 })
    }

    @Test("a gap in a file that airs over and over drops nothing", arguments: [0.5, 2.0, 5.0, 9.0, 12.0, 19.0], [false, true])
    func gapInALoopedFile(gap: Double, isCut: Bool) {
        let file = Self.program(from: 1.4, seconds: 28, media: 1)
        let airings: [Sent] = file + file + file
        let read = Self.count(28 + 8)
        let second = Array(airings[(read + Self.count(gap))...])
        let cut: Sent? = isCut ? Sent(stream: 0, ticks: airings[read].ticks, media: 9) : nil
        let out = Self.read(Array(airings[..<read]), then: second, damagedEnd: cut)
        #expect(out.filter { $0.media != 9 } == Array(airings[..<read]) + second)
    }

    @Test("a short program that ends with the connection does not hold back the next one's sound")
    func logThatEndsWithAProgram() {
        let short = Self.program(from: 1.4, seconds: 8, media: 2), next = Self.program(from: 1.4, seconds: 20, media: 3)
        let second: [Sent] = Array(Self.old.suffix(Self.count(9))) + short + next
        #expect(Self.read(Self.old + short, then: second) == Self.old + short + next)
    }

    @Test("a hole is measured in source time, whatever the picture rate")
    func holeAtFiftyPicturesASecond() {
        func fifty(_ from: Double, _ seconds: Double, _ media: Int) -> [Sent] {
            (0..<Int(seconds * 50)).map { Sent(stream: 0, ticks: Int64((from + Double($0) / 50) * 90_000), media: media) }
        }
        let old = fifty(1_320, 25, 1), new = fifty(1.4, 20, 2)
        let first: [Sent] = Array(old[..<800]) + Array(old[1_000...]) + Array(new.prefix(400))
        let second: [Sent] = Array(old.suffix(600)) + new
        #expect(Self.read(first, then: second) == first + Array(new.dropFirst(400)))
    }

    @Test("other media held behind a repeat survives a second new connection")
    func undecidedMediaSurvivesAReconnect() {
        let filter = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        let first: [Sent] = Self.old + Array(Self.new.prefix(Self.count(20)))
        let other = Self.program(from: 1.4, seconds: 12, media: 5)
        let second: [Sent] = Array(Self.old.suffix(Self.count(9))) + Array(other.prefix(Self.count(3)))
        // `read` flushes at its end, so this one is fed by hand up to the second reconnect.
        var out: [Sent] = []
        func offer(_ sent: Sent, _ at: Date?) {
            var packets = [filter.offer(Self.packet(sent), reconnectedAt: at, now: 100)].compactMap { $0 }
            while let ready = filter.nextReady() { packets.append(ready) }
            for packet in packets {
                let media = packet.pointee.data!.withMemoryRebound(to: Int64.self, capacity: 1) { Int($0.pointee) }
                out.append(Sent(stream: packet.pointee.stream_index, ticks: packet.pointee.dts, media: media))
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                trackedPacketFree(&owned)
            }
        }
        for sent in first { offer(sent, nil) }
        let connection = Date()
        for sent in second { offer(sent, connection) }
        for sent in other.dropFirst(Self.count(3)) { offer(sent, connection.addingTimeInterval(1)) }
        #expect(out == first + other)
    }

    @Test("damaged pictures behind the end of a repeat go on")
    func damagedPicturesBehindTheRepeat() {
        let filter = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        let connection = Date()
        var passed = 0
        func offer(_ sent: Sent, _ at: Date?, damaged: Bool) {
            var packets = [filter.offer(Self.packet(sent, damaged: damaged), reconnectedAt: at, now: 100)].compactMap { $0 }
            while let ready = filter.nextReady() { packets.append(ready) }
            for packet in packets {
                if packet.pointee.flags & AV_PKT_FLAG_CORRUPT != 0 { passed += 1 }
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                trackedPacketFree(&owned)
            }
        }
        for sent in Self.old + Self.new.prefix(Self.count(8)) { offer(sent, nil, damaged: false) }
        let again: [Sent] = Array(Self.old.suffix(Self.count(9))) + Array(Self.new.prefix(Self.count(8)))
        for sent in again { offer(sent, connection, damaged: false) }
        let behind = Self.new[Self.count(8)..<Self.count(10)].filter { $0.stream == 0 }
        for sent in behind { offer(sent, connection, damaged: true) }
        #expect(passed == behind.count)
    }

    @Test("a gap in a looped file that is a little longer than the log drops nothing", arguments: [61.0, 62.0, 66.0])
    func gapInALongLoopedFile(length: Double) {
        let file = Self.program(from: 1.4, seconds: length, media: 1)
        let airings: [Sent] = file + file
        let read = Self.count(length + 8)
        let second = Array(airings[(read + Self.count(3))...])
        #expect(Self.read(Array(airings[..<read]), then: second) == Array(airings[..<read]) + second)
    }

    /// Feeds packets one second apart from `100` on and returns how many are out before `flush`.
    private static func outWithoutFlush(_ first: [Sent], then second: [(sent: Sent, isDamaged: Bool)], secondsPerPacket: Double) -> Int {
        let filter = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        let connection = Date()
        var out = 0, now = 100.0
        func offer(_ sent: Sent, _ at: Date?, _ isDamaged: Bool) {
            var packets = [filter.offer(packet(sent, damaged: isDamaged), reconnectedAt: at, now: now)].compactMap { $0 }
            while let ready = filter.nextReady() { packets.append(ready) }
            out += packets.count
            for packet in packets {
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                trackedPacketFree(&owned)
            }
        }
        for sent in first { offer(sent, nil, false) }
        for (sent, isDamaged) in second { now += secondsPerPacket; offer(sent, connection, isDamaged) }
        return out
    }

    @Test("sound that is held behind a repeat is let go when the picture stops")
    func pictureStopsBehindARepeat() {
        let first: [Sent] = Self.old + Array(Self.new.prefix(Self.count(20)))
        let other = Self.program(from: 1.4, seconds: 20, media: 5).filter { $0.stream == 1 }
        let second = Array(Self.old.suffix(Self.count(9))) + other
        // 9 s of the repeat, then 1000 packets of new sound: the hold ends 5 s in, the rest passes.
        let out = Self.outWithoutFlush(first, then: second.map { ($0, false) }, secondsPerPacket: 0.006)
        #expect(out == first.count + other.count)
    }

    @Test("a run of damaged pictures from inside a repeat into new media is let go")
    func damagedRunAcrossTheEnd() {
        let first: [Sent] = Self.old + Array(Self.new.prefix(Self.count(8)))
        let next = Self.program(from: 1.4, seconds: 20, media: 3)
        let again = Array(Self.old.suffix(Self.count(9))) + Array(Self.new.prefix(Self.count(7)))
        let second = again.map { (sent: $0, isDamaged: false) } + next.map { (sent: $0, isDamaged: $0.stream == 0) }
        #expect(Self.outWithoutFlush(first, then: second, secondsPerPacket: 0.006) == first.count + next.count)
    }

    @Test("a gap on a channel that loops several files drops nothing", arguments: [3.0, 15.0, 25.0])
    func gapInALoopOfFiles(gap: Double) {
        let files: [Sent] = Self.program(from: 1.4, seconds: 20, media: 1) + Self.program(from: 1.4, seconds: 20, media: 2)
        let airings: [Sent] = files + files + files
        let read = Self.count(40 + 28)
        let second = Array(airings[(read + Self.count(gap))...])
        #expect(Self.read(Array(airings[..<read]), then: second) == Array(airings[..<read]) + second)
    }

    @Test("a file that airs a second time at the pace of live is let go within seconds")
    func secondAiringAtThePaceOfLive() {
        let first: [Sent] = Self.program(from: 1_320, seconds: 20, media: 1) + Self.program(from: 1.4, seconds: 8, media: 2)
        // The connection is replaced, and the first file comes again. Nothing in it tells a repeat from an airing.
        let again = Array(Self.program(from: 1_320, seconds: 20, media: 1).dropFirst(Self.count(2)))
        let out = Self.read(first, then: again, secondsPerPacket: 1 / Double(Self.count(1)))
        let lost = first.count + again.count - out.count
        #expect(lost > 0 && lost <= Self.count(LiveProgramReplayFilter<UnsafeMutablePointer<AVPacket>>.paceSeconds + 0.5))
    }

    @Test("a repeat that comes in one piece is dropped in full however long it takes to read")
    func repeatFasterThanLive() {
        let first = Self.old + Array(Self.new.prefix(Self.count(20)))
        let second: [Sent] = Array(Self.old.suffix(Self.count(20))) + Self.new
        // Four times the pace of live: 40 s of repeat in 10 s.
        #expect(Self.read(first, then: second, secondsPerPacket: 0.25 / Double(Self.count(1))) == Self.old + Self.new)
    }

    /// 50 packets a second of a third stream beside a program.
    private static func third(from start: Double, seconds: Double, media: Int) -> [Sent] {
        (0..<Int(seconds * 50)).map { Sent(stream: 2, ticks: Int64((start + Double($0) / 50) * 90_000), media: media) }
    }

    @Test("a repeat inside one program is taken out of the streams the replay guard does not compare")
    func otherStreamsInsideOneProgram() {
        let filter = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        filter.guardedStream = 1
        let sound = Self.third(from: 1.4, seconds: 30, media: 2)
        func mixed(_ range: Range<Double>) -> [Sent] {
            let both: [Sent] = Self.new + sound
            let low = Int64((1.4 + range.lowerBound) * 90_000), high = Int64((1.4 + range.upperBound) * 90_000)
            return both.filter { $0.ticks >= low && $0.ticks < high }.sorted { $0.ticks < $1.ticks }
        }
        let first = mixed(0..<15)
        let out = Self.read(first, then: mixed(7..<25), filter: filter)
        #expect(out.filter { $0.stream == 2 } == mixed(0..<25).filter { $0.stream == 2 })
        // The guard behind this filter sees the repeat of the other two.
        #expect(out.filter { $0.stream != 2 } == (first + mixed(7..<25)).filter { $0.stream != 2 })
    }

    @Test("a repeat inside the program does not hide one from before the restart behind the next connection")
    func twoConnectionsWithARepeatEach() {
        let filter = Filter(isTransportClock: true, mainStream: 0, carryOverBytes: 0, packet: { $0 })
        let first: [Sent] = Self.old + Array(Self.new.prefix(Self.count(12)))
        // 5 s back in the same program, and dead again after 3 s.
        let second = Array(Self.new.dropFirst(Self.count(7)).prefix(Self.count(3)))
        var out = Self.read(first, then: second, filter: filter)
        #expect(out == first + second)
        out = Self.read([], then: Array(Self.old.suffix(Self.count(9))) + Self.new, filter: filter)
        #expect(out == Array(Self.new.dropFirst(Self.count(12))))
    }

    @Test("a lineup of programs that comes round after minutes is no loop")
    func lineupThatRepeats() {
        let lineup: [Sent] = (1...7).flatMap { Self.program(from: 1.4, seconds: 35, media: $0) }
        let airings: [Sent] = lineup + lineup
        // The connection is replaced 3 s into the third program of the second round and resumes 12 s back.
        let read = Self.count(35 * 9 + 3)
        let second = Array(airings[(read - Self.count(12))...])
        #expect(Self.read(Array(airings[..<read]), then: second) == airings)
    }

    @Test("a connection that is cut when only the sound has crossed the restart", arguments: [1, 3, 20], [false, true])
    func cutRightAtTheRestart(sounds: Int, isPictureCut: Bool) {
        // The new program's sound is ahead of its first picture, which is lost or cut in two.
        let crossed = Array(Self.new.filter { $0.stream == 1 }.prefix(sounds))
        let first: [Sent] = Self.old + crossed
        let second: [Sent] = Array(Self.old.suffix(Self.count(9))) + Self.new
        let cut: Sent? = isPictureCut ? Sent(stream: 0, ticks: Self.new[0].ticks, media: 9) : nil
        let out = Self.read(first, then: second, damagedEnd: cut)
        for stream in Int32(0)...1 {
            #expect(out.filter { $0.stream == stream } == (Self.old + Self.new).filter { $0.stream == stream })
        }
    }

    @Test("a connection that is cut right at the restart and carries on drops nothing")
    func cutRightAtTheRestartAndCarriesOn() {
        let sound = Self.new.filter { $0.stream == 1 }
        let first: [Sent] = Self.old + Array(sound.prefix(5))
        let second: [Sent] = Array(Self.new.dropFirst(6)).filter { $0.stream == 0 || !first.contains($0) }
        #expect(Self.read(first, then: second) == first + second)
    }

    @Test("sound that always had a clock of its own does not make the picture's program an earlier one")
    func soundWithItsOwnClock() {
        func apart(_ range: Range<Double>) -> [Sent] {
            Self.program(from: 1.4 + range.lowerBound, seconds: range.upperBound - range.lowerBound, media: 2).map {
                $0.stream == 0 ? $0 : Sent(stream: 1, ticks: $0.ticks + 90_000 * 5_000, media: 2)
            }
        }
        let first = apart(0..<20), second = apart(12..<30)
        // A repeat inside one program stays with the replay guard.
        #expect(Self.read(first, then: second) == first + second)
    }

    @Test("the new program's second picture comes out behind the new connection's first sound", arguments: [1, 2, 5])
    func pictureOfTheNewProgramAsAStraggler(pictures: Int) {
        let sound = Self.new.filter { $0.stream == 1 }, picture = Self.new.filter { $0.stream == 0 }
        let first: [Sent] = Self.old + Array(sound.prefix(pictures * 2 + 2))
        let again: [Sent] = Array(Self.old.suffix(Self.count(9))) + Self.new
        let opening = Array(again.prefix(6))
        let second: [Sent] = opening.filter { $0.stream == 1 } + Array(picture[1...pictures]) + opening.filter { $0.stream == 0 }
            + Array(again.dropFirst(6))
        // The first one, a keyframe, was cut in two.
        let out = Self.read(first, then: second, damagedEnd: Sent(stream: 0, ticks: picture[0].ticks, media: 9))
        for stream in Int32(0)...1 {
            #expect(out.filter { $0.stream == stream } == (Self.old + Self.new).filter { $0.stream == stream })
        }
    }
}
