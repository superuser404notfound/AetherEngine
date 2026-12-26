import AudioToolbox
import CoreMedia
import Foundation

/// The decoded sound an `AudioOutput` was handed and has not played yet, read back faster or slower with
/// its pitch following, the way a turntable reads a groove.
///
/// It resamples instead of leaving the speed to the renderer. A renderer answers every rate change by
/// pausing its audio queue and starting it again, 30 to 100 ms of silence each, whichever time-pitch
/// algorithm it runs, so a speed that follows a hand 30 times a second is silent for as long as the hand moves.
struct VarispeedReader {

    private struct Piece {
        let buffer: CMSampleBuffer
        let start: Double
        let frames: Int
        let format: AudioStreamBasicDescription

        var end: Double { start + Double(frames) / format.mSampleRate }

        func sounds(like other: Piece) -> Bool {
            format.mSampleRate == other.format.mSampleRate && format.mChannelsPerFrame == other.format.mChannelsPerFrame
        }
    }

    private var pieces: [Piece] = []
    /// The piece the read head stands in, and where in it, in frames.
    private var index = 0
    private var frame = 0.0
    /// Nothing before this is read: where the clock was put. A demuxer lands before the target of a seek.
    private var first = -Double.infinity

    /// Interleaved 32-bit float, what `AudioDecoder` writes.
    private static func pcmFormat(of buffer: CMSampleBuffer) -> AudioStreamBasicDescription? {
        guard let format = CMSampleBufferGetFormatDescription(buffer)
            .flatMap({ CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }),
              format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBytesPerFrame == format.mChannelsPerFrame * 4 else { return nil }
        return format
    }

    mutating func append(_ buffer: CMSampleBuffer) {
        guard let format = Self.pcmFormat(of: buffer) else { return }
        // Without a time of its own it goes on where the last one ended. As a NaN it would stop `drop` for good.
        let stamp = CMSampleBufferGetPresentationTimeStamp(buffer)
        guard let begin = stamp.isNumeric ? stamp.seconds : pieces.last?.end else { return }
        pieces.append(Piece(buffer: buffer, start: begin,
                            frames: CMSampleBufferGetNumSamples(buffer), format: format))
        start(at: first)
    }

    /// Reads from `seconds` on, also of what is appended later.
    mutating func start(at seconds: Double) {
        first = seconds
        if let position, position < seconds { move(to: seconds) }
    }

    #if DEBUG
    var heldSeconds: Double { pieces.reduce(0) { $0 + $1.end - $1.start } }
    #endif

    /// Lets go of what ended before `seconds`, except the piece the interpolation still looks back into.
    mutating func drop(before seconds: Double) {
        let played = pieces.prefix { $0.end < seconds }.count
        let drops = max(0, min(played, index) - 1)
        guard drops > 0 else { return }
        pieces.removeFirst(drops)
        index -= drops
    }

    mutating func removeAll() {
        self = VarispeedReader()
    }

    /// Puts the read head at `seconds`, or on the first sample after it.
    mutating func move(to seconds: Double) {
        index = pieces.firstIndex { $0.end > seconds } ?? pieces.count
        frame = index < pieces.count ? max(0, (seconds - pieces[index].start) * pieces[index].format.mSampleRate) : 0
    }

    /// The time of the sample under the read head, nil with nothing left to read.
    var position: Double? {
        guard index < pieces.count else { return nil }
        return pieces[index].start + frame / pieces[index].format.mSampleRate
    }

    /// The next `seconds` of output at `factor` times the speed, stamped `time`. Shorter where the sound
    /// ends or changes format, nil with nothing left to read.
    mutating func read(seconds: Double, factor: Double, at time: CMTime) -> CMSampleBuffer? {
        if factor == 1 { frame.round() }
        advance()
        guard index < pieces.count, let format = CMSampleBufferGetFormatDescription(pieces[index].buffer) else { return nil }
        let first = pieces[index]
        let wanted = Int(seconds * first.format.mSampleRate)
        // Between two samples the curve needs the one before and the two after; on a sample, only that one.
        let interpolates = factor != 1 || frame != frame.rounded()
        var available = 0
        var end = index
        while end < pieces.count, pieces[end].sounds(like: first), Double(available) < frame + Double(wanted) * factor + 3 {
            available += pieces[end].frames
            end += 1
        }
        let runGoesOn = end == pieces.count || pieces[end].sounds(like: first)
        let last = available - (interpolates && runGoesOn ? 3 : 1)
        let count = min(wanted, Int(((Double(last) + 1 - frame) / factor).rounded(.up)))
        guard count > 0 else { return nil }

        let channels = Int(first.format.mChannelsPerFrame)
        let from = Int(frame) - 1
        let source = samples(from: from, count: Int(frame + Double(count - 1) * factor) + 3 - from, channels: channels)
        var output = [Float](repeating: 0, count: count * channels)
        for i in 0 ..< count {
            let at = frame + Double(i) * factor
            let t = Float(at - at.rounded(.down))
            let base = (Int(at) - from) * channels
            for channel in 0 ..< channels {
                let here = base + channel
                let (a, b) = (source[here - channels], source[here])
                let (c, d) = (source[here + channels], source[here + 2 * channels])
                // Catmull-Rom, which is exactly `b` at t = 0.
                output[i * channels + channel] = b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)))
            }
        }
        frame += Double(count) * factor
        return output.withUnsafeBytes {
            AudioSampleBuffers.make(bytes: $0, time: time, formatDescription: format, sampleCount: count, compressedPacket: false)
        }
    }

    private mutating func advance() {
        while index < pieces.count, frame >= Double(pieces[index].frames) {
            let piece = pieces[index]
            index += 1
            frame = index < pieces.count && pieces[index].sounds(like: piece) ? frame - Double(piece.frames) : 0
        }
    }

    /// `count` frames from `start`, counted from the head's piece. What the run does not hold repeats its edge.
    private func samples(from start: Int, count: Int, channels: Int) -> [Float] {
        var result = [Float](repeating: 0, count: count * channels)
        let lookBack = index > 0 && pieces[index - 1].sounds(like: pieces[index]) ? 1 : 0
        var at = lookBack == 1 ? -pieces[index - 1].frames : 0
        var (held, filled) = (start, start)
        for piece in pieces[(index - lookBack)...] {
            guard at < start + count, piece.sounds(like: pieces[index]) else { break }
            let (low, high) = (max(at, start), min(at + piece.frames, start + count))
            if low < high, let block = CMSampleBufferGetDataBuffer(piece.buffer) {
                let bytes = channels * MemoryLayout<Float>.size
                _ = result.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(block, atOffset: (low - at) * bytes, dataLength: (high - low) * bytes,
                                               destination: $0.baseAddress! + (low - start) * bytes)
                }
                if filled == start { held = low }
                filled = high
            }
            at += piece.frames
        }
        for missing in start ..< max(start, held) {
            for channel in 0 ..< channels { result[(missing - start) * channels + channel] = result[(held - start) * channels + channel] }
        }
        for missing in max(filled, start + 1) ..< max(filled, start + count, start + 1) {
            for channel in 0 ..< channels { result[(missing - start) * channels + channel] = result[(missing - start - 1) * channels + channel] }
        }
        return result
    }
}
