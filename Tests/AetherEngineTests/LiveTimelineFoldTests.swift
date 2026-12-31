import Testing
@testable import AetherEngine

/// AE#1053: the software fold finds each stream's seams on that stream's own timestamps. The read
/// orders below are the shape of an MPEG-TS splice, where the two streams cross a seam at different
/// bytes, so a packet of one stream is read between the other stream's seam and its own.
@Suite("Live timeline fold per stream", .timeLimit(.minutes(3)))
struct LiveTimelineFoldTests {

    private struct Packet {
        let stream: LiveTimelineFold.Stream
        let raw: Double
    }

    /// Video at 30 fps and AC-3 at 32 ms, interleaved by raw time, with `shift` added to every
    /// packet whose raw time sits in `spike`, the way a TS source stamps a short run of packets ahead.
    private static func readOrder(until end: Double, shiftedIn spike: Range<Double>? = nil,
                                  by shift: Double = 0, audioLagSeconds: Double = 0) -> [Packet] {
        var packets: [(order: Double, packet: Packet)] = []
        var t = 0.0
        while t < end {
            packets.append((t, Packet(stream: .video, raw: t)))
            t += 1.0 / 30
        }
        t = 0
        while t < end {
            // A muxer that puts audio ahead of or behind the picture in the byte stream: the read
            // position of an audio packet is its time plus the lag.
            packets.append((t + audioLagSeconds, Packet(stream: .audio, raw: t)))
            t += 0.032
        }
        return packets.sorted { $0.order < $1.order }.map { entry in
            guard let spike, spike.contains(entry.order) else { return entry.packet }
            return Packet(stream: entry.packet.stream, raw: entry.packet.raw + shift)
        }
    }

    /// Folded times per stream, in read order.
    private static func fold(_ packets: [Packet]) -> (video: [Double], audio: [Double], seams: [LiveTimelineFold.Seam]) {
        var fold = LiveTimelineFold()
        var video: [Double] = [], audio: [Double] = [], seams: [LiveTimelineFold.Seam] = []
        for packet in packets {
            if let seam = fold.observe(packet.stream, rawSeconds: packet.raw) { seams.append(seam) }
            let folded = packet.raw - fold.offsetSeconds(for: packet.stream)
            if packet.stream == .video { video.append(folded) } else { audio.append(folded) }
        }
        return (video, audio, seams)
    }

    private static func largestStep(_ times: [Double]) -> Double {
        zip(times, times.dropFirst()).map { abs($1 - $0) }.max() ?? 0
    }

    @Test("a +347 s spike whose audio edges straddle the video edges keeps both streams on the clock",
          arguments: [-0.3, 0, 0.3])
    func spikeStraddlingTheVideoSeam(audioLag: Double) {
        // The reporter's shape: a run of packets stamped 347 s ahead, then the original timeline.
        let packets = Self.readOrder(until: 20, shiftedIn: 10..<10.7, by: 347, audioLagSeconds: audioLag)
        let result = Self.fold(packets)
        #expect(Self.largestStep(result.video) < 0.1)
        #expect(Self.largestStep(result.audio) < 0.1)
        #expect(result.audio.allSatisfy { $0 > -0.1 && $0 < 20.1 })
        #expect(result.seams.count == 4)
    }

    @Test("a splice that moves both streams by the same amount keeps them in sync to the tick")
    func spliceAdoptsTheOtherStreamsOffset() {
        // A real seam (no return): every packet from 10 s on is 5000 s later on the raw timeline.
        let packets = Self.readOrder(until: 20, shiftedIn: 10..<100, by: 5000, audioLagSeconds: 0.25)
        var fold = LiveTimelineFold()
        for packet in packets { fold.observe(packet.stream, rawSeconds: packet.raw) }
        #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
        let result = Self.fold(packets)
        #expect(result.seams.filter(\.adopted).count == 1)
    }

    @Test("a stream that starts after the other has folded joins it on the folded axis")
    func lateStreamStartsOnTheFoldedAxis() {
        var fold = LiveTimelineFold()
        fold.observe(.video, rawSeconds: 1.0)
        fold.observe(.video, rawSeconds: 1.033)
        fold.observe(.video, rawSeconds: 900.0)
        let offset = fold.offsetSeconds(for: .video)
        #expect(offset > 898 && offset < 899)
        fold.observe(.audio, rawSeconds: 900.01)
        #expect(fold.offsetSeconds(for: .audio) == offset)
    }

    @Test("jumps under the threshold are content, not seams")
    func smallJumpsAreLeftAlone() {
        var fold = LiveTimelineFold()
        fold.observe(.audio, rawSeconds: 10)
        #expect(fold.observe(.audio, rawSeconds: 19.9) == nil)
        #expect(fold.observe(.audio, rawSeconds: 15) == nil)
        #expect(fold.offsetSeconds(for: .audio) == 0)
    }

    // MARK: - Short forward jumps on a live source

    /// Folds a live read order where `video` and `audio` name each stream's raw jump at 10 s, if it has one.
    private static func liveFold(videoJump: Double, audioJump: Double, audioLag: Double,
                                 until end: Double = 20) -> (video: [Double], audio: [Double], fold: LiveTimelineFold) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var video: [Double] = [], audio: [Double] = []
        for packet in readOrder(until: end, audioLagSeconds: audioLag) {
            let jump = packet.stream == .video ? videoJump : audioJump
            fold.observe(packet.stream, rawSeconds: packet.raw >= 10 ? packet.raw + jump : packet.raw)
            let folded = (packet.raw >= 10 ? packet.raw + jump : packet.raw) - fold.offsetSeconds(for: packet.stream)
            if packet.stream == .video { video.append(folded) } else { audio.append(folded) }
        }
        return (video, audio, fold)
    }

    @Test("a 7 s live jump in both streams folds whichever stream reaches it first", arguments: [-1.5, -0.8, 0, 0.8, 1.5])
    func shortLiveJumpFolds(audioLag: Double) {
        let result = Self.liveFold(videoJump: 7, audioJump: 7, audioLag: audioLag)
        #expect(Self.largestStep(result.video) < 0.1)
        #expect(Self.largestStep(result.audio) < 0.1)
        #expect(result.fold.offsetSeconds(for: .video) == result.fold.offsetSeconds(for: .audio))
    }

    @Test("a jump cut at one byte, with the audio more than a second behind the picture, still folds",
          arguments: [true, false])
    func shortJumpAtAByteCut(videoFirst: Bool) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for i in 0..<200 {
            let after = i < 100 ? 0.0 : 7.0
            let video = 10 + Double(i) * 0.04 + after
            if videoFirst { fold.observe(.video, rawSeconds: video) }
            fold.observe(.audio, rawSeconds: video - 1.5)
            if !videoFirst { fold.observe(.video, rawSeconds: video) }
        }
        #expect(abs(fold.offsetSeconds(for: .video) - 7) < 0.1)
        #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
    }

    @Test("streams that end apart and resume at the same point stay in sync")
    func unequalJumpsToOnePoint() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for i in 0..<100 {
            fold.observe(.video, rawSeconds: 10 + Double(i) * 0.04)
            fold.observe(.audio, rawSeconds: 8.5 + Double(i) * 0.04)
        }
        for i in 0..<100 {
            fold.observe(.video, rawSeconds: 21 + Double(i) * 0.04)
            fold.observe(.audio, rawSeconds: 21 + Double(i) * 0.04)
        }
        #expect(abs(fold.offsetSeconds(for: .video) - 7) < 0.1)
        #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
    }

    @Test("a short run of packets stamped 5 s ahead leaves no offset behind", arguments: [-0.3, 0, 0.3], [0.7, 3])
    func shortSpikeReturns(audioLag: Double, length: Double) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var video: [Double] = [], audio: [Double] = []
        for packet in Self.readOrder(until: 20, shiftedIn: 10..<(10 + length), by: 5, audioLagSeconds: audioLag) {
            fold.observe(packet.stream, rawSeconds: packet.raw)
            let folded = packet.raw - fold.offsetSeconds(for: packet.stream)
            if packet.stream == .video { video.append(folded) } else { audio.append(folded) }
        }
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(fold.offsetSeconds(for: .audio) == 0)
        #expect(Self.largestStep(video) < 0.1)
        #expect(Self.largestStep(audio) < 0.1)
    }

    @Test("a jump just under ten seconds in one stream and just over in the other is one jump",
          arguments: [(9.99, 10.01), (10.01, 9.99)])
    func jumpAcrossTheTenSecondThreshold(video: Double, audio: Double) {
        let result = Self.liveFold(videoJump: video, audioJump: audio, audioLag: 0.2)
        #expect(result.fold.offsetSeconds(for: .video) == result.fold.offsetSeconds(for: .audio))
        #expect(abs(result.fold.offsetSeconds(for: .video) - 10) < 0.1)
    }

    @Test("a splice right after a loss in one stream leaves both on one offset")
    func spliceDuringAProvisionalFold() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for packet in Self.readOrder(until: 20, audioLagSeconds: 0.1) {
            let lost = packet.stream == .video && packet.raw >= 10 ? 3.0 : 0
            let spliced = packet.raw + lost >= 13.5 || (packet.stream == .audio && packet.raw >= 10.5) ? 500.0 : 0
            fold.observe(packet.stream, rawSeconds: packet.raw + lost + spliced)
        }
        #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
        #expect(abs(fold.offsetSeconds(for: .audio) - 500) < 0.1)
    }

    @Test("three seconds lost in one stream alone do not move it off the other")
    func lossInOneStreamIsTakenBack() {
        for (video, audio) in [(3.0, 0.0), (0.0, 3.0)] {
            let result = Self.liveFold(videoJump: video, audioJump: audio, audioLag: 0)
            #expect(result.fold.offsetSeconds(for: .video) == 0)
            #expect(result.fold.offsetSeconds(for: .audio) == 0)
        }
    }

    @Test("a fold taken back is reported once, for the stream that lost media, within about a second")
    func takeBackIsReported() throws {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var seams: [(raw: Double, seam: LiveTimelineFold.Seam)] = []
        for packet in Self.readOrder(until: 20) {
            let raw = packet.stream == .video && packet.raw >= 10 ? packet.raw + 3 : packet.raw
            if let seam = fold.observe(packet.stream, rawSeconds: raw) { seams.append((packet.raw, seam)) }
        }
        #expect(seams.map(\.seam.takenBack) == [false, true])
        let back = try #require(seams.last)
        #expect(back.seam.stream == .video)
        #expect(back.seam.offsetSeconds == 0)
        #expect(back.raw < 10 + LiveTimelineFold.lossEvidenceSeconds + 0.1)
    }

    @Test("a loss in one stream is still taken back when the clocks started apart", arguments: [364.5, -95_079.2])
    func lossIsTakenBackAfterClocksStartedApart(apart: Double) throws {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var seams: [(raw: Double, seam: LiveTimelineFold.Seam)] = []
        for packet in Self.readOrder(until: 20) {
            let raw = packet.stream == .video ? packet.raw + (packet.raw >= 10 ? 3 : 0) : packet.raw + apart
            if let seam = fold.observe(packet.stream, rawSeconds: raw) { seams.append((packet.raw, seam)) }
        }
        // The first seam is the start itself, where the second stream is lined up with the first.
        #expect(seams.map(\.seam.takenBack) == [false, false, true])
        let back = try #require(seams.last)
        #expect(back.seam.stream == .video)
        #expect(back.raw < 10 + LiveTimelineFold.alignedLossEvidenceSeconds + 0.1)
        #expect(fold.offsetSeconds(for: .video) == 0)
    }

    @Test("a later gap in one stream does not undo a short fold both streams made",
          arguments: [LiveTimelineFold.Stream.video, .audio], [1.1, 1.5, 1.9])
    func laterGapKeepsTheFold(stream: LiveTimelineFold.Stream, gap: Double) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for packet in Self.readOrder(until: 24) where packet.stream != stream || !(14..<14 + gap).contains(packet.raw) {
            fold.observe(packet.stream, rawSeconds: packet.raw >= 10 ? packet.raw + 2.5 : packet.raw)
        }
        #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
        #expect(abs(fold.offsetSeconds(for: .video) - 2.5) < 0.1)
    }

    @Test("two gaps in a row, a lone packet between them, do not undo it either", arguments: [LiveTimelineFold.Stream.video, .audio])
    func twoGapsKeepTheFold(stream: LiveTimelineFold.Stream) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for packet in Self.readOrder(until: 24) {
            let lost = (14..<15.5).contains(packet.raw) || (15.54..<17).contains(packet.raw)
            if packet.stream == stream, lost { continue }
            fold.observe(packet.stream, rawSeconds: packet.raw >= 10 ? packet.raw + 2.5 : packet.raw)
        }
        #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
        #expect(abs(fold.offsetSeconds(for: .video) - 2.5) < 0.1)
    }

    // MARK: - The recording lookback across a fold

    /// Folds live packets as the read loops do and returns the axis the lookback is mapped through.
    private static func axis(_ packets: [Packet]) -> LiveFoldAxis {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        let axis = LiveFoldAxis()
        for packet in packets {
            fold.observe(packet.stream, rawSeconds: packet.raw)
            if packet.stream == .video { axis.note(offset: fold.offsetSeconds(for: .video), rawSeconds: packet.raw) }
        }
        return axis
    }

    @Test("a point on either side of a short jump maps to its own packets", arguments: [-0.8, 0, 0.8])
    func lookbackAcrossAShortJump(audioLag: Double) {
        let axis = Self.axis(Self.readOrder(until: 20, audioLagSeconds: audioLag).map {
            Packet(stream: $0.stream, raw: $0.raw >= 10 ? $0.raw + 7 : $0.raw)
        })
        #expect(axis.rawSeconds(forFolded: 5) == 5)
        #expect(abs(axis.rawSeconds(forFolded: 15) - 22) < 0.1)
        #expect(abs(axis.foldedSeconds(forRaw: 22) - 15) < 0.1)
        #expect(axis.foldedSeconds(forRaw: 5) == 5)
    }

    @Test("a fold taken back leaves the lookback on the source's own times")
    func lookbackAfterATakeBack() {
        let axis = Self.axis(Self.readOrder(until: 20).filter { $0.stream == .audio || !(10..<13).contains($0.raw) })
        #expect(axis.rawSeconds(forFolded: 5) == 5)
        #expect(axis.rawSeconds(forFolded: 15) == 15)
    }

    @Test("after a jump that clears the lookback every point maps through the new offset", arguments: [600.0, -600])
    func lookbackAfterALongJump(jump: Double) {
        let axis = Self.axis(Self.readOrder(until: 20).map {
            Packet(stream: $0.stream, raw: $0.raw >= 10 ? $0.raw + jump + 1000 : $0.raw + 1000)
        })
        #expect(abs(axis.rawSeconds(forFolded: 1015) - (1015 + jump)) < 0.1)
        #expect(abs(axis.rawSeconds(forFolded: 1005) - (1005 + jump)) < 0.1)
        #expect(abs(axis.foldedSeconds(forRaw: 1015 + jump) - 1015) < 0.1)
    }

    @Test("a still picture every three seconds is content, not a jump")
    func sparsePictureIsLeftAlone() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var folds = 0
        for i in 0..<600 {
            let t = Double(i) * 0.05
            fold.observe(.audio, rawSeconds: t)
            if i % 60 == 0, fold.observe(.video, rawSeconds: t) != nil { folds += 1 }
        }
        #expect(folds == 0)
        #expect(fold.offsetSeconds(for: .video) == 0)
    }

    /// A radio channel: sound every 50 ms and a still picture every `spacing` seconds, for 60 s. From 21 s on
    /// each stream is stamped its own jump ahead.
    private static func stillPictureFold(spacing: Double, videoJump: Double, audioJump: Double) -> LiveTimelineFold {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        let step = Int((spacing / 0.05).rounded())
        for i in 0..<1200 {
            let t = Double(i) * 0.05
            fold.observe(.audio, rawSeconds: t >= 21 ? t + audioJump : t)
            if i % step == 0 { fold.observe(.video, rawSeconds: t >= 21 ? t + videoJump : t) }
        }
        return fold
    }

    @Test("sound lost under a still picture leaves both streams on one offset",
          arguments: [1.5, 3, 4], [2.5, 4, 6])
    func soundLossUnderAStillPicture(spacing: Double, loss: Double) {
        let fold = Self.stillPictureFold(spacing: spacing, videoJump: 0, audioJump: loss)
        #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
    }

    @Test("a jump under a still picture folds both streams, also when the picture's step passes ten seconds",
          arguments: [1.5, 3, 4], [5.0, 7, 9])
    func jumpUnderAStillPicture(spacing: Double, jump: Double) {
        let fold = Self.stillPictureFold(spacing: spacing, videoJump: jump, audioJump: jump)
        #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
        #expect(abs(fold.offsetSeconds(for: .audio) - jump) < 0.1)
    }

    @Test("a run stamped ahead under a still picture leaves both streams on one offset", arguments: [2.5, 4])
    func spikeUnderAStillPicture(jump: Double) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for i in 0..<1200 {
            let t = Double(i) * 0.05
            let raw = t >= 21 && t < 25 ? t + jump : t
            fold.observe(.audio, rawSeconds: raw)
            if i % 80 == 22 { fold.observe(.video, rawSeconds: raw) }
        }
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(fold.offsetSeconds(for: .audio) == 0)
    }

    @Test("a still picture that never jumped does not follow the sound's short jump", arguments: [0.7, 40.0])
    func stillPictureDoesNotFollowTheSound(length: Double) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var packets: [(at: Double, stream: LiveTimelineFold.Stream, raw: Double)] = []
        for i in 0..<1200 {
            let t = Double(i) * 0.05
            packets.append((t + 1.5, .audio, t >= 21 && t < 21 + length ? t + 2.5 : t))
        }
        for i in 0..<40 {
            let t = 0.7 + Double(i) * 1.5
            packets.append((t, .video, t))
        }
        for packet in packets.sorted(by: { $0.at < $1.at }) { fold.observe(packet.stream, rawSeconds: packet.raw) }
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(fold.offsetSeconds(for: .audio) == 0)
    }

    @Test("a single stream and a source that is not live keep the ten second threshold")
    func shortJumpsElsewhereAreLeftAlone() {
        var live = LiveTimelineFold(foldsShortForwardJumps: true)
        for t in [10, 10.04, 10.08, 17.0, 17.04, 12.0] { live.observe(.video, rawSeconds: t) }
        #expect(live.offsetSeconds(for: .video) == 0)
        var recorded = LiveTimelineFold()
        for t in [10, 10.04, 17.0] {
            recorded.observe(.audio, rawSeconds: t)
            recorded.observe(.video, rawSeconds: t)
        }
        #expect(recorded.offsetSeconds(for: .video) == 0)
    }

    // MARK: Streams that cross a clock restart apart

    /// 2^33 ticks of 90 kHz: what libavformat adds when a live MPEG-TS clock starts again near zero.
    private static let wrapSeconds = 8_589_934_592.0 / 90_000

    /// The old program up to 1344.4 s with its sound ending `soundEndsEarly` before its picture, then a
    /// program whose clock starts at 1.4 s (read as 1.4 s plus one wrap) and whose sound starts `soundStartsLate`
    /// after its picture.
    private static func clockRestart(soundEndsEarly: Double, soundStartsLate: Double) -> LiveTimelineFold {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var t = 1_334.0
        while t < 1_344.4 {
            fold.observe(.video, rawSeconds: t)
            if t < 1_344.4 - soundEndsEarly { fold.observe(.audio, rawSeconds: t) }
            t += 0.02
        }
        t = 1.4
        while t < 21.4 {
            fold.observe(.video, rawSeconds: t + wrapSeconds)
            if t >= 1.4 + soundStartsLate { fold.observe(.audio, rawSeconds: t + wrapSeconds) }
            t += 0.02
        }
        return fold
    }

    @Test("sound that ends before its picture at a clock restart lands on the picture's offset",
          arguments: [0.0, 0.87, 0.99, 1.01, 1.07, 2.5])
    func soundEndsBeforeThePictureAtARestart(early: Double) {
        let fold = Self.clockRestart(soundEndsEarly: early, soundStartsLate: 0)
        #expect(fold.offsetSeconds(for: .audio) == fold.offsetSeconds(for: .video))
        #expect(abs(fold.offsetSeconds(for: .video) - (Self.wrapSeconds - 1_343.0)) < 0.1)
    }

    @Test("sound that starts seconds after the picture behind a clock restart lands on the picture's offset",
          arguments: [2.0, 10.0])
    func soundStartsLateBehindARestart(late: Double) {
        let fold = Self.clockRestart(soundEndsEarly: 0.9, soundStartsLate: late)
        #expect(fold.offsetSeconds(for: .audio) == fold.offsetSeconds(for: .video))
    }

    @Test("the correction libavformat takes back later moves both streams together")
    func wrapCorrectionTakenBack() {
        var fold = Self.clockRestart(soundEndsEarly: 1.07, soundStartsLate: 0)
        // 21.4 s into the new program the wrap is no longer added: a step of exactly -2^33 ticks.
        var t = 21.4
        while t < 30 {
            fold.observe(.video, rawSeconds: t)
            fold.observe(.audio, rawSeconds: t - 0.1)
            t += 0.02
        }
        #expect(fold.offsetSeconds(for: .audio) == fold.offsetSeconds(for: .video))
        #expect(abs(fold.offsetSeconds(for: .video) + 1_343.0) < 0.1)
    }

    @Test("a stream whose own timestamps jump away from the other's keeps its own continuity")
    func aLoneJumpIsNotShared() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var t = 100.0
        while t < 110 {
            fold.observe(.video, rawSeconds: t)
            fold.observe(.audio, rawSeconds: t < 105 ? t : t + 600)
            t += 0.02
        }
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(abs(fold.offsetSeconds(for: .audio) - 600) < 0.1)
    }

    // MARK: A clock that steps back a few seconds

    @Test("a backward step in both streams folds whichever stream reaches it first, so the program carries on",
          arguments: [-2.0, -5.0, -8.0], [-1.5, -0.8, 0, 0.8, 1.5])
    func backwardStepInBothStreamsFolds(step: Double, audioLag: Double) {
        let result = Self.liveFold(videoJump: step, audioJump: step, audioLag: audioLag)
        #expect(Self.largestStep(result.video) < 0.1)
        #expect(Self.largestStep(result.audio) < 0.1)
        #expect(result.fold.offsetSeconds(for: .video) == result.fold.offsetSeconds(for: .audio))
        #expect(abs(result.fold.offsetSeconds(for: .video) - step) < 0.1)
    }

    @Test("a backward step shorter than the threshold is left alone, one just over it folds")
    func backwardThreshold() {
        func offset(after step: Double) -> Double {
            var fold = LiveTimelineFold(foldsShortForwardJumps: true)
            for packet in Self.readOrder(until: 20, shiftedIn: 10..<100, by: step) {
                fold.observe(packet.stream, rawSeconds: packet.raw)
            }
            #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
            return fold.offsetSeconds(for: .video)
        }
        #expect(offset(after: -(LiveTimelineFold.shortBackwardSeconds - 0.2)) == 0)
        #expect(abs(offset(after: -(LiveTimelineFold.shortBackwardSeconds + 0.2))
                    + LiveTimelineFold.shortBackwardSeconds + 0.2) < 0.1)
    }

    @Test("pictures in decode order step back by their reorder depth without opening a fold")
    func reorderedPicturesAreNotAStep() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var seams = 0
        // A 16 frame pyramid at 24 fps: the anchor comes first, the pictures before it follow.
        for group in 0..<40 {
            let start = Double(group * 16) / 24
            for frame in [16, 8, 4, 2, 1, 3, 6, 5, 7, 12, 10, 9, 11, 14, 13, 15] {
                if fold.observe(.video, rawSeconds: start + Double(frame) / 24) != nil { seams += 1 }
            }
            var t = start
            while t < start + 16.0 / 24 {
                if fold.observe(.audio, rawSeconds: t) != nil { seams += 1 }
                t += 0.032
            }
        }
        #expect(seams == 0)
        #expect(fold.offsetSeconds(for: .video) == 0)
    }

    @Test("a backward step in one stream alone is taken back within about a second", arguments: [LiveTimelineFold.Stream.video, .audio])
    func backwardStepInOneStreamIsTakenBack(stepping: LiveTimelineFold.Stream) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var seams: [LiveTimelineFold.Seam] = []
        for packet in Self.readOrder(until: 20) {
            let raw = packet.stream == stepping && packet.raw >= 10 ? packet.raw - 4 : packet.raw
            if let seam = fold.observe(packet.stream, rawSeconds: raw) { seams.append(seam) }
        }
        #expect(seams.count == 2)
        #expect(seams.last?.takenBack == true)
        #expect(seams.last?.stream == stepping)
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(fold.offsetSeconds(for: .audio) == 0)
    }

    @Test("a short run of packets stamped 5 s behind leaves no offset", arguments: [-0.3, 0, 0.3])
    func shortRunStampedBehindReturns(audioLag: Double) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for packet in Self.readOrder(until: 20, shiftedIn: 10..<10.7, by: -5, audioLagSeconds: audioLag) {
            fold.observe(packet.stream, rawSeconds: packet.raw)
        }
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(fold.offsetSeconds(for: .audio) == 0)
    }

    // MARK: Whether a jump flushes the decoders

    @Test("decoders are kept across a short step back over an intact picture, and flushed at every other jump")
    func decodersAreKeptOnlyAcrossAnIntactStepBack() {
        func seam(_ stream: LiveTimelineFold.Stream = .video, to raw: Double, takenBack: Bool = false) -> LiveTimelineFold.Seam {
            LiveTimelineFold.Seam(stream: stream, previousSeconds: 60, rawSeconds: raw, offsetSeconds: raw - 60.04,
                                  adopted: false, takenBack: takenBack)
        }
        // A step ahead can be media a remuxing provider lost, with no mark on any packet.
        #expect(seam(to: 65.04).flushesDecoders(lastDamagedVideoSeconds: -.infinity))
        // The clock stepped back under a picture that carries on.
        #expect(!seam(to: 55.04).flushesDecoders(lastDamagedVideoSeconds: -.infinity))
        // Damage well before the jump is another event.
        #expect(!seam(to: 55.04).flushesDecoders(lastDamagedVideoSeconds: 60 - LiveTimelineFold.damageWindowSeconds))
        // The demuxer marked a packet just ahead of the jump: media was lost.
        #expect(seam(to: 57.04).flushesDecoders(lastDamagedVideoSeconds: 59.96))
        // Other media follows a long jump, whatever came before.
        #expect(seam(to: 60 + LiveTimelineFold.thresholdSeconds).flushesDecoders(lastDamagedVideoSeconds: -.infinity))
        #expect(seam(to: 60 - LiveTimelineFold.thresholdSeconds).flushesDecoders(lastDamagedVideoSeconds: -.infinity))
        // Only the picture's own jump does it, and not a fold that was taken back.
        #expect(!seam(.audio, to: 660).flushesDecoders(lastDamagedVideoSeconds: 59.96))
        #expect(!seam(to: 63.04, takenBack: true).flushesDecoders(lastDamagedVideoSeconds: 59.96))
    }

    @Test("a step back behind a new connection is not folded")
    func stepBackBehindANewConnection() {
        for isRecent in [false, true] {
            var fold = LiveTimelineFold(foldsShortForwardJumps: true)
            for index in 0..<200 {
                fold.observe(.video, rawSeconds: 100 + Double(index) * 0.04)
                fold.observe(.audio, rawSeconds: 100 + Double(index) * 0.04)
            }
            fold.ignoresShortBackwardSteps = isRecent
            for index in 0..<100 {
                fold.observe(.video, rawSeconds: 102 + Double(index) * 0.04)
                fold.observe(.audio, rawSeconds: 102 + Double(index) * 0.04)
            }
            #expect((abs(fold.offsetSeconds(for: .video)) < 0.01) == isRecent)
            #expect((abs(fold.offsetSeconds(for: .audio)) < 0.01) == isRecent)
        }
    }

    @Test("audio behind a hole is on an unconfirmed fold until the video has played past it")
    func audioBehindAHoleIsProvisional() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for i in 0..<5 {
            fold.observe(.audio, rawSeconds: 10 + Double(i) * 0.02)
            fold.observe(.video, rawSeconds: 10 + Double(i) * 0.04)
        }
        #expect(!fold.audioFoldIsProvisional)
        for i in 5..<100 { fold.observe(.video, rawSeconds: 10 + Double(i) * 0.04) }
        fold.observe(.audio, rawSeconds: 14)
        #expect(fold.audioFoldIsProvisional)
        for i in 100..<130 { fold.observe(.video, rawSeconds: 10 + Double(i) * 0.04) }
        #expect(!fold.audioFoldIsProvisional)
        #expect(fold.offsetSeconds(for: .audio) == 0)
    }

    @Test("audio dropped in front of a live join's keyframe leaves no jump behind for the audio after a hole")
    func droppedAudioIsForgotten() {
        func offsetAfterTheHole(forgets: Bool) -> Double {
            var fold = LiveTimelineFold(foldsShortForwardJumps: true)
            for t in [10, 10.02, 10.04] { fold.observe(.audio, rawSeconds: t) }
            if forgets { fold.startAudioAgain() }
            fold.observe(.video, rawSeconds: 15)
            fold.observe(.audio, rawSeconds: 15.2)
            return fold.offsetSeconds(for: .audio)
        }
        #expect(offsetAfterTheHole(forgets: false) > 5)
        #expect(offsetAfterTheHole(forgets: true) == 0)
    }

    @Test("a jump of both streams before the keyframe stays folded when the dropped audio is forgotten at it")
    func jumpBeforeTheKeyframeSurvives() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for t in [10, 10.04, 10.08] {
            fold.observe(.audio, rawSeconds: t)
            fold.observe(.video, rawSeconds: t)
        }
        fold.observe(.audio, rawSeconds: 90_000)
        #expect(fold.offsetSeconds(for: .audio) > 89_000)
        fold.observe(.video, rawSeconds: 90_000.05)
        fold.startAudioAgain()
        fold.observe(.audio, rawSeconds: 90_000.1)
        #expect(fold.offsetSeconds(for: .video) > 89_000)
        #expect(fold.offsetSeconds(for: .audio) == fold.offsetSeconds(for: .video))
    }

    @Test("audio that starts again takes the offset the video has folded onto")
    func startedAgainAudioFollowsTheVideo() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for t in [10, 10.04, 10.08] { fold.observe(.video, rawSeconds: t) }
        fold.observe(.audio, rawSeconds: 10)
        fold.observe(.video, rawSeconds: 90_000)
        fold.startAudioAgain()
        fold.observe(.audio, rawSeconds: 90_000.1)
        #expect(fold.offsetSeconds(for: .audio) == fold.offsetSeconds(for: .video))
        #expect(fold.offsetSeconds(for: .audio) > 80_000)
    }

    @Test("a jump only one stream has crossed at the keyframe keeps the audio on its own offset", arguments: [true, false])
    func jumpCrossedByOneStreamKeepsTheAudio(videoFirst: Bool) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for t in [10, 10.04, 10.08] {
            fold.observe(.audio, rawSeconds: t)
            fold.observe(.video, rawSeconds: t)
        }
        fold.observe(videoFirst ? .video : .audio, rawSeconds: 90_000)
        fold.startAudioAgain()
        let raw = videoFirst ? 10.12 : 90_000.04
        fold.observe(.audio, rawSeconds: raw)
        #expect(abs(raw - fold.offsetSeconds(for: .audio) - 10.12) < 0.1)
        fold.observe(videoFirst ? .audio : .video, rawSeconds: 90_000.08)
        #expect(fold.offsetSeconds(for: .audio) == fold.offsetSeconds(for: .video))
    }

    /// Device trace of a live panel: the picture opened at 2700.445 s, and the sound, 364.5 s behind it,
    /// was read as a wrapped 97779.649 s. The rewind window spanned 95000 s and evicted what was on screen.
    @Test("streams whose clocks are far apart from the first packet start together",
          arguments: [95_079.204, -364.5, 12], [LiveTimelineFold.Stream.video, .audio])
    func clocksApartFromTheStart(apart: Double, first: LiveTimelineFold.Stream) {
        let packets = Self.readOrder(until: 20, audioLagSeconds: first == .video ? 0.1 : -0.1).map {
            Packet(stream: $0.stream, raw: $0.raw + 2700 + ($0.stream == .audio ? apart : 0))
        }
        #expect(packets.first?.stream == first)
        let result = Self.fold(packets)
        #expect(result.seams.count == 1)
        #expect(Self.largestStep(result.video) < 0.1)
        #expect(Self.largestStep(result.audio) < 0.1)
        #expect(abs(result.video[0] - result.audio[0]) < 0.2)
        #expect(abs(result.video.last! - result.audio.last!) < 0.3)
    }

    @Test("an ordinary start offset between the streams is left alone")
    func smallStartOffsetIsKept() {
        let packets = Self.readOrder(until: 20).map {
            Packet(stream: $0.stream, raw: $0.raw + ($0.stream == .audio ? 1.5 : 0))
        }
        let result = Self.fold(packets)
        #expect(result.seams.isEmpty)
        #expect(abs(result.audio[0] - 1.5) < 0.001)
    }

    @Test("a splice after clocks that started apart still holds each stream continuous")
    func spliceAfterClocksStartedApart() {
        let packets = Self.readOrder(until: 20).enumerated().map { _, packet in
            Packet(stream: packet.stream,
                   raw: packet.raw + (packet.stream == .audio ? 364.5 : 0) + (packet.raw >= 10 ? 5000 : 0))
        }
        let result = Self.fold(packets)
        #expect(Self.largestStep(result.video) < 0.1)
        #expect(Self.largestStep(result.audio) < 0.1)
        #expect(abs(result.video.last! - result.audio.last!) < 0.3)
    }

    /// The live reader folds short jumps too, so both streams are compared on every packet.
    @Test("a short jump in both streams keeps sound and picture together after clocks that started apart",
          arguments: [364.5, -364.5, 95_079.2, -95_079.2], [-1.5, -0.4, 0, 0.4, 1.5])
    func shortJumpAfterClocksStartedApart(apart: Double, audioLag: Double) throws {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var last: [LiveTimelineFold.Stream: (position: Double, folded: Double)] = [:]
        var worstStep = 0.0
        var seams: [LiveTimelineFold.Seam] = []
        for packet in Self.readOrder(until: 60, audioLagSeconds: audioLag) {
            let raw = packet.raw + (packet.stream == .audio ? apart : 0) + (packet.raw >= 20 ? 7 : 0)
            if let seam = fold.observe(packet.stream, rawSeconds: raw) { seams.append(seam) }
            let folded = raw - fold.offsetSeconds(for: packet.stream)
            if let before = last[packet.stream] { worstStep = max(worstStep, abs(folded - before.folded)) }
            last[packet.stream] = (packet.raw, folded)
        }
        #expect(worstStep < 0.1)
        let video = try #require(last[.video]), audio = try #require(last[.audio])
        // Packets read together start together, so the streams differ by the lag they were read with at most.
        #expect(abs((video.folded - video.position) - (audio.folded - audio.position)) < abs(audioLag) + 0.1)
        // Seams are reported on each stream's own raw clock.
        #expect(seams.dropFirst().allSatisfy { abs($0.deltaSeconds - 7) < 0.2 })
    }

    @Test("clocks one 33-bit wrap apart keep the offset the source gave them", arguments: [1.0, -1])
    func wrapApartKeepsTheRealOffset(direction: Double) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        let wrap = LiveTimelineFold.wrapSeconds * direction
        fold.observe(.video, rawSeconds: 100_000)
        fold.observe(.audio, rawSeconds: 100_000 + wrap + 0.6)
        #expect(abs(100_000 + wrap + 0.6 - fold.offsetSeconds(for: .audio) - 100_000.6) < 0.001)
    }

    @Test("a short jump stays folded with no take-back when clocks started apart and one stream leads by 1.5 s",
          arguments: [364.5, -364.5], [-1.5, 1.5])
    func shortJumpStaysFoldedWithinAlignedLossBudget(apart: Double, audioLag: Double) throws {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var seams: [LiveTimelineFold.Seam] = []
        var baseline: [LiveTimelineFold.Stream: Double] = [:]
        for packet in Self.readOrder(until: 40, audioLagSeconds: audioLag) {
            let raw = packet.raw + (packet.stream == .audio ? apart : 0) + (packet.raw >= 20 ? 7 : 0)
            if let seam = fold.observe(packet.stream, rawSeconds: raw) { seams.append(seam) }
            if packet.raw < 20 { baseline[packet.stream] = fold.offsetSeconds(for: packet.stream) }
        }
        // First seam aligns the second stream at open; the next two fold and adopt the shared 7 s jump.
        #expect(seams.allSatisfy { !$0.takenBack })
        let adopted = seams.dropFirst().filter(\.adopted)
        #expect(adopted.count == 1)
        let videoDelta = fold.offsetSeconds(for: .video) - (try #require(baseline[.video]))
        let audioDelta = fold.offsetSeconds(for: .audio) - (try #require(baseline[.audio]))
        #expect(abs(videoDelta - 7) < 0.1)
        #expect(abs(audioDelta - 7) < 0.1)
        #expect(abs(videoDelta - audioDelta) < 0.001)
    }

    @Test("a loss in either stream alone is taken back after the aligned budget when clocks started apart",
          arguments: [LiveTimelineFold.Stream.video, .audio], [364.5, -364.5])
    func lossInEitherStreamTakenBackAfterAlignedBudget(stream: LiveTimelineFold.Stream, apart: Double) throws {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var seams: [(raw: Double, seam: LiveTimelineFold.Seam)] = []
        let startShift = stream == .audio ? apart : 0
        for packet in Self.readOrder(until: 20) {
            let jump = packet.stream == stream && packet.raw >= 10 ? 3.0 : 0.0
            let raw = packet.raw + (packet.stream == .audio ? apart : 0) + jump
            if let seam = fold.observe(packet.stream, rawSeconds: raw) { seams.append((packet.raw, seam)) }
        }
        #expect(seams.map(\.seam.takenBack) == [false, false, true])
        let back = try #require(seams.last)
        #expect(back.seam.stream == stream)
        #expect(back.seam.offsetSeconds == startShift)
        #expect(back.raw >= 10 + LiveTimelineFold.alignedLossEvidenceSeconds - 0.1)
        #expect(back.raw < 10 + LiveTimelineFold.alignedLossEvidenceSeconds + 0.1)
        #expect(fold.offsetSeconds(for: stream) == startShift)
    }

    @Test("non-finite timestamps are ignored without corrupting offsets or subsequent packets")
    func nonFiniteTimestampsIgnored() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for bad in [Double.nan, .infinity, -.infinity] {
            #expect(fold.observe(.video, rawSeconds: bad) == nil)
            #expect(fold.observe(.audio, rawSeconds: bad) == nil)
        }
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(fold.offsetSeconds(for: .audio) == 0)

        for i in 0..<20 {
            let t = 10 + Double(i) * 0.04
            #expect(fold.observe(.video, rawSeconds: t) == nil)
            #expect(fold.observe(.audio, rawSeconds: t) == nil)
        }
        for bad in [Double.nan, .infinity, -.infinity] {
            #expect(fold.observe(.video, rawSeconds: bad) == nil)
            #expect(fold.observe(.audio, rawSeconds: bad) == nil)
        }
        #expect(fold.observe(.video, rawSeconds: 10.8) == nil)
        #expect(fold.observe(.audio, rawSeconds: 10.8) == nil)
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(fold.offsetSeconds(for: .audio) == 0)
    }

    // MARK: - Clocks starting apart and shared-clock alignment

    @Test("startAudioAgain when audio opened first keeps returning audio aligned with video",
          arguments: [2335.5, 2700.1])
    func startAudioAgainWhenVideoCarriesClockShift(returningAudio: Double) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        // Audio opens first at 2335.5; video opens at 2700.0 so video carries clockShift = +364.5.
        fold.observe(.audio, rawSeconds: 2335.5)
        fold.observe(.video, rawSeconds: 2700.0)
        #expect(fold.offsetSeconds(for: .audio) == 0)
        #expect(abs(fold.offsetSeconds(for: .video) - 364.5) < 0.001)

        fold.startAudioAgain()
        fold.observe(.audio, rawSeconds: returningAudio)

        let foldedVideo = 2700.0 - fold.offsetSeconds(for: .video)
        let foldedAudio = returningAudio - fold.offsetSeconds(for: .audio)
        let expectedAudio = returningAudio < 2500 ? 2335.5 : 2335.6
        #expect(abs(foldedVideo - 2335.5) < 0.001)
        #expect(abs(foldedAudio - expectedAudio) < 0.001)
    }

    @Test("startAudioAgain when audio opened first across a 33-bit wrap preserves real offset",
          arguments: [false, true])
    func startAudioAgainWithWrapOnVideo(returningWrapped: Bool) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        let wrap = LiveTimelineFold.wrapSeconds
        fold.observe(.audio, rawSeconds: 100_000.0)
        fold.observe(.video, rawSeconds: 100_000.0 + wrap + 0.6)
        fold.startAudioAgain()

        let returning = returningWrapped ? (100_000.2 + wrap) : 100_000.2
        fold.observe(.audio, rawSeconds: returning)
        let foldedAudio = returning - fold.offsetSeconds(for: .audio)
        #expect(abs(foldedAudio - 100_000.2) < 0.001)
    }

    @Test("seat subtracts clockShift instead of double-counting it")
    func seatSubtractsClockShift() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        fold.observe(.video, rawSeconds: 2700.0)
        fold.observe(.audio, rawSeconds: 2335.9)
        #expect(abs(fold.offsetSeconds(for: .audio) - (-364.1)) < 0.001)

        fold.seat(.audio, on: LiveTimelineFold.SharedClockSeat(offset: 0, clockShift: -364.5))
        #expect(abs(fold.offsetSeconds(for: .audio) - (-364.5)) < 0.001)
        #expect(abs(fold.alignedRawSeconds(for: .audio, rawSeconds: 2335.9) - 2700.4) < 0.001)
    }

    @Test("a splice onto a single shared raw clock after clocks opened apart adopts the other stream's clock",
          arguments: [LiveTimelineFold.Stream.video, .audio])
    func spliceOntoSharedRawClockAfterOpeningApart(first: LiveTimelineFold.Stream) throws {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var t = 0.0
        while t < 10.0 {
            let video = 2700.0 + t
            let audio = 2335.5 + t
            if first == .video {
                fold.observe(.video, rawSeconds: video)
                if t < 9.0 { fold.observe(.audio, rawSeconds: audio) }
            } else {
                if t < 9.0 { fold.observe(.audio, rawSeconds: audio) }
                fold.observe(.video, rawSeconds: video)
            }
            t += 0.02
        }
        // Both streams splice onto one shared raw clock starting at 100.0, with audio entering 2 s late.
        var audioSeam: LiveTimelineFold.Seam?
        t = 0.0
        while t < 5.0 {
            let raw = 100.0 + t
            fold.observe(.video, rawSeconds: raw)
            if t >= 2.0, let seam = fold.observe(.audio, rawSeconds: raw) {
                audioSeam = seam
            }
            t += 0.02
        }
        let seam = try #require(audioSeam)
        #expect(seam.adopted)
        #expect(abs(seam.previousSeconds - 2344.5) < 0.1)
        #expect(abs(seam.rawSeconds - 102.0) < 0.001)
        #expect(abs(fold.offsetSeconds(for: .audio) - fold.offsetSeconds(for: .video)) < 0.001)
        let foldedVideo = 104.98 - fold.offsetSeconds(for: .video)
        let foldedAudio = 104.98 - fold.offsetSeconds(for: .audio)
        #expect(abs(foldedVideo - foldedAudio) < 0.001)
    }

    @Test("initial alignment seam is marked and does not flush decoders, while mid-stream jumps are not",
          arguments: [LiveTimelineFold.Stream.video, .audio])
    func initialAlignmentSeamFlag(first: LiveTimelineFold.Stream) throws {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        fold.observe(first, rawSeconds: 2335.5)
        let second: LiveTimelineFold.Stream = first == .video ? .audio : .video
        let initialSeam = fold.observe(second, rawSeconds: 2700.0)
        let initial = try #require(initialSeam)
        #expect(initial.isInitialAlignment)
        #expect(!initial.flushesDecoders(lastDamagedVideoSeconds: -.infinity))

        // Real mid-stream jumps are not initial alignments.
        let realJumpSeam = fold.observe(first, rawSeconds: 2800.0)
        let realJump = try #require(realJumpSeam)
        #expect(!realJump.isInitialAlignment)
        if first == .video {
            #expect(realJump.flushesDecoders(lastDamagedVideoSeconds: -.infinity))
        }
    }

    @Test("shared +12 s stall with audio demuxed first when clocks started 12 s apart does not false-adopt via rawSameClock")
    func sharedTwelveSecondStallWithAudioFirstDoesNotFalseAdopt() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var t = 0.0
        while t < 10.0 {
            fold.observe(.video, rawSeconds: 2700.0 + t)
            fold.observe(.audio, rawSeconds: 2688.0 + t)
            t += 0.02
        }
        // Shared +12 s stall, with audio demuxed first: audio raw 2710.0 lands right on pre-stall video raw 2710.0.
        let audioSeam = fold.observe(.audio, rawSeconds: 2688.0 + 10.0 + 12.0)
        #expect(audioSeam?.adopted == false)
        #expect(abs((2710.0 - fold.offsetSeconds(for: .audio)) - 2710.0) < 0.1)

        var lastVideoFolded = 0.0
        var lastAudioFolded = 0.0
        while t < 20.0 {
            let jump = t >= 15.0 ? 17.0 : 12.0
            let vRaw = 2700.0 + t + jump
            let aRaw = 2688.0 + t + jump
            fold.observe(.audio, rawSeconds: aRaw)
            fold.observe(.video, rawSeconds: vRaw)
            lastVideoFolded = vRaw - fold.offsetSeconds(for: .video)
            lastAudioFolded = aRaw - fold.offsetSeconds(for: .audio)
            t += 0.02
        }
        #expect(abs(lastVideoFolded - 2719.98) < 0.1)
        #expect(abs(lastAudioFolded - 2719.98) < 0.1)
        #expect(abs(lastVideoFolded - lastAudioFolded) < 0.1)
    }

    @Test("a lone single-stream jump landing near the other stream's pre-seam raw clock does not adopt")
    func loneJumpNearOtherUnshiftedRawDoesNotAdopt() throws {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var t = 0.0
        while t < 10.0 {
            fold.observe(.video, rawSeconds: 2700.0 + t)
            fold.observe(.audio, rawSeconds: 2335.5 + t)
            t += 0.02
        }
        // Video has NOT jumped (video.raw ≈ 2710.0). Audio jumps alone to 2707.1 (2.9 s from video.raw).
        let seamOpt = fold.observe(.audio, rawSeconds: 2707.1)
        let seam = try #require(seamOpt)
        #expect(!seam.adopted)
        #expect(abs((2707.1 - fold.offsetSeconds(for: .audio)) - 2710.0) < 0.1)
    }

    @Test("lossEvidence returns to 1 s symmetrically after audio-first splice onto a shared raw clock")
    func symmetricLossEvidenceAfterSharedRawClockSplice() throws {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var t = 0.0
        while t < 10.0 {
            fold.observe(.audio, rawSeconds: 2335.5 + t)
            fold.observe(.video, rawSeconds: 2700.0 + t)
            t += 0.02
        }
        // Splice onto a shared raw clock starting at 100.0.
        t = 0.0
        while t < 5.0 {
            let raw = 100.0 + t
            fold.observe(.video, rawSeconds: raw)
            if t >= 2.0 { fold.observe(.audio, rawSeconds: raw) }
            t += 0.02
        }
        // Lone +3 s loss in video alone must be taken back within lossEvidenceSeconds (1 s), not 2 s.
        var takeBackAt: Double?
        while t < 10.0 {
            let vRaw = 100.0 + t + (t >= 6.0 ? 3.0 : 0.0)
            let aRaw = 100.0 + t
            if let seam = fold.observe(.video, rawSeconds: vRaw), seam.takenBack { takeBackAt = t }
            if let seam = fold.observe(.audio, rawSeconds: aRaw), seam.takenBack { takeBackAt = t }
            t += 0.02
        }
        let resolved = try #require(takeBackAt)
        #expect(resolved < 6.0 + LiveTimelineFold.lossEvidenceSeconds + 0.1)
    }

    @Test("coarsely interleaved 12 s fMP4 segments stay in sync instead of pulling audio to the end of the segment",
          arguments: [false, true], [LiveTimelineFold.Stream.video, .audio])
    func coarselyInterleavedSegmentsStayInSync(foldsShort: Bool, first: LiveTimelineFold.Stream) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: foldsShort)
        var seams: [LiveTimelineFold.Seam] = []
        var videoFolded: [Double] = []
        var audioFolded: [Double] = []
        let second: LiveTimelineFold.Stream = first == .video ? .audio : .video
        for segment in 0..<2 {
            let base = Double(segment) * 12.0
            for i in 0..<300 {
                let raw = base + Double(i) * 0.04
                if let seam = fold.observe(first, rawSeconds: raw) { seams.append(seam) }
                let folded = raw - fold.offsetSeconds(for: first)
                if first == .video { videoFolded.append(folded) } else { audioFolded.append(folded) }
            }
            for i in 0..<375 {
                let raw = base + Double(i) * 0.032
                if let seam = fold.observe(second, rawSeconds: raw) { seams.append(seam) }
                let folded = raw - fold.offsetSeconds(for: second)
                if second == .video { videoFolded.append(folded) } else { audioFolded.append(folded) }
            }
        }
        #expect(seams.isEmpty)
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(fold.offsetSeconds(for: .audio) == 0)
        #expect(abs(videoFolded[0] - audioFolded[0]) < 0.05)
        #expect(abs(videoFolded.last! - audioFolded.last!) < 0.05)
    }

    @Test("coarsely interleaved 12 s fMP4 with B-frame reordering at segment start stays in sync")
    func coarselyInterleavedWithBFramesStaysInSync() {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        var seams: [LiveTimelineFold.Seam] = []
        // Decode order: anchor before B-frames across a 12 s segment (0.00..11.96).
        for group in 0..<75 {
            let base = Double(group) * 0.16
            for frame in [2, 0, 1, 3] {
                let raw = base + Double(frame) * 0.04
                if let seam = fold.observe(.video, rawSeconds: raw) { seams.append(seam) }
            }
        }
        for i in 0..<375 {
            let raw = Double(i) * 0.032
            if let seam = fold.observe(.audio, rawSeconds: raw) { seams.append(seam) }
        }
        #expect(seams.isEmpty)
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(fold.offsetSeconds(for: .audio) == 0)
    }

    @Test("initial alignment fires only when the second stream opens at least 10 s outside the first stream's range since its last seam")
    func initialAlignmentRespectsRangeBoundaryAndWrap() throws {
        func foldAfter12sSegment(firstAudio: Double) -> (LiveTimelineFold, LiveTimelineFold.Seam?) {
            var fold = LiveTimelineFold(foldsShortForwardJumps: true)
            for i in 0..<300 { fold.observe(.video, rawSeconds: Double(i) * 0.04) }
            let seam = fold.observe(.audio, rawSeconds: firstAudio)
            return (fold, seam)
        }
        // Within 10 s of [0.00, 11.96]: no alignment.
        for raw in [-9.99, 0.0, 6.0, 11.96, 21.95] {
            let (fold, seam) = foldAfter12sSegment(firstAudio: raw)
            #expect(seam == nil)
            #expect(fold.offsetSeconds(for: .audio) == 0)
        }
        // 10 s or more outside [0.00, 11.96]: aligns.
        for raw in [-10.0, 21.96, 2_700.0] {
            let (fold, seam) = foldAfter12sSegment(firstAudio: raw)
            let aligned = try #require(seam)
            #expect(aligned.isInitialAlignment)
            #expect(abs((raw - fold.offsetSeconds(for: .audio)) - 11.96) < 0.001)
        }
        // One 33-bit wrap above segment start (0.00): removes only the wrap, keeping 0.00 in sync with 0.00..11.96.
        let wrappedStart = LiveTimelineFold.wrapSeconds
        let (wrappedFold, wrappedSeam) = foldAfter12sSegment(firstAudio: wrappedStart)
        #expect(wrappedSeam?.isInitialAlignment == true)
        #expect(abs((wrappedStart - wrappedFold.offsetSeconds(for: .audio)) - 0.0) < 0.001)
    }

    @Test("a seam resets the range used for initial alignment of a late-opening second stream")
    func seamResetsInitialAlignmentRange() throws {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        for i in 0..<300 { fold.observe(.video, rawSeconds: Double(i) * 0.04) }
        // Video splices onto 900.0 and runs a 12 s segment (900.00..911.96).
        for i in 0..<300 { fold.observe(.video, rawSeconds: 900.0 + Double(i) * 0.04) }
        let videoOffset = fold.offsetSeconds(for: .video)

        // Audio opening at 900.00 is inside the post-seam range [900.00, 911.96]: joins video's offset without shifting.
        var inRange = fold
        #expect(inRange.observe(.audio, rawSeconds: 900.0) == nil)
        #expect(inRange.offsetSeconds(for: .audio) == videoOffset)

        // Audio opening at 0.00 is outside the post-seam range [900.00, 911.96]: aligns instead of using the pre-seam range.
        var stale = fold
        let staleSeam = stale.observe(.audio, rawSeconds: 0.0)
        let seam = try #require(staleSeam)
        #expect(seam.isInitialAlignment)
        #expect(abs((0.0 - stale.offsetSeconds(for: .audio)) - (911.96 - videoOffset)) < 0.01)
    }

    @Test("startAudioAgain preserves a clock shift already established when returning audio moves within 10 s of video's range",
          arguments: [LiveTimelineFold.Stream.video, .audio])
    func startAudioAgainPreservesClockShiftWithinRange(first: LiveTimelineFold.Stream) {
        var fold = LiveTimelineFold(foldsShortForwardJumps: true)
        // Video opens at 2700 s and audio at 2688 s (12 s apart), then both advance 3 s to the first keyframe.
        for i in 0..<75 {
            let t = Double(i) * 0.04
            if first == .video {
                fold.observe(.video, rawSeconds: 2_700.0 + t)
                fold.observe(.audio, rawSeconds: 2_688.0 + t)
            } else {
                fold.observe(.audio, rawSeconds: 2_688.0 + t)
                fold.observe(.video, rawSeconds: 2_700.0 + t)
            }
        }
        fold.observe(.video, rawSeconds: 2_703.0)
        fold.startAudioAgain()

        // Returning audio at 2691 s is only 9 s outside video's [2700, 2703] range, but still on its own clock.
        let seam = fold.observe(.audio, rawSeconds: 2_691.0)
        #expect(seam == nil)
        let foldedVideo = 2_703.0 - fold.offsetSeconds(for: .video)
        let foldedAudio = 2_691.0 - fold.offsetSeconds(for: .audio)
        #expect(abs(foldedAudio - foldedVideo) < 0.001)
        #expect(abs(fold.alignedRawSeconds(for: .audio, rawSeconds: 2_691.0)
                    - fold.alignedRawSeconds(for: .video, rawSeconds: 2_703.0)) < 0.001)
        if first == .video {
            #expect(abs(fold.offsetSeconds(for: .audio) - (-12.0)) < 0.001)
        } else {
            #expect(abs(fold.offsetSeconds(for: .audio) - 0.0) < 0.001)
            #expect(abs(fold.offsetSeconds(for: .video) - 12.0) < 0.001)
        }
    }

    @Test("startAudioAgain falls back to the range test when returning audio moves 10 s or more or video crosses a seam")
    func startAudioAgainFallsBackWhenAudioJumpsOrVideoSeams() throws {
        // 1. Audio jumps onto video's raw clock (>= 10 s from remembered audio time 2690.96).
        var audioJumped = LiveTimelineFold(foldsShortForwardJumps: true)
        for i in 0..<75 {
            let t = Double(i) * 0.04
            audioJumped.observe(.audio, rawSeconds: 2_688.0 + t)
            audioJumped.observe(.video, rawSeconds: 2_700.0 + t)
        }
        audioJumped.observe(.video, rawSeconds: 2_703.0)
        audioJumped.startAudioAgain()
        // Returning audio at 2703.0 is 12.04 s from remembered 2690.96 -> falls through and joins video's +12 shift.
        audioJumped.observe(.audio, rawSeconds: 2_703.0)
        let foldedVideo = 2_703.0 - audioJumped.offsetSeconds(for: .video)
        let foldedAudio = 2_703.0 - audioJumped.offsetSeconds(for: .audio)
        #expect(abs(foldedAudio - foldedVideo) < 0.001)

        // 2. Video crosses a large seam after startAudioAgain before audio returns.
        var videoSeamed = LiveTimelineFold(foldsShortForwardJumps: true)
        for i in 0..<75 {
            let t = Double(i) * 0.04
            videoSeamed.observe(.video, rawSeconds: 2_700.0 + t)
            videoSeamed.observe(.audio, rawSeconds: 2_688.0 + t)
        }
        videoSeamed.startAudioAgain()
        videoSeamed.observe(.video, rawSeconds: 9_000.0)
        let seamOpt = videoSeamed.observe(.audio, rawSeconds: 2_691.0)
        let seam = try #require(seamOpt)
        #expect(seam.isInitialAlignment)
        #expect(abs((2_691.0 - videoSeamed.offsetSeconds(for: .audio))
                    - (9_000.0 - videoSeamed.offsetSeconds(for: .video))) < 0.01)

        // 3. Audio dropped before video ever opened does not suppress initial alignment when video later opens far away.
        var beforeVideo = LiveTimelineFold(foldsShortForwardJumps: true)
        beforeVideo.observe(.audio, rawSeconds: 2_335.5)
        beforeVideo.startAudioAgain()
        beforeVideo.observe(.video, rawSeconds: 2_700.0)
        let preVideoSeam = beforeVideo.observe(.audio, rawSeconds: 2_335.9)
        #expect(preVideoSeam?.isInitialAlignment == true)
        #expect(abs((2_335.9 - beforeVideo.offsetSeconds(for: .audio)) - 2_700.0) < 0.001)
    }
}
