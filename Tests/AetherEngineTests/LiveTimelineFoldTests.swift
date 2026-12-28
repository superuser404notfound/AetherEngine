import Testing
@testable import AetherEngine

/// AE#1053: the software fold finds each stream's seams on that stream's own timestamps. The read
/// orders below are the shape of an MPEG-TS splice, where the two streams cross a seam at different
/// bytes, so a packet of one stream is read between the other stream's seam and its own.
@Suite("Live timeline fold per stream")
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
}
