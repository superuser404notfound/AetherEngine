import AetherLibavutil
import CoreMedia
import Testing
@testable import AetherEngine

/// AE#1466: Matroska's whole milliseconds made a 23.976 fps film step 41 and 42 ms on the software path.
@Suite("AE#1466: even frame times on the software path", .timeLimit(.minutes(3)))
struct SoftwareFrameCadenceTests {
    private static let milliseconds = AVRational(num: 1, den: 1000)
    private static let film = AVRational(num: 24000, den: 1001)

    private static func stamps(_ rate: AVRational, _ frames: Range<Int>) -> [CMTime] {
        frames.map {
            let exact = Double($0) * 1000 * Double(rate.den) / Double(rate.num)
            return CMTime(value: Int64(exact.rounded()), timescale: 1000)
        }
    }

    private static func gaps(_ times: [CMTime]) -> [CMTime] {
        zip(times.dropFirst(), times).map { CMTimeSubtract($0, $1) }
    }

    @Test("a constant-rate film comes out evenly spaced, an hour in as well", arguments: [
        AVRational(num: 24000, den: 1001), AVRational(num: 24, den: 1),
        AVRational(num: 30000, den: 1001), AVRational(num: 60000, den: 1001),
    ], [0, 86_400])
    func evenSpacing(rate: AVRational, first: Int) throws {
        var cadence = try #require(SoftwareFrameCadence(sourceTimeBase: Self.milliseconds, frameRate: rate))
        let source = Self.stamps(rate, first..<(first + 2000))
        let shown = source.map { cadence.place($0) }
        for (from, to) in zip(source, shown) {
            #expect(to <= from && CMTimeSubtract(from, to) <= cadence.tick)
        }
        // The rhythm settles on the lowest rounding within the first frames.
        #expect(Self.gaps(Array(shown.dropFirst(200))).allSatisfy { $0 == cadence.frame })
        #expect(!Self.gaps(source).allSatisfy { $0 == cadence.frame }, "the source steps unevenly")
    }

    @Test("a seek lands on the rhythm or starts a new one, never later than the source's own time")
    func afterASeek() throws {
        var cadence = try #require(SoftwareFrameCadence(sourceTimeBase: Self.milliseconds, frameRate: Self.film))
        for start in [5000, 100, 90_000] {
            for pts in Self.stamps(Self.film, start..<(start + 100)) {
                let shown = cadence.place(pts)
                #expect(shown <= pts && CMTimeSubtract(pts, shown) <= cadence.tick)
            }
        }
    }

    @Test("a section at another rate moves by a tick at most and stays in order")
    func otherRate() throws {
        var cadence = try #require(SoftwareFrameCadence(sourceTimeBase: Self.milliseconds, frameRate: Self.film))
        let source = Self.stamps(AVRational(num: 30000, den: 1001), 0..<500)
        let shown = source.map { cadence.place($0) }
        for (from, to) in zip(source, shown) {
            #expect(to <= from && CMTimeSubtract(from, to) <= cadence.tick)
        }
        #expect(Self.gaps(shown).allSatisfy { $0 > .zero })
    }

    @Test("a duration is one exact frame up to rounding, anything else is kept")
    func durations() throws {
        let cadence = try #require(SoftwareFrameCadence(sourceTimeBase: Self.milliseconds, frameRate: Self.film))
        #expect(cadence.duration(CMTime(value: 41, timescale: 1000)) == cadence.frame)
        #expect(cadence.duration(CMTime(value: 42, timescale: 1000)) == cadence.frame)
        let double = CMTime(value: 83, timescale: 1000)
        #expect(cadence.duration(double) == double)
        #expect(!cadence.duration(.invalid).isValid)
    }

    @Test("nothing to even out: a fine time base, 25 fps in milliseconds, a rate that is no standard one")
    func notNeeded() {
        #expect(SoftwareFrameCadence(sourceTimeBase: AVRational(num: 1, den: 90_000), frameRate: Self.film) == nil)
        #expect(SoftwareFrameCadence(sourceTimeBase: Self.milliseconds, frameRate: AVRational(num: 25, den: 1)) == nil)
        #expect(SoftwareFrameCadence(sourceTimeBase: Self.milliseconds, frameRate: AVRational(num: 20, den: 1)) == nil)
    }

    @Test("an AVI ticks in whole frames, which is no rounding", arguments: [
        (AVRational(num: 33_367, den: 1_000_000), AVRational(num: 1_000_000, den: 33_367)),
        (AVRational(num: 125, den: 2997), AVRational(num: 2997, den: 125)),
        (AVRational(num: 100, den: 2997), AVRational(num: 2997, den: 100)),
    ])
    func avi(timeBase: AVRational, rate: AVRational) {
        #expect(SoftwareFrameCadence(sourceTimeBase: timeBase, frameRate: rate) == nil)
    }

    @Test("fields the deinterlacer turned into frames come out evenly too")
    func doubledFields() throws {
        var cadence = try #require(SoftwareFrameCadence(
            sourceTimeBase: Self.milliseconds, frameRate: AVRational(num: 30000, den: 1001)))
        let shown = Self.stamps(AVRational(num: 60000, den: 1001), 0..<1000).map { cadence.place($0) }
        #expect(Self.gaps(Array(shown.dropFirst(200))).allSatisfy { $0 == cadence.step })
    }

    @Test("two frames a millisecond apart keep two times")
    func closePair() throws {
        var cadence = try #require(SoftwareFrameCadence(sourceTimeBase: Self.milliseconds, frameRate: Self.film))
        let shown = [0, 41, 42, 83].map { cadence.place(CMTime(value: $0, timescale: 1000)) }
        #expect(Self.gaps(shown).allSatisfy { $0 > .zero })
    }

    @Test("the renderer stamps the sample with the even time, and with the source's when it has no cadence")
    @MainActor
    func rendererUsesIt() throws {
        let renderer = SampleBufferRenderer()
        let source = Self.stamps(Self.film, 0..<300)
        func times() -> [(pts: CMTime, duration: CMTime)] {
            zip(source, source.dropFirst()).map { renderer.sampleTiming(pts: $0, nextPTS: $1) }
        }
        #expect(times().map(\.pts) == Array(source.dropLast()))
        let cadence = try #require(SoftwareFrameCadence(sourceTimeBase: Self.milliseconds, frameRate: Self.film))
        renderer.setFrameCadence(cadence)
        let even = times().dropFirst(200)
        #expect(Self.gaps(even.map(\.pts)).allSatisfy { $0 == cadence.frame })
        #expect(even.allSatisfy { $0.duration == cadence.frame })
    }
}
