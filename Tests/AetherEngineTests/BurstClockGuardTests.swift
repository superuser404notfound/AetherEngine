import Foundation
import Testing
@testable import AetherEngine

@Suite("AE#1302 bursts only go out while the output runs on the HDMI clock", .timeLimit(.minutes(3)))
struct BurstClockGuardTests {
    private static let hdmi = 1.0000023
    private static let cycle = 0.02

    /// `#expect` cannot call a mutating method in place.
    private func carries(_ clock: inout BurstClockGuard, _ rateScalar: Double?) -> Bool {
        clock.cycle(rateScalar: rateScalar, seconds: Self.cycle)
    }

    @Test("nothing goes out before the HDMI clock has shown itself")
    func waits() {
        var clock = BurstClockGuard()
        let answers = [1, Self.hdmi, Self.hdmi, Self.hdmi].map { carries(&clock, $0) }
        #expect(answers == [false, false, false, true], "one odd cycle proves nothing")
        #expect(clock.state == .open)
    }

    @Test("the time-sync clock never opens it, and gives up after the patience")
    func timeSyncFails() {
        var clock = BurstClockGuard()
        var seconds = 0.0
        while clock.state == .waiting, seconds < 10 {
            let carried = carries(&clock, 1)
            #expect(!carried)
            seconds += Self.cycle
        }
        #expect(clock.state == .failed)
        #expect(abs(seconds - BurstClockGuard.patienceSeconds) < 2 * Self.cycle)
        #expect(!clock.opened)
        let late = carries(&clock, Self.hdmi)
        #expect(!late, "a late clock does not start mid-rebuild")
    }

    @Test("an unreadable clock counts as the wrong one")
    func unreadable() {
        var clock = BurstClockGuard()
        let answers = (0..<200).map { _ in carries(&clock, nil) }
        #expect(!answers.contains(true))
        #expect(clock.state == .failed)
    }

    @Test("losing the clock while bursts play closes it for good, a short run of ones does not")
    func losesTheClock() {
        var clock = BurstClockGuard()
        for _ in 0..<10 { _ = carries(&clock, Self.hdmi) }
        let short = ([1, 1, 1, 1, 1, Self.hdmi] as [Double]).map { carries(&clock, $0) }
        #expect(!short.contains(false))
        var carried = 0
        while carries(&clock, 1), carried < 1000 { carried += 1 }
        #expect(Double(carried) * Self.cycle <= BurstClockGuard.lossSeconds + 2 * Self.cycle)
        #expect(clock.state == .failed)
        #expect(clock.opened)
        let again = carries(&clock, Self.hdmi)
        #expect(!again)
    }
}

@Suite("AE#1302 a MAT link still held from Atmos is not Continuous Audio", .timeLimit(.minutes(3)))
struct MATLeaveTests {
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int]
        private(set) var count = 0
        init(_ values: [Int]) { self.values = values }
        func next() -> Int {
            lock.withLock {
                count += 1
                return values.count > 1 ? values.removeFirst() : values[0]
            }
        }
    }

    private func channels(_ reads: Reads, tries: Int, current: Bool = true) async -> Int {
        await BitstreamOutput.channelsOnceMATLeaves(tries: tries, pause: .milliseconds(1),
                                                    stillCurrent: { current }, read: { reads.next() })
    }

    @Test("a link that leaves late is waited for")
    func leavesLate() async {
        let reads = Reads([32, 32, 32, 2])
        #expect(await channels(reads, tries: 8) == 2)
        #expect(reads.count == 4)
    }

    @Test("one that never leaves is the setting, after the last try")
    func neverLeaves() async {
        let reads = Reads([32])
        #expect(await channels(reads, tries: 8) == 32)
        #expect(reads.count == 8)
    }

    @Test("a playing session and a replaced load read once")
    func readOnce() async {
        let playing = Reads([32, 2])
        #expect(await channels(playing, tries: 1) == 32)
        let replaced = Reads([32, 2])
        #expect(await channels(replaced, tries: 8, current: false) == 32)
        #expect(replaced.count == 1)
    }
}
