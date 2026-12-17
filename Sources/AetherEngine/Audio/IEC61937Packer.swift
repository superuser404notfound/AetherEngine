import Foundation

/// Wraps AC-3, E-AC-3 and DTS frames into IEC 61937 data bursts: the compressed stream disguised as
/// two-channel 16-bit PCM, which a receiver recognises by its sync words and decodes itself.
///
/// A port of the parts of FFmpeg's `spdifenc.c` this engine needs (FFmpegBuild ships without its
/// muxers), byte for byte the same output as `ffmpeg -f spdif` for these codecs, so its tests compare
/// against files that command wrote.
///
/// - AC-3: one burst per frame, 1536 frames of 48 kHz stereo (6144 bytes).
/// - E-AC-3: frames are collected until they cover six audio blocks, then sent as one burst of
///   24576 bytes, which is four times the AC-3 rate and plays at 192 kHz stereo.
/// - DTS: the core only (an HD extension is dropped), one burst per frame at the core's rate.
struct IEC61937Packer {

    enum Codec: Equatable, Sendable {
        case ac3
        case eac3
        case dts
    }

    /// One data burst, with the stereo frames it fills at `outputSampleRate`.
    struct Burst: Equatable {
        var bytes: [UInt8]
        var frames: Int { bytes.count / 4 }
    }

    enum PackError: Error, Equatable {
        case shortPacket
        case badSyncWord(UInt32)
        case unsupportedDTSFrameLength(Int)
        case burstOverflow(payload: Int, period: Int)
    }

    let codec: Codec

    private var held: [UInt8] = []
    private var heldFrames = 0

    init(codec: Codec) {
        self.codec = codec
    }

    /// The PCM rate the bursts play at for a source at `sourceSampleRate`.
    static func outputSampleRate(codec: Codec, sourceSampleRate: Int) -> Int {
        switch codec {
        case .ac3, .dts: return sourceSampleRate
        case .eac3: return sourceSampleRate * 4
        }
    }

    /// Drop what is held between bursts (a seek).
    mutating func reset() {
        held.removeAll(keepingCapacity: true)
        heldFrames = 0
    }

    /// One demuxed packet in, nil while E-AC-3 still collects blocks, else one burst.
    mutating func pack(_ packet: UnsafeRawBufferPointer) throws -> Burst? {
        switch codec {
        case .ac3: return try packAC3(packet)
        case .eac3: return try packEAC3(packet)
        case .dts: return try packDTS(packet)
        }
    }

    // MARK: - Codecs

    private static let ac3Period = 1536 * 4
    private static let eac3Period = 24576
    private static let headerSize = 8

    private func packAC3(_ p: UnsafeRawBufferPointer) throws -> Burst {
        guard p.count >= 6 else { throw PackError.shortPacket }
        let bitstreamMode = UInt16(p[5] & 0x7)
        return try Self.burst(
            dataType: 1 | (bitstreamMode << 8), lengthCode: UInt16(truncatingIfNeeded: ((p.count + 1) & ~1) << 3),
            payload: p, period: Self.ac3Period, preamble: true)
    }

    private mutating func packEAC3(_ p: UnsafeRawBufferPointer) throws -> Burst? {
        guard p.count >= 6 else { throw PackError.shortPacket }
        let repeatsForBlocks: [Int] = [6, 3, 2, 1]
        var repeats = 1
        let bsid = p[5] >> 3
        if bsid > 10, p[4] & 0xC0 != 0xC0 {
            repeats = repeatsForBlocks[Int((p[4] & 0x30) >> 4)]
        }
        held.append(contentsOf: p)
        heldFrames += 1
        guard heldFrames >= repeats else { return nil }
        defer {
            held.removeAll(keepingCapacity: true)
            heldFrames = 0
        }
        return try held.withUnsafeBytes { payload in
            try Self.burst(dataType: 21, lengthCode: UInt16(truncatingIfNeeded: payload.count),
                           payload: payload, period: Self.eac3Period, preamble: true)
        }
    }

    private func packDTS(_ p: UnsafeRawBufferPointer) throws -> Burst {
        guard p.count >= 9 else { throw PackError.shortPacket }
        let sync = UInt32(p[0]) << 24 | UInt32(p[1]) << 16 | UInt32(p[2]) << 8 | UInt32(p[3])
        // 16-bit big-endian core, the only framing Matroska, MP4 and transport streams carry.
        guard sync == 0x7FFE_8001 else { throw PackError.badSyncWord(sync) }
        let blocks = Int((UInt16(p[4]) << 8 | UInt16(p[5])) >> 2 & 0x7F) + 1
        let coreSize = Int((UInt32(p[5]) << 16 | UInt32(p[6]) << 8 | UInt32(p[7])) >> 4 & 0x3FFF) + 1
        let dataType: UInt16
        switch blocks {
        case 16: dataType = 11
        case 32: dataType = 12
        case 64: dataType = 13
        default: throw PackError.unsupportedDTSFrameLength(blocks << 5)
        }
        let period = blocks << 7
        let core = UnsafeRawBufferPointer(rebasing: p[0..<min(coreSize, p.count)])
        // A core that fills the period exactly (DTS-in-WAV, some discs) goes without a preamble.
        let preamble = core.count != period
        let lengthCode = coreSize < p.count ? coreSize << 3 : ((p.count + 1) & ~1) << 3
        return try Self.burst(dataType: dataType, lengthCode: UInt16(truncatingIfNeeded: lengthCode),
                              payload: core, period: period, preamble: preamble)
    }

    // MARK: - Burst

    /// Preamble (Pa Pb Pc Pd) and payload as little-endian 16-bit words, the payload byte-swapped from
    /// its big-endian order, then zeros to the repetition period.
    private static func burst(
        dataType: UInt16, lengthCode: UInt16, payload: UnsafeRawBufferPointer, period: Int, preamble: Bool
    ) throws -> Burst {
        let header = preamble ? headerSize : 0
        let padding = (period - header - payload.count) & ~1
        guard period - header - payload.count >= 0 else {
            throw PackError.burstOverflow(payload: payload.count, period: period)
        }
        var out = [UInt8]()
        out.reserveCapacity(period)
        func put(_ word: UInt16) {
            out.append(UInt8(word & 0xFF))
            out.append(UInt8(word >> 8))
        }
        if preamble {
            put(0xF872)
            put(0x4E1F)
            put(dataType)
            put(lengthCode)
        }
        var i = 0
        while i + 1 < payload.count {
            out.append(payload[i + 1])
            out.append(payload[i])
            i += 2
        }
        if payload.count & 1 == 1 {
            put(UInt16(payload[payload.count - 1]) << 8)
        }
        out.append(contentsOf: repeatElement(0, count: padding))
        return Burst(bytes: out)
    }
}
