import Foundation
import AetherLibavutil

/// Shaping on an Atmos speaker bed, every channel of it: the bed a TrueHD Atmos or DTS:X render
/// produces, or the one the system decodes E-AC-3 JOC into. Night mode, a dialogue lift and a loudness
/// target then leave the heights and the objects' placement where they are, where the channel bridge
/// would play the stream's 7.1 or 5.1 presentation instead.
///
/// The dialogue lift is a gain on the bed's centre, the same thing `AudioShapingMatrix` does for a
/// channel source; the rest is `AudioShapingGraph` at the bed's width, its compressor linked across
/// every channel and its limiter at -1 dBFS. Interleaved Float32 in and out, positions in frames: the
/// graph hands each output back with the position of its first frame, so the stamps stay on the
/// source whatever the filters hold back.
///
/// Not thread safe: the owner serialises every call.
final class BedShaper {
    let channels: Int
    let shaping: AudioShaping
    private let centre: Int?
    private let dialogueGain: Float
    private let graph: AudioShapingGraph
    private var lifted: [Float] = []

    /// nil when the filter graph cannot be built for the bed; the caller then plays it unshaped.
    init?(shaping: AudioShaping, speakers: [SpatialSpeaker], sampleRate: Int) {
        let c = shaping.clamped
        var layout = AVChannelLayout()
        defer { av_channel_layout_uninit(&layout) }
        guard !speakers.isEmpty, av_channel_layout_custom_init(&layout, Int32(speakers.count)) >= 0 else { return nil }
        for (i, speaker) in speakers.enumerated() { layout.u.map[i].id = speaker.avChannel }
        guard let graph = AudioShapingGraph(shaping: c, sampleRate: Int32(sampleRate), layout: &layout,
                                            sourceHasCentre: true, outputFormat: AV_SAMPLE_FMT_FLT) else { return nil }
        self.graph = graph
        self.shaping = c
        channels = speakers.count
        centre = speakers.firstIndex(of: .center)
        dialogueGain = Float(c.dialogueGain)
    }

    /// `frames` interleaved frames starting at `position`; `emit` gets every interleaved output the graph
    /// has ready, with its frame count and the position of its first frame.
    func process(_ samples: UnsafePointer<Float>, frames: Int, position: Int64,
                 emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        guard frames > 0 else { return }
        withoutActuallyEscaping(emit) { emit in
            let forward: ([UnsafeMutableRawPointer?], Int, Int64?) -> Void = { planes, count, pts in
                guard let base = planes.first ?? nil else { return }
                emit(UnsafePointer(base.assumingMemoryBound(to: Float.self)), count, pts)
            }
            guard let centre, dialogueGain != 1 else {
                graph.process(samples, frames: frames, pts: position, emit: forward)
                return
            }
            let count = frames * channels
            if lifted.count < count { lifted = [Float](repeating: 0, count: count) }
            lifted.withUnsafeMutableBufferPointer { out in
                out.baseAddress!.update(from: samples, count: count)
                var i = centre
                while i < count {
                    out[i] *= dialogueGain
                    i += channels
                }
                graph.process(UnsafePointer(out.baseAddress!), frames: frames, pts: position, emit: forward)
            }
        }
    }

    /// Pushes out what the filters hold, for an end of input or a jump. `reset()` before the next input.
    func drain(emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        graph.drain { planes, count, pts in
            guard let base = planes.first ?? nil else { return }
            emit(UnsafePointer(base.assumingMemoryBound(to: Float.self)), count, pts)
        }
    }

    /// Drops what the filters hold (a seek): their history belongs to the old position.
    func reset() { graph.reset() }

    /// The loudness gain in force, for the log; nil without a target.
    var loudnessGainDB: Double? { graph.loudnessGainDB }
}
