import Foundation
import AetherLibavcodec
import AetherLibavutil

/// What a video packet carries besides the picture, as the source holds it: the Dolby Vision RPU and the
/// HDR10+ (SMPTE ST 2094-40) payload. The native path's segment producer reads them as the packet arrives in its
/// pump, before the Profile 7 to 8.1 conversion, the RPU gap fill and `LoadOptions.hdr10PlusHandling`. So a host
/// sees the file's metadata whatever is presented. A Profile 7 RPU reads as Profile 7, and a frame the file gives
/// no RPU reads nil. Under the FEL curve fold, which converts packets before they reach the pump, the RPU is
/// kept on the packet as read and reported from there. Both fields are read from H.264 / HEVC only (the RPU from
/// HEVC). An AV1 source, Dolby Vision Profile 10 included, reports nil in both.
public struct VideoPacketMetadata: Sendable, Equatable {
    /// Presentation time on the source axis, in seconds (the axis `seek(to:)` and subtitle cues use).
    public let sourceSeconds: Double
    public let isKeyframe: Bool
    /// The Dolby Vision RPU NAL unit (HEVC type 62), including its two-byte NAL header, still escaped.
    /// nil when the packet has none in the source, even where the engine carries the previous RPU onto the frame.
    /// Always nil for a codec other than HEVC.
    public let doviRPU: Data?
    /// The HDR10+ ITU-T T.35 payload, starting at the country code (0xB5). nil when the packet has none, and
    /// always nil for AV1.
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
    /// Marks a packet's `opaque` as carrying `tagSourceRPU`'s buffer, so no other use of `opaque_ref` is read.
    nonisolated(unsafe) private static let sourceRPUTag = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
    /// Marks a packet the FEL fold read while no observer was installed. Its RPU may be converted by the time the
    /// pump sees it, so it is not reported at all rather than reported wrong.
    nonisolated(unsafe) private static let foldedUnreadTag = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

    /// What `takeSourceRPU` found on a packet.
    enum SourceRPU: Equatable {
        /// Never went through the fold's read: the packet is as read, extract from it.
        case untouched
        /// Went through the fold's read before an observer was installed: the RPU as read is lost.
        case foldedUnread
        /// Kept at read time, nil when the packet had none.
        case kept(Data?)
    }

    /// Keep the packet's RPU as read on the packet itself (`opaque_ref`), for a path that converts it before the
    /// producer's pump sees it (the FEL fold). The conversion swaps only the packet's data buffer, so the tag
    /// survives; `takeSourceRPU` reads and drops it.
    static func tagSourceRPU(_ packet: UnsafeMutablePointer<AVPacket>, codecID: AVCodecID, framing: VideoNALFraming) {
        let rpu = doviRPU(packet, codecID: codecID, framing: framing)
        let count = 1 + (rpu?.count ?? 0)
        guard let buffer = av_buffer_alloc(count), let bytes = buffer.pointee.data else {
            markFoldedUnread(packet)
            return
        }
        bytes[0] = rpu == nil ? 0 : 1
        rpu?.copyBytes(to: bytes + 1, count: count - 1)
        av_buffer_unref(&packet.pointee.opaque_ref)
        packet.pointee.opaque_ref = buffer
        packet.pointee.opaque = sourceRPUTag
    }

    /// The fold's read without an observer: costs one pointer write, so a host that installs the observer while
    /// the fold's lookahead still holds these packets gets no converted RPU reported as the source's.
    static func markFoldedUnread(_ packet: UnsafeMutablePointer<AVPacket>) {
        av_buffer_unref(&packet.pointee.opaque_ref)
        packet.pointee.opaque = foldedUnreadTag
    }

    /// What `tagSourceRPU` or `markFoldedUnread` left on the packet, removed from it.
    static func takeSourceRPU(_ packet: UnsafeMutablePointer<AVPacket>) -> SourceRPU {
        if packet.pointee.opaque == foldedUnreadTag {
            packet.pointee.opaque = nil
            return .foldedUnread
        }
        guard packet.pointee.opaque == sourceRPUTag, let buffer = packet.pointee.opaque_ref,
              let bytes = buffer.pointee.data, buffer.pointee.size >= 1 else { return .untouched }
        let rpu: Data? = bytes[0] == 1 ? Data(bytes: bytes + 1, count: Int(buffer.pointee.size) - 1) : nil
        av_buffer_unref(&packet.pointee.opaque_ref)
        packet.pointee.opaque = nil
        return .kept(rpu)
    }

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
