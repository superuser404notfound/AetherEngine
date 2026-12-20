// AE#1262: AVPlayer plays stream-copy audio as one run of decoded samples and ignores timestamp steps,
// so 12 ms steps every 6.4 s put the sound 588 ms ahead of the picture after 317 s. The ledger adds a
// silent frame whenever the timestamps have run a whole frame ahead of the decoded sound.
import Testing
import AetherLibavutil
@testable import AetherEngine

@Suite("Audio cadence ledger", .timeLimit(.minutes(3)))
struct AudioCadenceLedgerTests {
    private let tb48k = AVRational(num: 1, den: 48000)

    private func ledger(_ tb: AVRational? = nil) -> AudioCadenceLedger {
        AudioCadenceLedger(frameSamples: 1024, sampleRate: 48000, timeBase: tb ?? tb48k)!
    }

    /// Feeds packets at `dts` and returns the silent frames written in total.
    private func run(_ ledger: inout AudioCadenceLedger, _ stamps: [Int64]) -> Int {
        var silent = 0
        for dts in stamps {
            if let fill = ledger.fill(before: dts) {
                #expect(fill.timestamps.allSatisfy { $0 < dts })
                #expect(zip(fill.timestamps, fill.timestamps.dropFirst()).allSatisfy { $0 < $1 })
                ledger.noteSilence(frames: fill.timestamps.count)
                silent += fill.timestamps.count
            }
            ledger.noteWritten(dts: dts)
        }
        return silent
    }

    @Test("A steady track gets no silence")
    func steady() {
        var l = ledger()
        #expect(run(&l, (0..<15_000).map { Int64($0) * 1024 }) == 0)
    }

    @Test("The issue's synthetic file: 49 steps of 12 ms end within one frame of the timestamps")
    func syntheticSteps() {
        var l = ledger()
        // setts: +576 ticks every 300 packets, from packet 1 on, like the reporter's adjusted.mp4.
        let stamps: [Int64] = (0..<15_000).map { (n: Int) -> Int64 in
            let steps = Int64(max(n - 1, 0) / 300)
            return Int64(n) * 1024 + 576 * steps
        }
        let silent = run(&l, stamps)
        // 49 * 576 = 28,224 samples ahead, 27.56 frames.
        #expect(silent == 27)
        let decoded = Int64(15_000 + silent) * 1024
        let timestamped = stamps.last! + 1024
        #expect(timestamped - decoded >= 0)
        #expect(timestamped - decoded < 1024)
    }

    @Test("Matroska's 1 ms grid is no drift")
    func millisecondGrid() {
        var l = ledger(AVRational(num: 1, den: 1000))
        // 21.333 ms frames rounded to whole milliseconds.
        let stamps: [Int64] = (0..<20_000).map { (n: Int) -> Int64 in Int64((Double(n) * 1024.0 / 48.0).rounded()) }
        #expect(run(&l, stamps) == 0)
    }

    @Test("Timestamps that run behind are left alone")
    func behind() {
        var l = ledger()
        #expect(run(&l, (0..<5_000).map { Int64($0) * 1000 }) == 0)
    }

    @Test("A steady run-ahead past the budget is not chopped into silence")
    func budget() {
        var l = ledger()
        // 10 % ahead: a header that names the wrong rate, not steps. The grace covers a few frames,
        // then the ledger gives up instead of putting a gap into every second.
        let silent = run(&l, (0..<10_000).map { Int64($0) * 1126 })
        #expect(silent * 1024 <= 20_000)
        #expect(l.gaveUp)
    }

    @Test("An early step past the share still fits the grace")
    func earlyStep() {
        var l = ledger()
        // 50 ms ahead one second in.
        let stamps: [Int64] = (0..<200).map { (n: Int) -> Int64 in Int64(n) * 1024 + (n >= 47 ? 2400 : 0) }
        #expect(run(&l, stamps) == 2)
        #expect(!l.gaveUp)
    }

    @Test("A hole an MP4 frame duration hid is filled whatever the budget")
    func hole() {
        var l = ledger()
        _ = run(&l, (0..<10).map { Int64($0) * 1024 })
        let fill = l.fill(before: 10 * 1024 + 48_000)
        #expect(fill?.isHole == true)
        #expect(fill?.timestamps.count == 46)
    }

    @Test("The packet before a fill learns where the silence starts, and the ledger stays as it was")
    func fillStartPeek() {
        var l = ledger()
        // The issue's pattern: two 12 ms steps put the next packet a whole frame ahead.
        _ = run(&l, [0, 1024, 2048 + 576])
        let last: Int64 = 3072 + 576
        #expect(l.fill(before: last) == nil)
        let next = last + 1024 + 576
        #expect(l.fillStart(afterWriting: last, before: next) == last + 1024)
        // Peeking twice gives the same answer: nothing was counted.
        #expect(l.fillStart(afterWriting: last, before: next) == last + 1024)
        // On cadence, nothing to shorten.
        #expect(l.fillStart(afterWriting: last, before: last + 1024) == nil)
        l.noteWritten(dts: last)
        #expect(l.fill(before: next)?.timestamps == [last + 1024])
    }

    @Test("A jump far behind or past the cap starts counting over")
    func reanchor() {
        var l = ledger()
        _ = run(&l, (0..<10).map { Int64($0) * 1024 })
        #expect(l.fill(before: 48_000 * 700) == nil)
        l.noteWritten(dts: 48_000 * 700)
        #expect(l.fill(before: 48_000 * 700 + 1024) == nil)
    }
}
