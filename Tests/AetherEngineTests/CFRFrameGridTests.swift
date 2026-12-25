// AE#886: a constant-rate track on Matroska's 1 ms time base is muxed on its exact frame grid.
import Foundation
import Testing
import AetherLibavutil
@testable import AetherEngine

@Suite("CFRFrameGrid (AE#886)", .timeLimit(.minutes(3)))
struct CFRFrameGridTests {
    private let ms = AVRational(num: 1, den: 1000)

    /// What mkvmerge writes for frame `n` of a track starting at `origin` ms.
    private func matroskaPts(_ n: Int64, rate: Double, origin: Int64 = 0) -> Int64 {
        origin + Int64((Double(n) * 1000 / rate).rounded())
    }

    @Test("23.976 on 1 ms gets 1/24000 with 1001 ticks a frame")
    func grid23976() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        #expect(grid.outputTimeBase.num == 1 && grid.outputTimeBase.den == 24000)
        #expect(grid.frameTicks == 1001)
    }

    @Test("24, 29.97, 30, 59.94 and 60 get a grid; 25 and 50 fit 1 ms and do not")
    func whichRatesGetAGrid() {
        func frame(_ num: Int32, _ den: Int32) -> Int64? {
            CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: num, den: den), startPts: 0)?.frameTicks
        }
        #expect(frame(24, 1) == 1000)
        #expect(frame(30000, 1001) == 1001)
        #expect(frame(30, 1) == 1000)
        #expect(frame(60000, 1001) == 1001)
        #expect(frame(60, 1) == 1000)
        #expect(frame(25, 1) == nil)
        #expect(frame(50, 1) == nil)
    }

    @Test("A fine time base, an odd rate or a missing rate gets no grid")
    func noGrid() {
        let rate = AVRational(num: 24000, den: 1001)
        #expect(CFRFrameGrid.make(sourceTimeBase: AVRational(num: 1, den: 90000), frameRate: rate, startPts: 0) == nil)
        #expect(CFRFrameGrid.make(sourceTimeBase: AVRational(num: 1, den: 16000), frameRate: rate, startPts: 0) == nil)
        #expect(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 2397, den: 100), startPts: 0) == nil)
        #expect(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 0, den: 1), startPts: 0) == nil)
    }

    @Test("24.000 and 23.976 are never confused")
    func ratesStayApart() throws {
        let grid24 = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24, den: 1), startPts: 0))
        let grid23 = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        #expect(grid24.frameTicks == 1000)
        #expect(grid23.frameTicks == 1001)
    }

    @Test("Millisecond-rounded 23.976 frames land on exact 1001-tick steps across two hours")
    func snapsRoundedFrames() throws {
        let rate = 24000.0 / 1001.0
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        for n in stride(from: Int64(0), to: 172_800, by: 7) {
            #expect(grid.snap(matroskaPts(n, rate: rate)) == n * 1001)
        }
    }

    @Test("The origin is the stream's start time")
    func originFromStartTime() throws {
        let rate = 24000.0 / 1001.0
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 1400))
        for n: Int64 in [0, 1, 2, 3, 1000, 50_001] {
            #expect(grid.snap(matroskaPts(n, rate: rate, origin: 1400)) == 1400 * 24 + n * 1001)
        }
    }

    @Test("A timestamp more than one source tick off the grid keeps its own time")
    func offGridPassesThrough() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        // Frame 1 is 41.708 ms; one source tick is 24 output ticks.
        #expect(grid.snap(41) == 1001)
        #expect(grid.snap(42) == 1001)
        #expect(grid.snap(43) == nil)
        #expect(grid.snap(20) == nil)
        #expect(grid.snap(Int64.min) == nil)
    }

    @Test("A packet keeps reorder order, its DTS never passes its PTS, and the shift moves both")
    func placePacket() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        let b = try #require(grid.place(pts: 125, dts: 83, duration: 42, shift: 0))
        #expect(b.pts == 3003 && b.dts == 2002 && b.duration == 1001)
        // DTS repaired off the grid (lastValidDts + 1) stays where the rescale puts it.
        let head = try #require(grid.place(pts: 42, dts: 2, duration: 41, shift: 0))
        #expect(head.pts == 1001 && head.dts == 48)
        // A DTS that rounds onto the PTS slot or past it is held at the PTS.
        let flat = try #require(grid.place(pts: 42, dts: 43, duration: 42, shift: 0))
        #expect(flat.dts <= flat.pts)
        // Item axis = source - shift; the grid is decided on the source axis.
        let shifted = try #require(grid.place(pts: 125 - 1400, dts: 83 - 1400, duration: 42, shift: 1400))
        #expect(shifted.pts == 3003 - 1400 * 24 && shifted.dts == 2002 - 1400 * 24)
        #expect(grid.place(pts: 20, dts: 20, duration: 42, shift: 0) == nil)
    }

    @Test("A duration that is not one frame is rescaled, not replaced")
    func durationKeptWhenNotAFrame() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        #expect(grid.place(pts: 42, dts: 42, duration: 84, shift: 0)?.duration == Int64(84 * 24))
        #expect(grid.place(pts: 42, dts: 42, duration: 0, shift: 0)?.duration == 0)
    }

    // A track whose frames are a hair longer than 1001/24000 s (41.70839 ms rather than 41.70833: measured on a
    // real Blu-ray remux) drifts off a grid anchored at the stream's start: about 1.3 ms after 12 minutes and
    // 6 ms after an hour. Anchored, most of its frames are then more than one source tick from every slot and are
    // passed through unsnapped, between neighbours that did snap.
    private func driftingPts(_ n: Int64) -> Int64 {
        Int64((Double(n) * 41.70839).rounded())
    }

    @Test("An anchored grid loses a slowly drifting track")
    func anchoredGridLosesADriftingTrack() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        let from: Int64 = 18_000   // 12.5 minutes in
        let missed = (from..<from + 1200).filter { grid.snap(driftingPts($0)) == nil }.count
        #expect(missed > 300)
    }

    /// Frames per segment in these tests: six seconds at 23.976.
    private let segmentFrames: Int64 = 144

    /// What a producer writes for frames `range`, in decode order `range`, opening a segment every
    /// `segmentFrames` frames the way the producer does at each cut.
    private func produce(_ grid: CFRFrameGrid, _ range: Range<Int64>, pts: (Int64) -> Int64) -> [Int64?] {
        range.map { n in
            grid.beginSegment(Int(n / segmentFrames))
            return grid.snap(pts(n))
        }
    }

    @Test("A tracking grid follows the drift: every frame lands on an exact 1001-tick step")
    func trackingGridFollowsDrift() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        // A producer that starts 12.5 minutes in (a resume or a seek), then plays for an hour.
        let from: Int64 = 18_000
        let placed = produce(anchored.trackingCopy(), from..<from + 86_400, pts: driftingPts)
        for (i, slot) in placed.enumerated() {
            let n = from + Int64(i)
            // The slot is the frame's own: tracking never renumbers frames inside the limit.
            #expect(slot == n * 1001, "frame \(n)")
        }
    }

    @Test("A tracking grid still passes a real irregularity through")
    func trackingGridKeepsIrregularFramesOffGrid() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        for n: Int64 in 0..<200 { _ = grid.snap(driftingPts(n)) }
        // Half a frame late: an edit or a variable-rate stretch, not rounding.
        let irregular = grid.snap(driftingPts(200) + 20)
        #expect(irregular == nil)
        // Two ticks off the band is irregular too, and does not widen it.
        #expect(grid.snap(driftingPts(201) + 2) == nil)
        // And the frames after it are still found.
        let next = grid.snap(driftingPts(202))
        #expect(next == Int64(202 * 1001))
    }

    @Test("Frames arrive in decode order: a B-frame's earlier time does not disturb the tracking")
    func trackingGridTakesDecodeOrder() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        let from: Int64 = 60_000
        // P b b P b b ...: each anchor is decoded before the two frames shown ahead of it.
        for group in stride(from: from, to: from + 3000, by: 3) {
            grid.beginSegment(Int(group / segmentFrames))
            for n in [group + 2, group, group + 1] {
                #expect(grid.snap(driftingPts(n)) == n * 1001, "frame \(n)")
            }
        }
    }

    @Test("An untracked grid behaves exactly as before")
    func anchoredGridIsUnchanged() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        #expect(grid.snap(41) == 1001)
        #expect(grid.snap(43) == nil)
        grid.beginSegment(1)
        #expect(grid.snap(43) == nil)
    }

    /// What a producer writes for frames `range` at `perSegment` frames a segment, unsnapped frames at
    /// their own rescaled time, so steps between neighbours can be checked.
    private func timeline(_ grid: CFRFrameGrid, _ range: Range<Int64>, perSegment: Int64, pts: (Int64) -> Int64) -> [Int64] {
        range.map { n in
            grid.beginSegment(Int(n / perSegment))
            return grid.snap(pts(n)) ?? grid.rescale(pts(n))
        }
    }

    // A producer that has played from the start and one that restarts at a segment write that segment the same
    // way, frame for frame, except while the track sits between three and five eighths of a slot from the slot
    // the continuous producer follows (AE#1273). There the restarted one takes the later slot, so its join to
    // the old producer's segments is a frame long at worst and never puts two frames on one time.
    @Test("A continuous producer and a restarted one agree, except a restart inside the carry, which goes one slot later")
    func continuousAndRestartedProducersAgree() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        // A fast drift, 2e-3 ms a frame: three eighths of a slot (15.6 ms) near frame 7,800, five eighths
        // (26.1 ms) near frame 13,000, where the band moves on one slot.
        func fastDrift(_ n: Int64) -> Int64 { Int64((Double(n) * (1001.0 / 24.0 + 0.002)).rounded()) }
        let total: Int64 = 30_000
        let continuous = produce(anchored.trackingCopy(), 0..<total, pts: fastDrift)
        var laterSegments = 0
        for start in stride(from: Int64(0), to: total, by: Int(segmentFrames)) {
            let restarted = produce(anchored.trackingCopy(), start..<min(start + segmentFrames, total), pts: fastDrift)
            let twin = Array(continuous[Int(start)..<Int(start) + restarted.count])
            // Only the first frame may differ (one of the two keeps its own time) ...
            if restarted.dropFirst() == twin.dropFirst() { continue }
            // ... or the restart sits one slot later, its first frame at its own time.
            laterSegments += 1
            #expect(restarted[0] == nil, "segment at frame \(start)")
            for (i, slot) in restarted.enumerated().dropFirst() {
                #expect(slot == twin[i].map { $0 + 1001 }, "frame \(start + Int64(i))")
            }
            // Joined to the old producer's segments, a restart never lands a frame on or before the last one.
            if start > 0, let last = continuous[Int(start) - 1] {
                #expect(anchored.rescale(fastDrift(start)) > last, "join at frame \(start)")
            }
        }
        #expect(laterSegments > 0)
        // The continuous producer never leaves the grid: every frame on its own slot up to five eighths, then
        // one slot on.
        for n: Int64 in 0..<12_900 { #expect(continuous[Int(n)] == n * 1001, "frame \(n)") }
        #expect(continuous.allSatisfy { $0 != nil })
        #expect(continuous[20_000] == Int64(20_001 * 1001))
    }

    // Brady3035's case: 60 fps on 1 ms runs a hair slow. With the opening limit alone, every segment between
    // three and five eighths of a frame (6.25 to 10.4 ms) fell back to the one-tick test and the whole stretch
    // went off the grid as 16 and 17 ms steps.
    @Test("A drifting 60 fps track stays on the grid through half a frame of drift (AE#1273)")
    func sixtyFPSStaysOnTheGridThroughHalfASlot() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 60, den: 1), startPts: 0))
        // 5e-4 ms a frame: 6.25 ms near frame 12,500, 8.3 ms near 16,700, 10.4 ms near 20,800.
        func slow(_ n: Int64) -> Int64 { Int64((Double(n) * (1000.0 / 60.0 + 0.0005)).rounded()) }
        let placed = timeline(anchored.trackingCopy(), 0..<40_000, perSegment: 120, pts: slow)
        let steps = zip(placed.dropFirst(), placed).map { $0 - $1 }
        let uneven = steps.enumerated().filter { $0.element != 1000 }
        // One move by a slot: a single step of two frames.
        #expect(uneven.count == 1, "\(uneven.prefix(8))")
        #expect(uneven.allSatisfy { (20_000..<22_000).contains($0.offset) && $0.element == 2000 })
    }

    @Test("A 60 fps track that runs fast moves back a slot without two frames on one time")
    func fastTrackMovesBackWithoutOverlap() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 60, den: 1), startPts: 0))
        func fast(_ n: Int64) -> Int64 { Int64((Double(n) * (1000.0 / 60.0 - 0.0005)).rounded()) }
        let total: Int64 = 40_080
        let continuous = timeline(anchored.trackingCopy(), 0..<total, perSegment: 120, pts: fast)
        let steps = zip(continuous.dropFirst(), continuous).map { $0 - $1 }
        #expect(steps.allSatisfy { $0 > 0 })
        let uneven = steps.filter { $0 != 1000 }
        #expect(uneven.count == 2)
        #expect(uneven.reduce(0, +) == 1000)
        // Every segment opens on a snapped frame: movenc pulls a fragment's first sample onto the previous
        // sample's end, so an opener at its own time would land a frame on a neighbour (review of AE#1273).
        let grid = anchored.trackingCopy()
        for n in Int64(0)..<total {
            grid.beginSegment(Int(n / 120))
            let placed = grid.snap(fast(n))
            if n % 120 == 0 { #expect(placed != nil, "segment at frame \(n)") }
        }
        // A track that runs fast is restarted on the same slots as its continuous twin. Only the first frame of
        // a restart inside the carry may keep its own time, and at the move the continuous producer's second
        // frame does, where the restarted one has no previous segment to step around.
        for start in stride(from: Int64(0), to: total, by: 120) {
            let restarted = timeline(anchored.trackingCopy(), start..<start + 120, perSegment: 120, pts: fast)
            let moves = continuous[Int(start)..<Int(start) + 120].contains { $0 % 1000 != 0 }
            for (i, time) in restarted.enumerated().dropFirst(moves ? 2 : 1) {
                #expect(time == continuous[Int(start) + i], "frame \(start + Int64(i))")
            }
        }
    }

    // Brady3035's measurement: `aetherctl serve --start-position` 55 minutes into a 2 ppm file, a fresh producer
    // between three and five eighths. Before, the whole window was off the grid.
    @Test("A producer started between three and five eighths of a frame out snaps from the second frame on")
    func restartInsideTheCarrySnaps() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 60, den: 1), startPts: 0))
        func slow(_ n: Int64) -> Int64 { Int64((Double(n) * (1000.0 / 60.0) * (1 + 2e-6)).rounded()) }
        for minutes: Int64 in [55, 60, 69, 75] {
            let from = minutes * 3600
            let placed = timeline(anchored.trackingCopy(), from..<from + 1800, perSegment: 120, pts: slow)
            let steps = zip(placed.dropFirst(), placed).map { $0 - $1 }
            #expect(steps.dropFirst().allSatisfy { $0 == 1000 }, "\(minutes) min")
        }
    }

    // An edit (or a joined file) shifts the track against the grid. The band of the segment the shift lands in
    // no longer fits, and that looks like a section at another rate (AE#1376), so the segment after it is only
    // watched. It is regular, so the one after that opens its band again.
    @Test("A shift in the track's phase is caught one regular segment later")
    func phaseShiftIsCaughtAfterOneRegularSegment() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        let edit: Int64 = 5_000
        func shifted(_ n: Int64) -> Int64 { matroskaPts(n, rate: 24000.0 / 1001.0) + (n >= edit ? 10 : 0) }
        let placed = produce(anchored.trackingCopy(), 0..<10_000, pts: shifted)
        let firstFullSegment = (edit / segmentFrames + 2) * segmentFrames
        // Until then every frame is within a tick of its own time.
        for n in edit + 3..<firstFullSegment {
            let time = placed[Int(n)] ?? anchored.rescale(shifted(n))
            #expect(abs(time - anchored.rescale(shifted(n))) <= 24, "frame \(n)")
        }
        for n in firstFullSegment..<10_000 { #expect(placed[Int(n)] == n * 1001, "frame \(n)") }
        // Frames before the edit stayed on the grid too.
        for n in 0..<edit { #expect(placed[Int(n)] == n * 1001, "frame \(n)") }
    }

    // An edit at a cut that moves the track back by most of a frame. The new segment's first frame would land
    // on the previous segment's last slot and keeps its own time; the frames after it snap, because the
    // spacing across the cut is not this segment's own (review of AE#1273: it held them back for 32 frames).
    @Test("An edit at a cut does not hold the next segment off the grid")
    func editAtACutSnapsFromTheSecondFrame() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        let cut = segmentFrames * 10
        func edited(_ n: Int64) -> Int64 { matroskaPts(n, rate: 24000.0 / 1001.0) - (n >= cut ? 35 : 0) }
        let placed = produce(anchored.trackingCopy(), 0..<cut + segmentFrames, pts: edited)
        for n in cut + 1..<cut + segmentFrames {
            #expect(placed[Int(n)] != nil, "frame \(n)")
        }
        #expect(placed[Int(cut)] != placed[Int(cut - 1)])
    }

    @Test("Only a band past half a slot marks its segment contested")
    func contestedSegments() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 60, den: 1), startPts: 0))
        func slow(_ n: Int64) -> Int64 { Int64((Double(n) * (1000.0 / 60.0 + 0.0005)).rounded()) }
        let grid = anchored.trackingCopy()
        var contested: [Int] = []
        for n in Int64(0)..<30_000 {
            let segment = Int(n / 120)
            if n % 120 == 0, segment > 0, grid.bandWasContested(segment: segment - 1) { contested.append(segment - 1) }
            grid.beginSegment(segment)
            _ = grid.snap(slow(n))
        }
        // Half a slot (8.33 ms) near frame 16,700, the move near 20,800: only the segments in between.
        #expect(!contested.isEmpty)
        // Within two source ticks of half a slot (band edges from about 6.3 ms, near frame 11,600), past half a
        // slot until the move near frame 20,800, and a few segments after it, until the band is back two ticks
        // inside. Nowhere else.
        #expect(contested.allSatisfy { (90...185).contains($0) }, "\(contested)")
        #expect(contested.contains(139) && contested.contains(172))
        #expect(!anchored.bandWasContested(segment: 150))
    }

    // A segment's first frame is its keyframe, and one keyframe can sit off the grid (an edit point, a muxer
    // quirk) while the rest of the segment is regular. The band then opens once more on the next frame instead
    // of leaving the whole segment off the grid.
    @Test("An irregular keyframe does not take its segment off the grid")
    func irregularOpenerReopensTheBand() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        let rate = 24000.0 / 1001.0
        grid.beginSegment(7)
        // 6 ms late: inside the opening limit, far outside the rounding.
        #expect(grid.snap(matroskaPts(1_008, rate: rate) + 6) == Int64(1_008 * 1001))
        for n: Int64 in 1_009..<1_152 {
            #expect(grid.snap(matroskaPts(n, rate: rate)) == n * 1001, "frame \(n)")
        }
        // It reopens once per segment: a second irregular frame is just passed through.
        #expect(grid.snap(matroskaPts(1_152, rate: rate) + 6) == nil)
    }

    // A band can move a frame by more than a third of a frame (15 ms here). In a variable-rate stretch inside a
    // track declared 23.976, with frames 8 ms apart, that is enough to land a frame on or past its neighbour, so a
    // frame only snaps where it stays in order with the segment's recent frames.
    @Test("A tracked grid never puts two frames out of order or on one time")
    func trackedGridKeepsPresentationOrder() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        grid.beginSegment(0)
        // Opens the band 15 ms late, then a 119.88 run.
        let times = [Int64(15)] + (1..<240).map { 15 + Int64((Double($0) * 1001.0 / 120.0).rounded()) }
        let placed = times.map { grid.snap($0) ?? grid.rescale($0) }
        for i in 1..<placed.count {
            #expect(placed[i] > placed[i - 1], "frame \(i): \(placed[i - 1]) then \(placed[i])")
        }
        #expect(placed.contains { $0 != grid.rescale(times[placed.firstIndex(of: $0)!]) }, "the band snapped nothing at all")
    }

    @Test("The opening limit is under half a slot and the carry past it, whatever the rate")
    func trackingLimitIsUnderHalfASlot() throws {
        for (num, den) in [(24000, 1001), (24, 1), (30000, 1001), (60000, 1001), (60, 1)] as [(Int32, Int32)] {
            let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: num, den: den), startPts: 0))
            #expect(grid.maximumPhase * 2 < grid.slotSpan)
            #expect(grid.maximumPhase > 0)
            #expect(grid.carryLimit * 2 > grid.slotSpan)
            #expect(grid.maximumPhase + grid.carryLimit == grid.slotSpan)
        }
    }

    // movenc starts a fragment where the previous sample ended and moves the first sample's presentation time
    // with it, so a band that moved on one slot at a cut had its keyframe pulled back onto a neighbour.
    @Test("A fragment's first decode time continues the previous sample, its presentation time stays (AE#1273)")
    func fragmentStartContinuesTheDecodeTimeline() {
        // The band moved on a slot: the grid asks 12_716_000, the previous sample ended at 12_715_000.
        #expect(HLSSegmentProducer.fragmentStartDts(dts: 12_716_000, pts: 12_721_000, previousEnd: 12_715_000) == 12_715_000)
        // A track that runs fast: the grid asks one slot back, the timeline goes on.
        #expect(HLSSegmentProducer.fragmentStartDts(dts: 12_714_000, pts: 12_719_000, previousEnd: 12_715_000) == 12_715_000)
        // Never past the presentation time, never from an unknown one.
        #expect(HLSSegmentProducer.fragmentStartDts(dts: 100, pts: 150, previousEnd: 200) == 100)
        #expect(HLSSegmentProducer.fragmentStartDts(dts: Int64.min, pts: 150, previousEnd: 100) == Int64.min)
    }

    @Test("A decode time does not widen the band")
    func decodeTimesDoNotMoveThePhase() throws {
        let grid = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0)).trackingCopy()
        // Every DTS sits a constant 1 ms early, as a sanitized Matroska DTS can; the PTS axis is exact.
        for n: Int64 in 0..<2_000 {
            let pts = matroskaPts(n + 2, rate: 24000.0 / 1001.0)
            let dts = matroskaPts(n, rate: 24000.0 / 1001.0) - 1
            let placed = try #require(grid.place(pts: pts, dts: dts, duration: 42, shift: 0), "frame \(n)")
            #expect(placed.pts == (n + 2) * 1001, "frame \(n)")
        }
        let phase = try #require(grid.phase)
        #expect(phase.low >= -grid.scale / 2 && phase.high <= grid.scale / 2)
    }

    // MARK: A section at another rate (AE#1376)

    /// Source times of a file that runs at `base`, then at `section` for 60 s, then at `base` again.
    private func mixedRate(base: Double, section: Double, lead: Double = 120) -> (times: [Int64], from: Int, to: Int) {
        var times: [Int64] = [], t = 0.0, bounds: [Int] = []
        for (seconds, step) in [(lead, 1000 / base), (60, 1000 / section), (120, 1000 / base)] {
            for _ in 0..<Int((seconds * 1000 / step).rounded()) {
                times.append(Int64(t.rounded()))
                t += step
            }
            bounds.append(times.count)
        }
        return (times, bounds[0], bounds[1])
    }

    /// How far each frame of `range` is moved from its own time, in ms, with a segment every `perSegment` frames.
    private func moves(_ grid: CFRFrameGrid, _ times: [Int64], _ range: Range<Int>, perSegment: Int) -> [Double] {
        let tick = Double(grid.rescale(1) - grid.rescale(0))
        return range.map { n in
            grid.beginSegment(n / perSegment)
            let own = grid.rescale(times[n])
            return abs(Double((grid.snap(times[n]) ?? own) - own)) / tick
        }
    }

    // Brady3035's files. Five 29.97 frames last as long as four at 23.976, so every fifth frame fitted the band
    // the segment's first frame opened and was moved by up to 3/8 of a slot between four that were not.
    @Test("A section at another rate keeps its own times",
          arguments: [(24000.0 / 1001, 30000.0 / 1001), (60, 50), (24000.0 / 1001, 24), (60, 24), (60, 25)] as [(Double, Double)])
    func sectionAtAnotherRateKeepsItsTimes(base: Double, section: Double) throws {
        let rate = base == 60 ? AVRational(num: 60, den: 1) : AVRational(num: 24000, den: 1001)
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: rate, startPts: 0))
        let (times, from, to) = mixedRate(base: base, section: section)
        let perSegment = Int(base * 4)
        let moved = moves(anchored.trackingCopy(), times, 0..<times.count, perSegment: perSegment)
        // The base rate before the section stays on the grid.
        #expect(moved[..<from].allSatisfy { $0 <= 1 })
        // While the section is being found out one frame can still move (24 in 60, every other frame fits).
        #expect(moved[from..<to].filter { $0 > 2 }.count <= 1, "\(moved[from..<to].max() ?? 0)")
        #expect(moved[(from + 2 * perSegment)..<to].allSatisfy { $0 <= 1 })
    }

    @Test("A producer started inside the section moves a few frames at most")
    func restartInsideASection() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        let (times, from, to) = mixedRate(base: 24000.0 / 1001, section: 30000.0 / 1001)
        for start in stride(from: (from / 96 + 1) * 96, to: to - 960, by: 96) {
            let moved = moves(anchored.trackingCopy(), times, start..<start + 960, perSegment: 96)
            #expect(moved.filter { $0 > 1 }.count <= 3, "start \(start)")
            #expect(moved.dropFirst(8).allSatisfy { $0 <= 1 }, "start \(start)")
        }
    }

    @Test("A drifting track gets its band back one regular segment after the section")
    func bandReturnsAfterTheSection() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 60, den: 1), startPts: 0))
        let (times, _, to) = mixedRate(base: 60 / (1 + 2e-5), section: 50)
        let grid = anchored.trackingCopy()
        let first = (to / 240 + 2) * 240
        var placed: [Int64?] = []
        for n in times.indices {
            grid.beginSegment(n / 240)
            placed.append(grid.snap(times[n]))
        }
        #expect(placed[first...].allSatisfy { $0 != nil })
        #expect(zip(placed[first...].dropFirst(), placed[first...]).allSatisfy { $0! - $1! == 1000 })
    }

    @Test("A segment that starts without a band is marked, a restart would start with one")
    func segmentsBehindASectionAreContested() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        let (times, from, to) = mixedRate(base: 24000.0 / 1001, section: 30000.0 / 1001)
        let grid = anchored.trackingCopy()
        var contested: Set<Int> = []
        for n in times.indices {
            grid.beginSegment(n / 96)
            _ = grid.snap(times[n])
            if grid.bandWasContested(segment: n / 96) { contested.insert(n / 96) }
        }
        #expect(!contested.contains { $0 < from / 96 })
        #expect(((from / 96 + 1)...(to / 96)).allSatisfy { contested.contains($0) })
    }

    @Test("Irregular keyframes do not keep the band off after an edit")
    func irregularKeyframesDoNotKeepTheBandOff() throws {
        let anchored = try #require(CFRFrameGrid.make(sourceTimeBase: ms, frameRate: AVRational(num: 24000, den: 1001), startPts: 0))
        // 5 ms off the anchored grid, 4 ms more from frame 500 on, and every keyframe 6 ms late.
        func pts(_ n: Int64) -> Int64 {
            matroskaPts(n, rate: 24000.0 / 1001.0) + 5 + (n >= 500 ? 4 : 0) + (n % 96 == 0 ? 6 : 0)
        }
        let grid = anchored.trackingCopy()
        for n in Int64(0)..<3_000 {
            grid.beginSegment(Int(n / 96))
            let placed = grid.snap(pts(n))
            // The edit falls into segment 5, segment 6 is only followed. The first two frames of a segment
            // are the keyframe and the one that reopens the band.
            if n >= 7 * 96, n % 96 > 1 { #expect(placed == n * 1001, "frame \(n)") }
        }
    }
}
