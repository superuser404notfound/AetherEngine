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
}
