import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Holds one reference to an `AVBufferRef` and drops it when the last `Data` or packet using it
/// goes. A ref-counted FFmpeg buffer is never written while another reference exists, so the bytes
/// stay what they were when the reference was taken.
final class PacketPayloadOwner: PacketPayloadBacking, @unchecked Sendable {
    let buffer: UnsafeMutablePointer<AVBufferRef>
    /// The buffer carries `AV_INPUT_BUFFER_PADDING_SIZE` zero bytes after the payload, which a
    /// decoder may read past the end. Only buffers this file allocated make that promise.
    let isDecoderPadded: Bool

    init?(referencing source: UnsafeMutablePointer<AVBufferRef>, isDecoderPadded: Bool) {
        guard let buffer = av_buffer_ref(source) else { return nil }
        self.buffer = buffer
        self.isDecoderPadded = isDecoderPadded
    }

    private init(adopting buffer: UnsafeMutablePointer<AVBufferRef>) {
        self.buffer = buffer
        self.isDecoderPadded = true
    }

    /// A new buffer of `count` bytes plus zeroed decoder padding, the layout `av_new_packet` makes.
    static func decoderBuffer(count: Int) -> PacketPayloadOwner? {
        let padding = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard count >= 0, count <= Int(Int32.max) - padding,
              let buffer = av_buffer_alloc(count + padding), let data = buffer.pointee.data else { return nil }
        memset(data + count, 0, padding)
        return PacketPayloadOwner(adopting: buffer)
    }

    var data: UnsafeMutablePointer<UInt8>? { buffer.pointee.data }

    /// `bytes` viewed in place. The deallocator keeps this owner alive for as long as any copy of
    /// that `Data` exists, so the view never outlives the buffer.
    func view(_ start: UnsafeMutablePointer<UInt8>, count: Int) -> Data {
        Data(bytesNoCopy: UnsafeMutableRawPointer(start), count: count, deallocator: .custom { _, _ in withExtendedLifetime(self) {} })
    }

    deinit {
        var buffer: UnsafeMutablePointer<AVBufferRef>? = buffer
        av_buffer_unref(&buffer)
    }
}

extension SoftwareStoredPacket {
    enum PacketError: Error { case invalidPacket, allocationFailed }

    /// The payload is not copied when the packet is ref-counted: the envelope holds a reference to
    /// the demuxer's buffer until the store has copied it into its record.
    init(copying packet: UnsafeMutablePointer<AVPacket>) throws {
        let p = packet.pointee
        guard p.size >= 0, p.side_data_elems >= 0,
              p.size == 0 || p.data != nil,
              p.side_data_elems == 0 || p.side_data != nil else { throw PacketError.invalidPacket }
        var sides: [SideData] = []
        for index in 0..<Int(p.side_data_elems) {
            let side = p.side_data[index]
            guard side.size == 0 || side.data != nil else { throw PacketError.invalidPacket }
            sides.append(SideData(type: side.type.rawValue,
                                  bytes: side.size == 0 ? Data() : Data(bytes: side.data, count: side.size)))
        }
        var bytes = Data()
        var owner: PacketPayloadOwner?
        if p.size > 0, let data = p.data {
            if let buf = p.buf, let base = buf.pointee.data,
               data >= base, Int(p.size) <= buf.pointee.size - (data - base),
               let held = PacketPayloadOwner(referencing: buf, isDecoderPadded: false) {
                owner = held
                bytes = held.view(data, count: Int(p.size))
            } else {
                bytes = Data(bytes: data, count: Int(p.size))
            }
        }
        self.init(pts: p.pts, dts: p.dts, duration: p.duration, position: p.pos,
                  streamIndex: p.stream_index, flags: p.flags,
                  timeBaseNumerator: p.time_base.num, timeBaseDenominator: p.time_base.den,
                  bytes: bytes, sideData: sides, payloadOwner: owner)
    }

    /// Reads a record in place (the memory store hands its chunk) and copies the payload once, into
    /// a padded FFmpeg buffer that `makeAVPacket` then references instead of copying again.
    static func decodeForDecoder(_ record: UnsafeRawBufferPointer) throws -> Self {
        let layout = try Layout(record)
        var sides: [SideData] = []
        sides.reserveCapacity(layout.sideData.count)
        for side in layout.sideData {
            sides.append(SideData(type: side.type, bytes: Data(UnsafeRawBufferPointer(rebasing: record[side.range]))))
        }
        let count = layout.payload.count
        guard count > 0 else { return layout.packet(payload: Data(), sideData: sides) }
        guard let owner = PacketPayloadOwner.decoderBuffer(count: count), let data = owner.data,
              let source = record.baseAddress else { throw PacketError.allocationFailed }
        data.update(from: source.advanced(by: layout.payload.lowerBound).assumingMemoryBound(to: UInt8.self),
                    count: count)
        var packet = layout.packet(payload: owner.view(data, count: count), sideData: sides)
        packet.payloadOwner = owner
        return packet
    }

    /// Ownership transfers to the existing demux-loop caller, which uses av_packet_free_safe.
    func makeAVPacket() throws -> UnsafeMutablePointer<AVPacket> {
        guard bytes.count <= Int(Int32.max), let packet = trackedPacketAlloc() else {
            throw PacketError.allocationFailed
        }
        do {
            if let owner = payloadOwner as? PacketPayloadOwner, owner.isDecoderPadded, let data = owner.data, !bytes.isEmpty,
               bytes.withUnsafeBytes({ $0.baseAddress == UnsafeRawPointer(data) }) {
                // The payload already sits in a padded FFmpeg buffer: share it.
                guard let ref = av_buffer_ref(owner.buffer) else { throw PacketError.allocationFailed }
                packet.pointee.buf = ref
                packet.pointee.data = data
                packet.pointee.size = Int32(bytes.count)
            } else {
                guard av_new_packet(packet, Int32(bytes.count)) >= 0 else { throw PacketError.allocationFailed }
                if !bytes.isEmpty { bytes.copyBytes(to: packet.pointee.data, count: bytes.count) }
            }
            packet.pointee.pts = pts
            packet.pointee.dts = dts
            packet.pointee.duration = duration
            packet.pointee.pos = position
            packet.pointee.stream_index = streamIndex
            packet.pointee.flags = flags
            packet.pointee.time_base = AVRational(num: timeBaseNumerator, den: timeBaseDenominator)
            for side in sideData {
                guard let target = av_packet_new_side_data(
                    packet, AVPacketSideDataType(rawValue: side.type), side.bytes.count) else {
                    throw PacketError.allocationFailed
                }
                side.bytes.copyBytes(to: target, count: side.bytes.count)
            }
            if let cacheTimingEpoch {
                SoftwarePacketCacheIdentity.attach(epoch: cacheTimingEpoch, position: position, to: packet)
            }
            return packet
        } catch {
            av_packet_unref(packet)
            av_packet_free_safe(packet)
            throw error
        }
    }
}

/// The (source epoch, packet position) a stored video packet carries through the decoder for
/// `SoftwarePacketCacheTiming`. Ref-counted private observation metadata, never serialized and never
/// used to schedule frames. Kept apart from the timing class so this file still compiles on its own
/// (`Scripts/test-software-stored-packet.sh`).
enum SoftwarePacketCacheIdentity {
    static func attach(epoch: UInt64, position: Int64, to packet: UnsafeMutablePointer<AVPacket>) {
        guard packet.pointee.opaque_ref == nil, let buffer = av_buffer_alloc(24),
              let data = buffer.pointee.data else { return }
        var values = [UInt64(0x434143484554494d), epoch, UInt64(bitPattern: position)]
        values.withUnsafeMutableBytes { data.update(from: $0.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 24) }
        packet.pointee.opaque_ref = buffer
    }

    static func identity(_ frame: UnsafeMutablePointer<AVFrame>) -> (UInt64, Int64)? {
        guard let buffer = frame.pointee.opaque_ref, buffer.pointee.size == 24,
              let data = buffer.pointee.data else { return nil }
        let raw = UnsafeRawPointer(data)
        guard raw.loadUnaligned(as: UInt64.self) == 0x434143484554494d else { return nil }
        return (raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self),
                Int64(bitPattern: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self)))
    }
}
