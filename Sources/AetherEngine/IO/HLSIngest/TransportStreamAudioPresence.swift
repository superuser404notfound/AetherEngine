import Foundation

/// AE#1221: whether an MPEG-TS segment's PMT declares an audio stream at all.
///
/// A demuxed audio rendition on an ad stitcher (Pluto TV) can open on a bumper segment whose PMT names
/// only video. The TS demuxer counts its streams as complete once the PMT is read, so the companion's
/// open ends inside that one segment and finds no audio, even when the next segment carries it. The
/// companion reader uses this to step over such leading segments.
///
/// Only a positive "no audio here" verdict skips anything. Every PMT section in the head is read, a
/// stream type this check does not know (private data, a new codec) counts as possibly audio, and a
/// section cut short by its packet proves nothing.
enum TransportStreamAudioPresence {
    enum Verdict: Equatable {
        /// A PMT names an audio stream, or a stream that could be one.
        case mayCarryAudio
        /// Every PMT read names only stream types that are never audio.
        case noAudio
        /// No complete PMT in the bytes read, or not MPEG-TS at all.
        case inconclusive
    }

    private static let packetSize = 188

    /// A muxer repeats PAT and PMT at the start of every segment, so the head is enough and a 4 MB
    /// segment is not walked to its end.
    static let scanLimit = 64 * 1024

    /// Video, metadata and ID3 stream types. Anything outside this list keeps the segment.
    static let nonAudioStreamTypes: Set<UInt8> = [
        0x01, // MPEG-1 video
        0x02, // MPEG-2 video
        0x10, // MPEG-4 part 2 video
        0x15, // metadata in PES (timed ID3)
        0x1B, // H.264
        0x20, // H.264 MVC sub-bitstream
        0x24, // HEVC
        0x42, // AVS
        0xDB, // SAMPLE-AES H.264
    ]

    static func classify(_ data: Data) -> Verdict {
        data.withUnsafeBytes { raw -> Verdict in
            let bytes = raw.bindMemory(to: UInt8.self)
            let end = min(bytes.count, scanLimit) / packetSize * packetSize
            guard end > 0, bytes[0] == 0x47 else { return .inconclusive }
            var sawSilentPMT = false
            var packetStart = 0
            while packetStart < end {
                guard bytes[packetStart] == 0x47 else { return .inconclusive }
                if let streamTypes = programMapStreamTypes(bytes, packetStart: packetStart) {
                    if streamTypes.isEmpty || !streamTypes.allSatisfy(nonAudioStreamTypes.contains) {
                        return .mayCarryAudio
                    }
                    sawSilentPMT = true
                }
                packetStart += packetSize
            }
            return sawSilentPMT ? .noAudio : .inconclusive
        }
    }

    /// The elementary stream types of the PMT section this packet opens, nil when it opens none or the
    /// section runs past the packet (a list cut short could hide the audio stream).
    private static func programMapStreamTypes(_ bytes: UnsafeBufferPointer<UInt8>, packetStart: Int) -> [UInt8]? {
        guard bytes[packetStart + 1] & 0x40 != 0 else { return nil } // payload_unit_start
        let adaptationControl = (bytes[packetStart + 3] >> 4) & 0x03
        guard adaptationControl == 1 || adaptationControl == 3 else { return nil }
        var payload = packetStart + 4
        let packetEnd = packetStart + packetSize
        if adaptationControl == 3 {
            payload += 1 + Int(bytes[payload])
            guard payload < packetEnd else { return nil }
        }
        payload += 1 + Int(bytes[payload]) // pointer_field
        guard payload + 12 <= packetEnd, bytes[payload] == 0x02 else { return nil }
        let sectionLength = (Int(bytes[payload + 1] & 0x0F) << 8) | Int(bytes[payload + 2])
        let sectionEnd = payload + 3 + sectionLength - 4 // before the CRC
        guard sectionLength >= 13, sectionEnd <= packetEnd else { return nil }
        let programInfoLength = (Int(bytes[payload + 10] & 0x0F) << 8) | Int(bytes[payload + 11])
        var stream = payload + 12 + programInfoLength
        var types: [UInt8] = []
        while stream + 5 <= sectionEnd {
            types.append(bytes[stream])
            let infoLength = (Int(bytes[stream + 3] & 0x0F) << 8) | Int(bytes[stream + 4])
            stream += 5 + infoLength
        }
        guard stream == sectionEnd else { return nil }
        return types
    }
}
