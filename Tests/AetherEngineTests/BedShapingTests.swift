import Testing
import Foundation
@testable import AetherEngine
import AetherLibavutil

/// AE#923 on an Atmos bed: night mode, a dialogue lift and loudness run at the bed's full width, so a
/// rendered or system-decoded bed keeps its heights instead of giving way to the channel bridge.
@Suite("Shaping on an Atmos bed", .timeLimit(.minutes(3)))
struct BedShapingTests {

    /// -40 dBFS RMS on every channel, the same sine on each, interleaved.
    private static func tone(channels: Int, frames: Int, start: Int = 0, amplitude: Float = 0.01 * 2.0.squareRoot().f) -> [Float] {
        var out = [Float](repeating: 0, count: frames * channels)
        for f in 0..<frames {
            let v = amplitude * sinf(Float(start + f) * 2 * .pi * 440 / 48_000)
            for c in 0..<channels { out[f * channels + c] = v }
        }
        return out
    }

    private static func rmsDB(_ samples: [Float], channel: Int, channels: Int, from: Int) -> Double {
        var sum = 0.0, n = 0
        var i = from * channels + channel
        while i < samples.count { sum += Double(samples[i] * samples[i]); n += 1; i += channels }
        return n > 0 ? 10 * log10(sum / Double(n)) : -.infinity
    }

    /// Runs `chunks` chunks of the tone through a shaper and returns the output, interleaved, with the
    /// positions the shaper stamped.
    private static func run(_ shaper: BedShaper, channels: Int, chunks: Int, chunk: Int = 1024)
        -> (samples: [Float], positions: [(Int64, Int)]) {
        var out: [Float] = []
        var positions: [(Int64, Int)] = []
        let collect: (UnsafePointer<Float>, Int, Int64?) -> Void = { p, n, pts in
            out.append(contentsOf: UnsafeBufferPointer(start: p, count: n * channels))
            positions.append((pts ?? -1, n))
        }
        for k in 0..<chunks {
            let input = tone(channels: channels, frames: chunk, start: k * chunk)
            input.withUnsafeBufferPointer { shaper.process($0.baseAddress!, frames: chunk, position: Int64(k * chunk), emit: collect) }
        }
        shaper.drain(emit: collect)
        return (out, positions)
    }

    @Test("the filter graph builds at every bed's width, 9.1.6 included (a 64-byte layout name cut it short)",
          arguments: SpatialSpeakerLayout.allCases)
    func graphBuilds(layout: SpatialSpeakerLayout) {
        #expect(BedShaper(shaping: AudioShaping(compressor: .night), speakers: layout.speakers, sampleRate: 48_000) != nil)
        #expect(BedShaper(shaping: AudioShaping(dialogueGainDB: 6, compressor: .night, loudnessTargetLUFS: -24),
                          speakers: layout.speakers, sampleRate: 48_000) != nil)
    }

    @Test("night mode lifts a quiet bed by its makeup on every channel, heights as much as the floor",
          arguments: [SpatialSpeakerLayout.l714, .l916])
    func nightKeepsHeights(layout: SpatialSpeakerLayout) throws {
        let shaper = try #require(BedShaper(shaping: AudioShaping(compressor: .night), speakers: layout.speakers,
                                            sampleRate: 48_000))
        let channels = layout.channelCount
        let out = Self.run(shaper, channels: channels, chunks: 96).samples
        // Below the -30 dBFS threshold the compressor leaves the level and the makeup adds 10 dB.
        for (c, speaker) in layout.speakers.enumerated() {
            let db = Self.rmsDB(out, channel: c, channels: channels, from: 48_000)
            #expect(abs(db - -30) < 1.5, "\(speaker) at \(db) dBFS")
        }
    }

    @Test("a dialogue lift raises the bed's centre and nothing else")
    func dialogueLiftsCentre() throws {
        let layout = SpatialSpeakerLayout.l714
        let shaper = try #require(BedShaper(shaping: AudioShaping(dialogueGainDB: 6), speakers: layout.speakers,
                                            sampleRate: 48_000))
        let channels = layout.channelCount
        let out = Self.run(shaper, channels: channels, chunks: 48).samples
        let centre = try #require(layout.speakers.firstIndex(of: .center))
        for c in 0..<channels {
            let db = Self.rmsDB(out, channel: c, channels: channels, from: 24_000)
            #expect(abs(db - (c == centre ? -34 : -40)) < 0.2, "channel \(c) at \(db) dBFS")
        }
    }

    @Test("every input frame comes out once, stamped where it went in")
    func positionsFollowTheInput() throws {
        let layout = SpatialSpeakerLayout.l916
        let shaper = try #require(BedShaper(shaping: AudioShaping(compressor: .night), speakers: layout.speakers,
                                            sampleRate: 48_000))
        let positions = Self.run(shaper, channels: layout.channelCount, chunks: 20).positions
        #expect(positions.reduce(0) { $0 + $1.1 } == 20 * 1024)
        #expect(positions.first?.0 == 0)
        for (a, b) in zip(positions, positions.dropFirst()) { #expect(b.0 == a.0 + Int64(a.1)) }
    }

    @Test("the shaped sink hands the packer every frame at its position, and a restart lands the held tail first")
    func shapedSinkKeepsPositions() throws {
        let layout = SpatialSpeakerLayout.l714
        let shaper = try #require(BedShaper(shaping: AudioShaping(compressor: .night), speakers: layout.speakers,
                                            sampleRate: 48_000))
        let packer = PCMBedPacker(channels: layout.channelCount, bufferFrames: 4096)
        let sink = ShapedBedSink(inner: packer, shaper: shaper, bufferFrames: 4096)
        var buffer = sink.takeInitialBuffer()
        func submit(_ k: Int, base: Int64) {
            buffer.ensureCapacity(2048, keeping: 0)
            for c in 0..<layout.channelCount {
                for f in 0..<2048 { buffer.planes[c][f] = 0.01 * sinf(Float(k * 2048 + f) * 0.05) }
            }
            buffer = sink.submit(buffer, frames: 2048, position: base + Int64(k * 2048))
        }
        for k in 0..<4 { submit(k, base: 10_000) }
        sink.restart()
        for k in 0..<4 { submit(k, base: 100_000) }
        let packets = sink.finish().packets + sink.collect().packets
        let frames = packets.reduce(0) { $0 + $1.frames }
        #expect(frames == 8 * 2048)
        #expect(packets.allSatisfy { $0.data.count == $0.frames * layout.channelCount * 3 })
        let before = packets.filter { $0.pts < 100_000 }
        let after = packets.filter { $0.pts >= 100_000 }
        #expect(before.reduce(0) { $0 + $1.frames } == 4 * 2048)
        #expect(before.first?.pts == 10_000)
        #expect(after.first?.pts == 100_000)
        for run in [before, after] {
            for (a, b) in zip(run, run.dropFirst()) { #expect(b.pts == a.pts + Int64(a.frames)) }
        }
    }

    @Test("a bed is shaped in place only without a channel cap and without binaural")
    func whenABedIsShapedInPlace() {
        #expect(AudioShaping(compressor: .night).shapesBedInPlace)
        #expect(AudioShaping(dialogueGainDB: 6).shapesBedInPlace)
        #expect(AudioShaping(loudnessTargetLUFS: -24).shapesBedInPlace)
        #expect(!AudioShaping().shapesBedInPlace)
        #expect(!AudioShaping(maxChannels: 6, compressor: .night).shapesBedInPlace)
        // A cap of 8 is no cap, as in `isActive`.
        #expect(AudioShaping(maxChannels: 8, compressor: .night).shapesBedInPlace)
        #expect(!AudioShaping(maxChannels: 7, compressor: .night).shapesBedInPlace)
        #expect(!AudioShaping(compressor: .night, binaural: true).shapesBedInPlace)
        #expect(!AudioShaping(binaural: true).shapesBedInPlace)
    }
}

private extension Double {
    var f: Float { Float(self) }
}
