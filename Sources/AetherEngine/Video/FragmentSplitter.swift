import Foundation

/// Streaming ISOBMFF box parser that splits mp4 muxer output into header (ftyp+moov, fired once via `onHeaderComplete`) and fragment (moof+mdat, streamed via `onFragmentBytes`) portions. Handles largesize (size==1) and discards mfra/unknown boxes.
final class FragmentSplitter {

    /// Fires once when moov closes; carries the complete ftyp+moov bytes (init.mp4 content).
    let onHeaderComplete: (Data) -> Void

    /// Called for every fragment-box byte (moof, mdat, styp, sidx), including box headers.
    let onFragmentBytes: (UnsafePointer<UInt8>, Int) -> Void

    /// Packed big-endian FourCC codes (avoids per-box ASCII String and [UInt8] allocations).
    private static let fourCCFtyp: UInt32 = 0x6674_7970 // "ftyp"
    private static let fourCCMoov: UInt32 = 0x6d6f_6f76 // "moov"
    private static let fourCCMoof: UInt32 = 0x6d6f_6f66 // "moof"
    private static let fourCCMdat: UInt32 = 0x6d64_6174 // "mdat"
    private static let fourCCStyp: UInt32 = 0x7374_7970 // "styp"
    private static let fourCCSidx: UInt32 = 0x7369_6478 // "sidx"

    private enum Phase {
        case awaitingBoxHeader
        case awaitingLargeSize(boxType: UInt32)
        case insideHeaderBox(boxType: UInt32, bytesRemaining: Int)
        case insideFragmentBox(bytesRemaining: Int)
        case insideDiscardBox(bytesRemaining: Int)
    }
    private var phase: Phase = .awaitingBoxHeader

    /// Accumulates an 8- or 16-byte box header only when split across feed() calls.
    private var pendingHeaderBytes: [UInt8] = []
    private var headerBuffer = Data()

    init(onHeaderComplete: @escaping (Data) -> Void,
         onFragmentBytes: @escaping (UnsafePointer<UInt8>, Int) -> Void) {
        self.onHeaderComplete = onHeaderComplete
        self.onFragmentBytes = onFragmentBytes
        self.pendingHeaderBytes.reserveCapacity(16)
    }

    /// Feed `count` bytes of muxer output; boxes may span multiple calls.
    func feed(_ bytes: UnsafePointer<UInt8>, count: Int) {
        var offset = 0
        while offset < count {
            switch phase {
            case .awaitingBoxHeader:
                offset = consumeBoxHeader(bytes, offset: offset, count: count)

            case .awaitingLargeSize(let boxType):
                offset = consumeLargeSize(bytes, offset: offset, count: count, boxType: boxType)

            case .insideHeaderBox(let boxType, let remaining):
                let take = min(remaining, count - offset)
                headerBuffer.append(bytes.advanced(by: offset), count: take)
                let newRemaining = remaining == Int.max ? Int.max : remaining - take
                offset += take
                if newRemaining == 0 {
                    if boxType == Self.fourCCMoov {
                        onHeaderComplete(headerBuffer)
                        headerBuffer = Data()
                    }
                    phase = .awaitingBoxHeader
                } else {
                    phase = .insideHeaderBox(boxType: boxType, bytesRemaining: newRemaining)
                }

            case .insideFragmentBox(let remaining):
                let take = min(remaining, count - offset)
                onFragmentBytes(bytes.advanced(by: offset), take)
                let newRemaining = remaining == Int.max ? Int.max : remaining - take
                offset += take
                if newRemaining == 0 {
                    phase = .awaitingBoxHeader
                } else {
                    phase = .insideFragmentBox(bytesRemaining: newRemaining)
                }

            case .insideDiscardBox(let remaining):
                let take = min(remaining, count - offset)
                offset += take
                let newRemaining = remaining == Int.max ? Int.max : remaining - take
                if newRemaining == 0 {
                    phase = .awaitingBoxHeader
                } else {
                    phase = .insideDiscardBox(bytesRemaining: newRemaining)
                }
            }
        }
    }

    // MARK: - Box header parsing

    @inline(__always)
    private static func readUInt32BE(_ ptr: UnsafePointer<UInt8>) -> UInt32 {
        (UInt32(ptr[0]) << 24)
            | (UInt32(ptr[1]) << 16)
            | (UInt32(ptr[2]) << 8)
            | UInt32(ptr[3])
    }

    @inline(__always)
    private static func readUInt64BE(_ ptr: UnsafePointer<UInt8>) -> UInt64 {
        (UInt64(readUInt32BE(ptr)) << 32) | UInt64(readUInt32BE(ptr.advanced(by: 4)))
    }

    private func consumeBoxHeader(_ bytes: UnsafePointer<UInt8>, offset: Int, count: Int) -> Int {
        // Fast path: full header sits contiguously inside `bytes`. Coalesce the header with any
        // immediately following payload bytes in the same AVIO callback buffer so downstream only
        // sees one write per box instead of an 8-byte header write followed by a payload write.
        if pendingHeaderBytes.isEmpty, count - offset >= 8 {
            let headerPtr = bytes.advanced(by: offset)
            let size = Self.readUInt32BE(headerPtr)
            let boxType = Self.readUInt32BE(headerPtr.advanced(by: 4))

            if size == 1 {
                if count - offset >= 16 {
                    let largesize = Self.readUInt64BE(headerPtr.advanced(by: 8))
                    let bodySize = max(0, Int(clamping: largesize) - 16)
                    return startContiguousBox(
                        type: boxType,
                        bytes: bytes,
                        headerOffset: offset,
                        headerLength: 16,
                        bodySize: bodySize,
                        count: count
                    )
                }
                let available = count - offset
                for i in 0..<available {
                    pendingHeaderBytes.append(bytes[offset + i])
                }
                phase = .awaitingLargeSize(boxType: boxType)
                return count
            }

            let bodySize = (size == 0) ? Int.max : max(0, Int(size) - 8)
            return startContiguousBox(
                type: boxType,
                bytes: bytes,
                headerOffset: offset,
                headerLength: 8,
                bodySize: bodySize,
                count: count
            )
        }

        // Slow path: box header is split across feed() calls.
        var offset = offset
        let needed = 8 - pendingHeaderBytes.count
        let available = count - offset
        let take = min(needed, available)
        for i in 0..<take {
            pendingHeaderBytes.append(bytes[offset + i])
        }
        offset += take
        guard pendingHeaderBytes.count == 8 else { return offset }

        let (size, boxType): (UInt32, UInt32) = pendingHeaderBytes.withUnsafeBufferPointer { buf in
            let base = buf.baseAddress!
            return (Self.readUInt32BE(base), Self.readUInt32BE(base.advanced(by: 4)))
        }

        if size == 1 {
            // 64-bit largesize follows in the next 8 bytes.
            phase = .awaitingLargeSize(boxType: boxType)
            return offset
        }
        let bodySize = (size == 0) ? Int.max : max(0, Int(size) - 8)
        startSplitBox(type: boxType, bodySize: bodySize)
        return offset
    }

    private func consumeLargeSize(_ bytes: UnsafePointer<UInt8>, offset: Int, count: Int, boxType: UInt32) -> Int {
        var offset = offset
        let needed = 16 - pendingHeaderBytes.count  // pendingHeaderBytes already holds the 8-byte initial header
        let available = count - offset
        let take = min(needed, available)
        for i in 0..<take {
            pendingHeaderBytes.append(bytes[offset + i])
        }
        offset += take
        guard pendingHeaderBytes.count == 16 else { return offset }

        let largesize: UInt64 = pendingHeaderBytes.withUnsafeBufferPointer { buf in
            Self.readUInt64BE(buf.baseAddress!.advanced(by: 8))
        }
        let bodySize = max(0, Int(clamping: largesize) - 16)  // Int(clamping:) guards against corrupt >Int.max sizes
        startSplitBox(type: boxType, bodySize: bodySize)
        return offset
    }

    private func startContiguousBox(
        type: UInt32,
        bytes: UnsafePointer<UInt8>,
        headerOffset: Int,
        headerLength: Int,
        bodySize: Int,
        count: Int
    ) -> Int {
        let payloadStart = headerOffset + headerLength
        let payloadTake = min(bodySize, count - payloadStart)
        let totalTake = headerLength + payloadTake
        let remaining = (bodySize == Int.max) ? Int.max : (bodySize - payloadTake)

        switch type {
        case Self.fourCCFtyp, Self.fourCCMoov:
            headerBuffer.append(bytes.advanced(by: headerOffset), count: totalTake)
            if remaining == 0 {
                if type == Self.fourCCMoov {
                    onHeaderComplete(headerBuffer)
                    headerBuffer = Data()
                }
                phase = .awaitingBoxHeader
            } else {
                phase = .insideHeaderBox(boxType: type, bytesRemaining: remaining)
            }

        case Self.fourCCMoof, Self.fourCCMdat, Self.fourCCStyp, Self.fourCCSidx:
            onFragmentBytes(bytes.advanced(by: headerOffset), totalTake)
            phase = remaining == 0 ? .awaitingBoxHeader : .insideFragmentBox(bytesRemaining: remaining)

        default:
            // mfra, free, skip, udta, unknown: discard.
            phase = remaining == 0 ? .awaitingBoxHeader : .insideDiscardBox(bytesRemaining: remaining)
        }
        return headerOffset + totalTake
    }

    private func startSplitBox(type: UInt32, bodySize: Int) {
        switch type {
        case Self.fourCCFtyp, Self.fourCCMoov:
            pendingHeaderBytes.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                headerBuffer.append(base, count: buf.count)
            }
            pendingHeaderBytes.removeAll(keepingCapacity: true)
            if bodySize == 0 {
                if type == Self.fourCCMoov {
                    onHeaderComplete(headerBuffer)
                    headerBuffer = Data()
                }
                phase = .awaitingBoxHeader
            } else {
                phase = .insideHeaderBox(boxType: type, bytesRemaining: bodySize)
            }

        case Self.fourCCMoof, Self.fourCCMdat, Self.fourCCStyp, Self.fourCCSidx:
            pendingHeaderBytes.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                onFragmentBytes(base, buf.count)
            }
            pendingHeaderBytes.removeAll(keepingCapacity: true)
            phase = bodySize == 0 ? .awaitingBoxHeader : .insideFragmentBox(bytesRemaining: bodySize)

        default:
            // mfra, free, skip, udta, unknown: discard.
            pendingHeaderBytes.removeAll(keepingCapacity: true)
            phase = bodySize == 0 ? .awaitingBoxHeader : .insideDiscardBox(bytesRemaining: bodySize)
        }
    }
}
