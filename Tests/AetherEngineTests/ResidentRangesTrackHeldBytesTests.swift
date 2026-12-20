import Testing
@testable import AetherEngine

/// Shared source bytes: the interval set that says which bytes of a source the store holds.
@Suite("Resident ranges track held bytes", .timeLimit(.minutes(3)))
struct ResidentRangesTrackHeldBytesTests {

    @Test("inserts merge overlapping and adjacent ranges, and keep gaps")
    func insertMerges() {
        var r = ResidentRanges()
        r.insert(10..<20)
        r.insert(30..<40)
        #expect(r.ranges == [10..<20, 30..<40])
        r.insert(20..<25)           // adjacent on the left
        #expect(r.ranges == [10..<25, 30..<40])
        r.insert(24..<31)           // bridges the gap
        #expect(r.ranges == [10..<40])
        r.insert(0..<5)
        r.insert(50..<60)
        #expect(r.ranges == [0..<5, 10..<40, 50..<60])
        #expect(r.byteCount == 5 + 30 + 10)
    }

    @Test("remove splits a range and drops whole ones")
    func removeSplits() {
        var r = ResidentRanges()
        r.insert(0..<100)
        r.remove(40..<60)
        #expect(r.ranges == [0..<40, 60..<100])
        r.remove(0..<40)
        #expect(r.ranges == [60..<100])
        r.remove(50..<200)
        #expect(r.isEmpty)
    }

    @Test("run, first hole, contains and the next start answer from the held set")
    func coverageQueries() {
        var r = ResidentRanges()
        r.insert(0..<4_194_304)             // one full 4 MiB block
        r.insert(4_194_304..<4_200_000)     // a partial second block, merged
        r.insert(8_388_608..<8_388_700)
        #expect(r.run(from: 0) == 4_200_000)
        #expect(r.run(from: 4_194_000, limit: 4_194_400) == 400)
        #expect(r.run(from: 4_200_000) == 0)
        #expect(r.firstHole(from: 0, limit: 9_000_000) == 4_200_000)
        #expect(r.firstHole(from: 8_388_608, limit: 8_388_700) == nil)
        #expect(r.contains(100..<4_199_999))
        #expect(!r.contains(4_199_999..<4_200_001))
        #expect(r.nextStart(after: 4_200_000) == 8_388_608)
        #expect(r.nextStart(after: 100) == 8_388_608)
        #expect(r.nextStart(after: 8_388_650) == nil)
        #expect(r.overlap(with: 4_199_000..<8_388_610) == 1_000 + 2)
    }
}
