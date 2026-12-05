import Foundation
import AetherLibavutil
import AetherLibswresample

/// AE#923: the channel half of audio shaping, as a remix matrix for libswresample.
///
/// The downmix is libswresample's own (`swr_build_matrix2` with its default levels: centre and
/// surrounds at -3 dB, LFE dropped unless the host asks for a level, AE#1044), so a capped session folds exactly the way an uncapped one
/// already did whenever the route forced a fold. The dialogue lift is applied to that matrix rather
/// than as a separate pass, so it costs nothing per sample: a source with a front centre gets that
/// input column scaled, wherever the centre lands. A source without a centre is lifted in
/// `AudioShapingGraph` instead (`dialoguenhance`), which separates the dialogue from wide content
/// where a matrix can only raise everything the two sides share.
///
/// The matrix is not normalized: a fold that sums past full scale, and a lift on top of it, is caught
/// by the limiter in `AudioShapingGraph`, which runs whenever shaping is active. Normalizing
/// instead would buy headroom by turning everything down by the worst-case sum (7.6 dB on a 5.1 fold),
/// which is the opposite of what a viewer who cannot hear the dialogue asked for.
enum AudioShapingMatrix {

    /// Row-major `[output][input]` coefficients, `stride` = input channel count, or nil when the
    /// default libswresample would build is already the answer (same layout in and out, no lift).
    ///
    /// A layout of unspecified order (a plain WAV, AAC with a PCE) is read in the default order for
    /// its channel count, the way libswresample itself reads it (AE#908 found the same in the tap).
    static func coefficients(
        input rawInput: UnsafePointer<AVChannelLayout>,
        output rawOutput: UnsafePointer<AVChannelLayout>,
        dialogueGain: Double,
        lfeMixLevel: Double = 0
    ) -> [Double]? {
        let inCount = Int(rawInput.pointee.nb_channels)
        let outCount = Int(rawOutput.pointee.nb_channels)
        guard inCount > 0, outCount > 0 else { return nil }
        var inLayout = AVChannelLayout(), outLayout = AVChannelLayout()
        defer { av_channel_layout_uninit(&inLayout); av_channel_layout_uninit(&outLayout) }
        resolved(rawInput, into: &inLayout)
        resolved(rawOutput, into: &outLayout)
        return withUnsafePointer(to: &inLayout) { input in
            withUnsafePointer(to: &outLayout) { output in
                coefficients(resolvedInput: input, output: output, inCount: inCount, outCount: outCount,
                             dialogueGain: dialogueGain, lfeMixLevel: lfeMixLevel)
            }
        }
    }

    private static func resolved(_ layout: UnsafePointer<AVChannelLayout>, into out: inout AVChannelLayout) {
        if layout.pointee.order == AV_CHANNEL_ORDER_UNSPEC {
            av_channel_layout_default(&out, layout.pointee.nb_channels)
        } else {
            av_channel_layout_copy(&out, layout)
        }
    }

    private static func coefficients(
        resolvedInput input: UnsafePointer<AVChannelLayout>,
        output: UnsafePointer<AVChannelLayout>,
        inCount: Int,
        outCount: Int,
        dialogueGain: Double,
        lfeMixLevel: Double
    ) -> [Double]? {
        let lift = dialogueGain.isFinite && dialogueGain > 1 ? dialogueGain : 1
        // Same layout in and out folds nothing, so the LFE level has nothing to act on there.
        let lfe = lfeMixLevel.isFinite && lfeMixLevel > 0 ? lfeMixLevel : 0
        if lift == 1, av_channel_layout_compare(input, output) == 0 { return nil }

        var matrix = [Double](repeating: 0, count: inCount * outCount)
        // rematrix_volume stays 0: any positive value makes swr_build_matrix2 rescale a full
        // SWR_CH_MAX x SWR_CH_MAX grid at this stride, far past this inCount x outCount buffer, and
        // that read-modify-write corrupted neighbouring heap blocks. 0 skips the rescale; build_matrix
        // only reads the parameter when it is negative, so the coefficients are the same as with 1.
        let built = matrix.withUnsafeMutableBufferPointer { buf in
            swr_build_matrix2(input, output,
                              0.5.squareRoot(), 0.5.squareRoot(), lfe,
                              Double(Int32.max), 0,
                              buf.baseAddress, inCount, AV_MATRIX_ENCODING_NONE, nil)
        }
        guard built >= 0 else { return nil }
        foldWides(&matrix, input: input, inCount: inCount, outCount: outCount)
        guard lift > 1 else { return matrix }

        if let centre = frontCentreIndex(of: input) {
            for o in 0..<outCount { matrix[o * inCount + centre] *= lift }
        }
        return matrix
    }

    /// libswresample's downmix drops a wide pair (WL/WR) it has no output for: it has rules for the
    /// front-of-centre pair, the sides and the backs, none for wides. A wide sits between the front and
    /// the side speaker, so a dropped wide's column becomes the front's and the surround's columns at
    /// -3 dB each (the front's alone when that side has no side or back channel), scaled to the front
    /// column's power. Without that scale a stereo fold, where front and side both land on L, put the
    /// wide at 1.207 there, 1.6 dB over the front itself (AE#1197 review). Columns libswresample placed
    /// are left as they are.
    static func foldWides(_ matrix: inout [Double], input: UnsafePointer<AVChannelLayout>, inCount: Int, outCount: Int) {
        func index(_ channel: AVChannel) -> Int? {
            let i = av_channel_layout_index_from_channel(input, channel)
            return i >= 0 && Int(i) < inCount ? Int(i) : nil
        }
        func column(_ c: Int) -> [Double] { (0..<outCount).map { matrix[$0 * inCount + c] } }
        func power(_ column: [Double]) -> Double { column.reduce(0) { $0 + $1 * $1 } }
        let sides: [(AVChannel, AVChannel, [AVChannel])] = [
            (AV_CHAN_WIDE_LEFT, AV_CHAN_FRONT_LEFT, [AV_CHAN_SIDE_LEFT, AV_CHAN_BACK_LEFT]),
            (AV_CHAN_WIDE_RIGHT, AV_CHAN_FRONT_RIGHT, [AV_CHAN_SIDE_RIGHT, AV_CHAN_BACK_RIGHT]),
        ]
        let half = 0.5.squareRoot()
        for (wide, front, surrounds) in sides {
            guard let w = index(wide), column(w).allSatisfy({ $0 == 0 }), let f = index(front) else { continue }
            let frontColumn = column(f)
            var folded = frontColumn
            if let surround = surrounds.lazy.compactMap(index).first.map(column) {
                folded = zip(frontColumn, surround).map { half * $0 + half * $1 }
                let foldedPower = power(folded)
                if foldedPower > 0 {
                    let scale = (power(frontColumn) / foldedPower).squareRoot()
                    folded = folded.map { $0 * scale }
                }
            }
            for o in 0..<outCount { matrix[o * inCount + w] = folded[o] }
        }
    }

    /// The fold for a resampler that runs without shaping, when libswresample's own would drop a wide
    /// pair; nil otherwise, so every other layout keeps exactly libswresample's fold. `normalized`
    /// follows libswresample's rule for its own matrix (an integer output is normalized so no output
    /// row sums past 1; a float one is not), and holds after the wides are added.
    static func plainFold(input rawInput: UnsafePointer<AVChannelLayout>, output rawOutput: UnsafePointer<AVChannelLayout>,
                          normalized: Bool) -> [Double]? {
        let inCount = Int(rawInput.pointee.nb_channels)
        let outCount = Int(rawOutput.pointee.nb_channels)
        guard inCount > 0, outCount > 0 else { return nil }
        var input = AVChannelLayout(), output = AVChannelLayout()
        defer { av_channel_layout_uninit(&input); av_channel_layout_uninit(&output) }
        resolved(rawInput, into: &input)
        resolved(rawOutput, into: &output)
        let dropsWide = [AV_CHAN_WIDE_LEFT, AV_CHAN_WIDE_RIGHT].contains { channel in
            av_channel_layout_index_from_channel(&input, channel) >= 0
                && av_channel_layout_index_from_channel(&output, channel) < 0
        }
        guard dropsWide, var matrix = coefficients(input: &input, output: &output, dialogueGain: 1) else { return nil }
        // Normalized here, not through swr_build_matrix2's maxval: see the overrun note in `coefficients`.
        if normalized {
            let peak = (0..<outCount).map { o in (0..<inCount).reduce(0) { $0 + abs(matrix[o * inCount + $1]) } }.max() ?? 1
            if peak > 1 { matrix = matrix.map { $0 / peak } }
        }
        return matrix
    }

    /// Hands `plainFold` to an allocated, not yet initialized resampler when there is one.
    static func applyPlainFold(to swr: OpaquePointer, input: UnsafePointer<AVChannelLayout>,
                               output: UnsafePointer<AVChannelLayout>, outputFormat: AVSampleFormat) {
        // libswresample normalizes its own matrix for an integer output and leaves a float one as built.
        let normalized = av_get_packed_sample_fmt(outputFormat).rawValue < AV_SAMPLE_FMT_FLT.rawValue
        guard let matrix = plainFold(input: input, output: output, normalized: normalized) else { return }
        let ret = matrix.withUnsafeBufferPointer { swr_set_matrix(swr, $0.baseAddress, input.pointee.nb_channels) }
        if ret < 0 {
            EngineLog.emit("[AudioShaping] swr_set_matrix refused the wide-pair fold (\(ret)); "
                           + "the default downmix stands", category: .session)
        }
    }

    /// The matrix every resampler in the engine gets before `swr_init`: the shaping stage's when there
    /// is one, else the plain fold, which differs from libswresample's own only for a wide pair.
    static func applyFold(stage: AudioShapingStage?, to swr: OpaquePointer, input: UnsafePointer<AVChannelLayout>,
                          output: UnsafePointer<AVChannelLayout>, outputFormat: AVSampleFormat) {
        if let stage {
            stage.applyMatrix(to: swr, input: input, output: output)
        } else {
            applyPlainFold(to: swr, input: input, output: output, outputFormat: outputFormat)
        }
    }

    /// Whether the source carries a front centre the matrix can lift. Read in the default order for
    /// an unspecified layout, like `coefficients`. A mono source counts as no centre: its one channel
    /// is the whole mix, not the dialogue.
    static func hasCentre(_ layout: UnsafePointer<AVChannelLayout>) -> Bool {
        frontCentreIndex(of: layout) != nil
    }

    /// Hand the matrix to an allocated, not yet initialized resampler. Returns false when the
    /// resampler refused it, in which case the caller's default downmix stands.
    @discardableResult
    static func apply(
        to swr: OpaquePointer,
        input: UnsafePointer<AVChannelLayout>,
        output: UnsafePointer<AVChannelLayout>,
        dialogueGain: Double,
        lfeMixLevel: Double
    ) -> Bool {
        guard let matrix = coefficients(input: input, output: output, dialogueGain: dialogueGain,
                                        lfeMixLevel: lfeMixLevel) else { return true }
        let ret = matrix.withUnsafeBufferPointer { buf in
            swr_set_matrix(swr, buf.baseAddress, input.pointee.nb_channels)
        }
        if ret < 0 {
            EngineLog.emit("[AudioShaping] swr_set_matrix refused the shaping matrix (\(ret)); "
                           + "the default downmix stands", category: .session)
            return false
        }
        return true
    }
}
