import Foundation
import AetherLibavcodec
import AetherLibavutil

/// What a video packet carries besides the picture, as the source holds it: the Dolby Vision RPU and the
/// HDR10+ (SMPTE ST 2094-40) payload. Reported by the native path's segment producer before any change to the
/// packet (`LoadOptions.hdr10PlusHandling`, Profile 7 conversion), so a host sees the file's metadata whatever
/// is presented.
public struct VideoPacketMetadata: Sendable, Equatable {
    /// Presentation time on the source axis, in seconds (the axis `seek(to:)` and subtitle cues use).
    public let sourceSeconds: Double
    public let isKeyframe: Bool
    /// The Dolby Vision RPU NAL unit (HEVC type 62), including its two-byte NAL header, still escaped.
    /// nil when the packet has none.
    public let doviRPU: Data?
    /// The HDR10+ ITU-T T.35 payload, starting at the country code (0xB5). nil when the packet has none.
    public let hdr10Plus: Data?
    /// The producer generation (as in `NativeVideoFrameTime.epoch`). A producer restarted by a seek reports a
    /// range it reads again under a newer epoch.
    public let epoch: UInt64

    public init(sourceSeconds: Double, isKeyframe: Bool, doviRPU: Data?, hdr10Plus: Data?, epoch: UInt64) {
        self.sourceSeconds = sourceSeconds
        self.isKeyframe = isKeyframe
        self.doviRPU = doviRPU
        self.hdr10Plus = hdr10Plus
        self.epoch = epoch
    }
}

/// Called on the producer's pump thread, in decode order, for every video packet it muxes. Must not block.
public typealias VideoPacketMetadataObserver = @Sendable (VideoPacketMetadata) -> Void

enum VideoPacketMetadataExtract {
    /// The first HEVC UNSPEC62 (Dolby Vision RPU) NAL unit in the packet, with its NAL header.
    static func doviRPU(_ packet: UnsafePointer<AVPacket>, codecID: AVCodecID, framing: VideoNALFraming) -> Data? {
        guard codecID == AV_CODEC_ID_HEVC, let data = packet.pointee.data, packet.pointee.size > 2 else { return nil }
        var found: Data?
        VideoNALUnits.forEach(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)), framing: framing) { _, payload in
            if payload.count >= 2, (data[payload.lowerBound] >> 1) & 0x3F == 62 {
                found = Data(bytes: data + payload.lowerBound, count: payload.count)
                return false
            }
            return true
        }
        return found
    }
}
