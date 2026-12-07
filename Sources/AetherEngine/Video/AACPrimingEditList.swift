import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Sodalite#267: an explicit "trim nothing" edit list for the AAC track of the fragmented init, when the
/// source states its priming.
///
/// movenc writes no `edts` here (`use_editlist=0`), and CoreMedia reads an AAC track without one as
/// primed by 2112 samples, counted at the decoder's core rate (44 ms for AAC-LC at 48 kHz, 88 ms for
/// HE-AAC on a 24 kHz core). It plays the file itself the same way, so for a source that states nothing
/// (MPEG-TS, an MP4 whose audio has no edit list) the guess is what the source would get anyway, and the
/// init is left as it was.
///
/// A source that states its priming (an MP4 edit list, a Matroska `CodecDelay`) gets it folded into the
/// packet timestamps by the demuxer: the priming packets land before 0 and the producer already places
/// every packet at its true time. CoreMedia's guess then comes on top and the audio plays that much early.
/// One `elst` entry (the whole track, media time 0, rate 1) says "trim nothing", the entry ffmpeg's own
/// HLS fMP4 writes. It carries no position, so a restarted muxer writes the same init, which is what
/// `use_editlist=0` is for.
///
/// Measured on macOS 27, AVPlayer over the loopback relay, click against flash, against the source
/// played directly: MP4 with an audio edit list, AAC-LC 45 to 58 ms early and HE-AAC 96 to 111 ms early
/// before, within the run-to-run noise (about 10 ms) after. An MP4 without one was in sync before and
/// stays untouched.
enum AACPrimingEditList {

    /// `edts` holding a version 0 `elst` with one entry: segment_duration 0 (the whole track, the
    /// fragmented-file form ffmpeg writes too), media_time 0, media_rate 1.0.
    static let editBox: [UInt8] = {
        // Appended part by part: Xcode 26 gives up type-checking the same thing as one `+` chain.
        var elst: [UInt8] = bigEndian(28)
        elst += Array("elst".utf8)
        elst += [0, 0, 0, 0]        // version 0, flags 0
        elst += bigEndian(1)        // entry_count
        elst += bigEndian(0)        // segment_duration
        elst += bigEndian(0)        // media_time
        elst += [0, 1, 0, 0]        // media_rate_integer 1, media_rate_fraction 0
        var box: [UInt8] = bigEndian(UInt32(8 + elst.count))
        box += Array("edts".utf8)
        box += elst
        return box
    }()

    /// `initBytes` with `editBox` placed right after the sound track's `tkhd`. Nil when the init has no
    /// parseable sound track, or that track already carries an `edts` (then it says something of its own
    /// and is left alone).
    static func installing(in initBytes: Data) -> Data? {
        let walk = InitSegmentBoxes(initBytes)
        guard let moov = walk.moov, let trak = walk.soundTracks(in: moov).first?.trak,
              walk.child(trak, "edts") == nil, let tkhd = walk.child(trak, "tkhd")
        else { return nil }
        return walk.splice(tkhd.end..<tkhd.end, with: editBox, ancestors: [trak, moov])
    }

    /// Whether the source states this track's priming, so the demuxer already folded it into the
    /// timestamps. `initial_padding` says so for Matroska's `CodecDelay`, and for an MP4 edit list from
    /// FFmpeg 9 on (the bundled FFmpegBuild 4.0.0 is 9.1). FFmpeg 8.1, which a host may still link, leaves
    /// it 0 for an MP4 edit list, so there the edit list shows as a stream duration shorter than its coded
    /// frames: without one the two are equal to the sample.
    static func sourceStatesPriming(_ stream: UnsafePointer<AVStream>, containerFormatName: String?) -> Bool {
        let par = stream.pointee.codecpar.pointee
        guard par.codec_id == AV_CODEC_ID_AAC else { return false }
        return statesPriming(initialPadding: par.initial_padding,
                             containerFormatName: containerFormatName,
                             frames: stream.pointee.nb_frames,
                             frameSize: par.frame_size,
                             sampleRate: par.sample_rate,
                             duration: stream.pointee.duration,
                             timeBase: stream.pointee.time_base)
    }

    static func statesPriming(initialPadding: Int32, containerFormatName: String?, frames: Int64,
                              frameSize: Int32, sampleRate: Int32, duration: Int64,
                              timeBase: AVRational) -> Bool {
        if initialPadding > 0 { return true }
        guard let name = containerFormatName, name.contains("mp4") || name.contains("mov"),
              frames > 0, frameSize > 0, sampleRate > 0, duration > 0, timeBase.num > 0, timeBase.den > 0
        else { return false }
        let perSample = AVRational(num: 1, den: sampleRate)
        let coded = av_rescale_q(frames * Int64(frameSize), perSample, timeBase)
        // At least 64 samples, so a rounding tick between the two time bases never reads as an edit.
        return coded - duration >= av_rescale_q(64, perSample, timeBase)
    }

    private static func bigEndian(_ v: UInt32) -> [UInt8] {
        InitSegmentBoxes.bigEndian(v)
    }
}
