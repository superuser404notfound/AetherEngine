import AetherLibavutil

/// AE#1262: AVPlayer plays a stream-copy audio track as one run of decoded samples from the first one
/// it is given (after a start or a seek) and does not follow the sample timestamps. Measured on macOS
/// with a CoreAudio process tap, direct AVPlayer and the loopback alike: an AAC track whose timestamps
/// step 12 ms ahead every 6.4 s (shared with the video) came out 588 ms ahead of the picture after
/// 317 s, 12 ms more per step. A seek started it over at the steady offset.
///
/// The ledger counts the samples the written frames decode to and compares that with where the
/// timestamps say the next frame plays. Once the timestamps run a whole frame or more ahead, that many
/// silent frames go in before the packet, so the sound stays within one frame of its timestamps.
/// Timestamps that run behind (frames closer together than they decode) are left alone: catching up
/// would mean dropping sound.
///
/// Everything is counted in samples at the track's rate, so a coarse container time base (Matroska's
/// 1 ms) cannot add up to a false gap.
struct AudioCadenceLedger {
    /// Samples one frame decodes to.
    let frameSamples: Int64
    let sampleRate: Int32
    /// The muxer's audio time base, which packet timestamps arrive in.
    let timeBase: AVRational

    /// Where the decoded sound ends, in samples on the timestamp axis. `nil` until the first packet.
    private(set) var decodedEnd: Int64?
    /// The first packet's position, in samples; the budget is a share of the time since then.
    private var anchor: Int64 = 0
    /// Decode time of the last real packet, in `timeBase`.
    private var lastDts: Int64 = Int64.min
    /// Samples of silence put in for steps below `holeSeconds`.
    private var smallStepSamples: Int64 = 0

    /// A step at least this long is a hole, filled whatever the budget (matches the stream-copy hole fill).
    static let holeSeconds = 0.25
    /// Small steps may add at most this share of the time played since the anchor, plus
    /// `smallStepGraceSeconds`. A track whose timestamps run ahead steadily (a wrong sample rate in
    /// the header, say) would otherwise get a silent frame every few frames, which stutters worse than
    /// the drift it fixes, so past it the ledger gives up for good. The field file in AE#1262 runs
    /// 0.08 % ahead, the synthetic one 0.18 %.
    static let maxSmallStepShare = 0.005
    static let smallStepGraceSeconds = 0.25

    /// Set once the budget ran out; the track then plays as it did before the ledger.
    private(set) var gaveUp = false
    /// Longer than this is a broken timestamp, not a gap: start counting over from the packet.
    static let maxFillSeconds = 600.0
    /// Timestamps this far behind the decoded sound mean the timeline moved, not drift: start over.
    static let reanchorBehindSeconds = 1.0

    init?(frameSamples: Int64, sampleRate: Int32, timeBase: AVRational) {
        guard frameSamples > 0, sampleRate > 0, timeBase.num > 0, timeBase.den > 0 else { return nil }
        self.frameSamples = frameSamples
        self.sampleRate = sampleRate
        self.timeBase = timeBase
    }

    private func samples(_ ticks: Int64) -> Int64 {
        av_rescale_q(ticks, timeBase, AVRational(num: 1, den: sampleRate))
    }

    private func ticks(samples: Int64) -> Int64 {
        av_rescale_q(samples, AVRational(num: 1, den: sampleRate), timeBase)
    }

    struct Fill: Equatable {
        /// Decode time of each silent frame, in `timeBase`, strictly between the last packet and the next.
        let timestamps: [Int64]
        /// Whether the step is a hole rather than drift.
        let isHole: Bool
    }

    /// The silent frames to write before a packet at `dts`, or nil when none are due.
    mutating func fill(before dts: Int64) -> Fill? {
        guard !gaveUp, let end = decodedEnd, lastDts != Int64.min, dts > lastDts else { return nil }
        let position = samples(dts)
        let ahead = position - end
        guard ahead >= frameSamples else { return nil }
        guard Double(ahead) / Double(sampleRate) <= Self.maxFillSeconds else { return nil }
        // The excess this step alone brings, past the one frame the last packet plays.
        let stepExcess = position - samples(lastDts) - frameSamples
        let isHole = Double(stepExcess) / Double(sampleRate) >= Self.holeSeconds
        var frames = ahead / frameSamples
        if !isHole {
            let allowed = Int64(Double(position - anchor) * Self.maxSmallStepShare
                                + Self.smallStepGraceSeconds * Double(sampleRate))
            guard smallStepSamples + frames * frameSamples <= allowed else {
                gaveUp = true
                return nil
            }
        }
        // At the frame cadence after the last packet where that fits, else spread evenly over the gap.
        let room = dts - lastDts - 1
        guard room > 0 else { return nil }
        frames = min(frames, room)
        let step = ticks(samples: frameSamples)
        let cadenced = step > 0 && lastDts + step * frames < dts
        let stamps = (1...frames).map { i -> Int64 in
            cadenced ? lastDts + step * i : lastDts + (dts - lastDts) * i / (frames + 1)
        }
        if !isHole { smallStepSamples += frames * frameSamples }
        return Fill(timestamps: stamps, isHole: isHole)
    }

    /// Where the first silent frame would go before `next` once a packet at `dts` is written, without
    /// changing the ledger. The packet at `dts` has to end there: when a fragment closes after it,
    /// movenc moves the next fragment's first sample to the end of the last one, so a duration that
    /// still spans the step put the silent frame on the next packet's timestamp with duration 0.
    func fillStart(afterWriting dts: Int64, before next: Int64) -> Int64? {
        var probe = self
        probe.noteWritten(dts: dts)
        return probe.fill(before: next)?.timestamps.first
    }

    /// A real packet at `dts` was written.
    mutating func noteWritten(dts: Int64) {
        let position = samples(dts)
        if let end = decodedEnd,
           Double(position - end) / Double(sampleRate) <= Self.maxFillSeconds,
           Double(end - position) / Double(sampleRate) <= Self.reanchorBehindSeconds {
            decodedEnd = end + frameSamples
        } else {
            anchor = position
            smallStepSamples = 0
            decodedEnd = position + frameSamples
            lastDts = dts
            return
        }
        lastDts = max(lastDts, dts)
    }

    /// Silent frames were written ahead of the next packet (by the hole fill or this ledger's own fill).
    mutating func noteSilence(frames: Int) {
        guard let end = decodedEnd, frames > 0 else { return }
        decodedEnd = end + Int64(frames) * frameSamples
    }
}
