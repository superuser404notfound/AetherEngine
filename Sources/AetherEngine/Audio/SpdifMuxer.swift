import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// FFmpeg's `spdif` muxer writing into memory: source packets in, IEC 61937 bursts out, the bytes
/// `ffmpeg -c copy -f spdif` writes for the same packets.
///
/// The transport each codec needs, as FFmpeg packs it:
///
/// | Codec | Channels | Rate | Burst period |
/// |---|---|---|---|
/// | AC-3, DTS core | 2 | source rate | one frame |
/// | E-AC-3 | 2 | 4 x source rate | six audio blocks |
/// | DTS-HD (type IV) | 2 | 192 kHz (`dtshd_rate`) | one frame, the core alone for each frame that does not fit |
/// | DTS-HD (type IV, HBR) | 8 | 192 kHz (`dtshd_rate` 768000) | one frame, the same fallback, rarely needed |
/// | TrueHD | 8 | 192 kHz (HDMI high bit rate) | 24 access units in one Dolby MAT frame |
///
/// Not thread-safe: the owner serialises `write` and `reset`.
final class SpdifMuxer {

    enum Codec: Equatable, Sendable, CustomStringConvertible {
        case ac3
        case eac3
        case dts
        /// DTS carrying an HD extension (Master Audio, High Resolution), sent whole as type IV.
        case dtsHD
        /// DTS-HD over HDMI high bit rate: the same type IV bursts at four times the rate, carried as
        /// eight channels at 192 kHz like TrueHD's MAT. Fits a DTS:X peak the stereo transport cannot.
        case dtsHDHighBitRate
        case trueHD

        var description: String {
            switch self {
            case .ac3: return "AC-3"
            case .eac3: return "E-AC-3"
            case .dts: return "DTS"
            case .dtsHD: return "DTS-HD"
            case .dtsHDHighBitRate: return "DTS-HD (HBR)"
            case .trueHD: return "TrueHD"
            }
        }

        var carriesDolbyDialnorm: Bool { self == .ac3 || self == .eac3 }

        var channels: Int { self == .trueHD || self == .dtsHDHighBitRate ? 8 : 2 }

        func outputSampleRate(sourceSampleRate: Int) -> Int {
            switch self {
            case .ac3, .dts: return sourceSampleRate
            case .eac3: return sourceSampleRate * 4
            case .dtsHD, .dtsHDHighBitRate, .trueHD: return 192_000
            }
        }
    }

    enum MuxError: Error, Equatable {
        case noMuxer
        case open(Int32)
        case write(Int32)
    }

    let codec: Codec
    let outputSampleRate: Int
    /// AC-3 and E-AC-3 only: the frames go out with a dialogue level of -31 (`DolbyDialnorm`).
    private let ignoresDialnorm: Bool
    private var loggedDialnorm = false
    /// Bytes per output frame: 16-bit samples across `codec.channels`.
    var bytesPerFrame: Int { codec.channels * 2 }

    private let codecpar: UnsafeMutablePointer<AVCodecParameters>
    private var ctx: UnsafeMutablePointer<AVFormatContext>?
    private let sink = Sink()

    /// Collects what the muxer writes. Boxed so the AVIO callback can reach it through `opaque`.
    private final class Sink {
        var bytes: [UInt8] = []
    }

    /// How long the core alone goes out after a DTS-HD frame too large for the transport (AE#1302).
    static let dtsHDFallbackSeconds: Int = {
        guard let raw = ProcessInfo.processInfo.environment["AETHER_BITSTREAM_DTSHD_FALLBACK_S"] else { return 0 }
        guard let seconds = Int(raw), (0...60).contains(seconds) else {
            EngineLog.emit("[Passthrough] AETHER_BITSTREAM_DTSHD_FALLBACK_S=\(raw) is not 0 to 60 whole seconds; "
                           + "using 0", category: .swPlayback)
            return 0
        }
        return seconds
    }()

    init(codec: Codec, codecpar source: UnsafePointer<AVCodecParameters>, ignoresDialnorm: Bool = false) throws {
        self.codec = codec
        self.ignoresDialnorm = ignoresDialnorm && codec.carriesDolbyDialnorm
        self.outputSampleRate = codec.outputSampleRate(sourceSampleRate: Int(source.pointee.sample_rate))
        guard let copy = avcodec_parameters_alloc() else { throw MuxError.noMuxer }
        guard avcodec_parameters_copy(copy, source) >= 0 else {
            var p: UnsafeMutablePointer<AVCodecParameters>? = copy
            avcodec_parameters_free(&p)
            throw MuxError.noMuxer
        }
        copy.pointee.codec_tag = 0
        self.codecpar = copy
        try open()
    }

    deinit {
        close()
        var p: UnsafeMutablePointer<AVCodecParameters>? = codecpar
        avcodec_parameters_free(&p)
    }

    /// One source packet in, the burst bytes it completed out (none while E-AC-3 or TrueHD still collect).
    func write(_ packet: UnsafePointer<AVPacket>) throws -> [UInt8] {
        guard let ctx else { throw MuxError.write(-1) }
        guard let copy = av_packet_clone(packet) else { throw MuxError.write(-1) }
        var owned: UnsafeMutablePointer<AVPacket>? = copy
        defer { av_packet_free(&owned) }
        copy.pointee.stream_index = 0
        // The muxer does not read time (AVFMT_NOTIMESTAMPS), but its TrueHD padding does read the stream's
        // own input timing; a stamp in the wrong base only costs the generic monotonic checks, so drop it.
        copy.pointee.pts = Int64.min
        copy.pointee.dts = Int64.min
        // The clone shares its bytes with the packet the audio tap still decodes.
        if ignoresDialnorm, av_packet_make_writable(copy) >= 0, let data = copy.pointee.data {
            let level = DolbyDialnorm.neutralize(UnsafeMutableBufferPointer(start: data, count: Int(copy.pointee.size)))
            if !loggedDialnorm {
                loggedDialnorm = true
                EngineLog.emit("[Passthrough] \(codec) dialnorm "
                               + (level.map { "-\($0) goes out as -\(DolbyDialnorm.unattenuated)" } ?? "not readable, left as it is"),
                               category: .swPlayback)
            }
        }
        let status = av_write_frame(ctx, copy)
        guard status >= 0 else { throw MuxError.write(status) }
        avio_flush(ctx.pointee.pb)
        defer { sink.bytes.removeAll(keepingCapacity: true) }
        return sink.bytes
    }

    /// Drops what the muxer collects between bursts (a seek): a fresh muxer, the cheapest way to clear it.
    func reset() throws {
        close()
        try open()
    }

    // MARK: - Lifecycle

    private func open() throws {
        var out: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_alloc_output_context2(&out, nil, "spdif", nil) >= 0, let context = out else {
            throw MuxError.noMuxer
        }
        let bufferSize: Int32 = 64 * 1024
        guard let buffer = av_malloc(Int(bufferSize))?.assumingMemoryBound(to: UInt8.self),
              let pb = avio_alloc_context(
                buffer, bufferSize, 1, Unmanaged.passUnretained(sink).toOpaque(), nil,
                { opaque, data, size in
                    guard let opaque, let data, size > 0 else { return size }
                    let sink = Unmanaged<Sink>.fromOpaque(opaque).takeUnretainedValue()
                    sink.bytes.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(size)))
                    return size
                }, nil)
        else {
            avformat_free_context(context)
            throw MuxError.noMuxer
        }
        context.pointee.pb = pb
        context.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        guard let stream = avformat_new_stream(context, nil),
              avcodec_parameters_copy(stream.pointee.codecpar, codecpar) >= 0 else {
            Self.free(context)
            throw MuxError.noMuxer
        }
        var options: OpaquePointer?
        if codec == .dtsHD || codec == .dtsHDHighBitRate {
            // The muxer counts its rate in stereo frames: 768000 fills eight channels at 192 kHz.
            av_dict_set(&options, "dtshd_rate", codec == .dtsHD ? "192000" : "768000", 0)
            // FFmpeg's default sends the core alone for 60 s after one frame too large for the transport.
            // A DTS:X track overflows several times a second, so the core never let go (AE#1302).
            // 0 strips only the frame that does not fit. AETHER_BITSTREAM_DTSHD_FALLBACK_S (whole seconds, 0 to
            // 60) holds the core that long instead, to hear whether fewer switches drop out less.
            av_dict_set(&options, "dtshd_fallback_time", "\(Self.dtsHDFallbackSeconds)", 0)
        }
        let status = avformat_write_header(context, &options)
        // The muxer takes out every option it knows. One left over is a misspelled name, ignored silently.
        assert(av_dict_count(options) == 0, "spdif muxer ignored an option")
        av_dict_free(&options)
        guard status >= 0 else {
            Self.free(context)
            throw MuxError.open(status)
        }
        sink.bytes.removeAll(keepingCapacity: true)
        ctx = context
    }

    private func close() {
        guard let context = ctx else { return }
        ctx = nil
        Self.free(context)
    }

    private static func free(_ context: UnsafeMutablePointer<AVFormatContext>) {
        if let pb = context.pointee.pb {
            av_freep(&pb.pointee.buffer)
            var owned: UnsafeMutablePointer<AVIOContext>? = pb
            avio_context_free(&owned)
            context.pointee.pb = nil
        }
        avformat_free_context(context)
    }
}
