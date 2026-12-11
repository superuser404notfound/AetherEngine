import Foundation

/// Foundation-only seam for an FFmpeg-owned payload buffer, keeping standalone cache tests free of FFmpeg.
protocol PacketPayloadBacking: AnyObject, Sendable {}

/// Lossless packet envelope for the software VOD read-ahead store. No decoded pixels or
/// source URL is retained. In particular DTS, duration and side data must survive a cache hit.
struct SoftwareStoredPacket: Sendable, Equatable {
    struct SideData: Sendable, Equatable {
        let type: UInt32
        let bytes: Data
    }
    // Consumer-only identity for decoder observations. Never encoded into the session spool.
    var cacheTimingEpoch: UInt64? = nil
    let pts: Int64
    let dts: Int64
    let duration: Int64
    let position: Int64
    let streamIndex: Int32
    let flags: Int32
    let timeBaseNumerator: Int32
    let timeBaseDenominator: Int32
    let bytes: Data
    let sideData: [SideData]
    /// The FFmpeg buffer `bytes` lives in, when it lives in one: a demuxer packet's buffer on the way
    /// into the store, a padded decoder buffer on the way out. Storage, not value: equality and the
    /// encoded record ignore it.
    var payloadOwner: (any PacketPayloadBacking)? = nil

    enum EnvelopeError: Error {
        case unknownVersion(UInt8)
        case truncated
        case trailingBytes(Int)
    }

    // AE#592: a fixed little-endian header followed by the raw bytes. The binary property list
    // this replaced uniqued every object through a Set, hashing the whole payload of every packet,
    // and that was the largest single cost of the software route's producer. The spool lives only
    // for its session, so the layout carries a version byte and no compatibility promise.
    //
    //   u8 version | i64 pts, dts, duration, position | i32 streamIndex, flags, tbNum, tbDen
    //   | u32 sideDataCount | u64 payloadCount | payload | per side data: u32 type, u64 count, bytes
    static let version: UInt8 = 1
    static let headerBytes = 1 + 4 * 8 + 4 * 4 + 4 + 8
    static let sideDataHeaderBytes = 4 + 8

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.cacheTimingEpoch == rhs.cacheTimingEpoch && lhs.pts == rhs.pts && lhs.dts == rhs.dts
            && lhs.duration == rhs.duration && lhs.position == rhs.position
            && lhs.streamIndex == rhs.streamIndex && lhs.flags == rhs.flags
            && lhs.timeBaseNumerator == rhs.timeBaseNumerator
            && lhs.timeBaseDenominator == rhs.timeBaseDenominator
            && lhs.bytes == rhs.bytes && lhs.sideData == rhs.sideData
    }

    /// The record's size in the store, header and side data included.
    var encodedByteCount: Int {
        sideData.reduce(Self.headerBytes + bytes.count) { $0 + Self.sideDataHeaderBytes + $1.bytes.count }
    }

    func encoded() throws -> Data {
        var out = Data(count: encodedByteCount)
        out.withUnsafeMutableBytes { encode(into: $0.baseAddress!) }
        return out
    }

    /// Writes the record straight into `destination`, which holds `encodedByteCount` bytes. The
    /// memory store writes into its own chunk with this, so a packet is copied once on its way in.
    func encode(into destination: UnsafeMutableRawPointer) {
        var offset = 0
        func put<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { raw in
                destination.advanced(by: offset).copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
            offset += MemoryLayout<T>.size
        }
        func put(_ data: Data) {
            data.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    destination.advanced(by: offset).copyMemory(from: src, byteCount: raw.count)
                }
            }
            offset += data.count
        }
        put(Self.version)
        put(pts); put(dts); put(duration); put(position)
        put(streamIndex); put(flags); put(timeBaseNumerator); put(timeBaseDenominator)
        put(UInt32(sideData.count))
        put(UInt64(bytes.count))
        put(bytes)
        for entry in sideData {
            put(entry.type)
            put(UInt64(entry.bytes.count))
            put(entry.bytes)
        }
    }

    /// Where each part of a record lies, as offsets into it. Reading the layout copies nothing, so
    /// each caller decides how the payload is held: a slice of its `Data`, or a decoder buffer.
    struct Layout {
        var pts: Int64 = 0
        var dts: Int64 = 0
        var duration: Int64 = 0
        var position: Int64 = 0
        var streamIndex: Int32 = 0
        var flags: Int32 = 0
        var timeBaseNumerator: Int32 = 0
        var timeBaseDenominator: Int32 = 0
        var payload: Range<Int> = 0..<0
        var sideData: [(type: UInt32, range: Range<Int>)] = []

        init(_ record: UnsafeRawBufferPointer) throws {
            var reader = Reader(record)
            let version: UInt8 = try reader.read()
            guard version == SoftwareStoredPacket.version else { throw EnvelopeError.unknownVersion(version) }
            pts = try reader.read()
            dts = try reader.read()
            duration = try reader.read()
            position = try reader.read()
            streamIndex = try reader.read()
            flags = try reader.read()
            timeBaseNumerator = try reader.read()
            timeBaseDenominator = try reader.read()
            let sideDataCount: UInt32 = try reader.read()
            payload = try reader.range(count: try reader.read() as UInt64)
            sideData.reserveCapacity(Int(min(sideDataCount, 64)))
            for _ in 0..<sideDataCount {
                let type: UInt32 = try reader.read()
                sideData.append((type, try reader.range(count: try reader.read() as UInt64)))
            }
            guard reader.remaining == 0 else { throw EnvelopeError.trailingBytes(reader.remaining) }
        }

        func packet(payload bytes: Data, sideData sides: [SideData]) -> SoftwareStoredPacket {
            SoftwareStoredPacket(
                pts: pts, dts: dts, duration: duration, position: position,
                streamIndex: streamIndex, flags: flags,
                timeBaseNumerator: timeBaseNumerator, timeBaseDenominator: timeBaseDenominator,
                bytes: bytes, sideData: sides)
        }

        /// The side data as copies, for a record whose memory goes back to the store after the read.
        func copiedSideData(of record: UnsafeRawBufferPointer) -> [SideData] {
            sideData.map {
                SideData(type: $0.type,
                         bytes: $0.range.isEmpty ? Data() : Data(UnsafeRawBufferPointer(rebasing: record[$0.range])))
            }
        }
    }

    static func decode(_ record: UnsafeRawBufferPointer) throws -> Self {
        let layout = try Layout(record)
        func copy(_ range: Range<Int>) -> Data {
            range.isEmpty ? Data() : Data(UnsafeRawBufferPointer(rebasing: record[range]))
        }
        return layout.packet(payload: copy(layout.payload), sideData: layout.copiedSideData(of: record))
    }

    static func decode(_ data: Data) throws -> Self {
        let layout = try data.withUnsafeBytes { try Layout($0) }
        // Audit PERF-109: views of the record, not copies; the caller copies once into its AVPacket.
        func slice(_ range: Range<Int>) -> Data {
            data[(data.startIndex + range.lowerBound)..<(data.startIndex + range.upperBound)]
        }
        return layout.packet(payload: slice(layout.payload),
                             sideData: layout.sideData.map { SideData(type: $0.type, bytes: slice($0.range)) })
    }

    private struct Reader {
        let record: UnsafeRawBufferPointer
        var offset = 0

        init(_ record: UnsafeRawBufferPointer) { self.record = record }

        var remaining: Int { record.count - offset }

        mutating func read<T: FixedWidthInteger>() throws -> T {
            let size = MemoryLayout<T>.size
            guard remaining >= size else { throw EnvelopeError.truncated }
            let value = record.loadUnaligned(fromByteOffset: offset, as: T.self)
            offset += size
            return T(littleEndian: value)
        }

        mutating func range(count: UInt64) throws -> Range<Int> {
            guard count <= UInt64(remaining) else { throw EnvelopeError.truncated }
            let range = offset..<(offset + Int(count))
            offset = range.upperBound
            return range
        }
    }
}
