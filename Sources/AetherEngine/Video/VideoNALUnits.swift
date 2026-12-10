import Foundation

/// Walks the NAL units of an H.264 / HEVC packet in either framing, so a pass that rewrites or reads single
/// units knows where each one starts and ends, its length prefix or start code included.
enum VideoNALUnits {
    /// `unit` spans the length prefix or start code too, `payload` the NAL unit itself (header first).
    /// The visitor returns false to stop. A malformed length ends the walk.
    static func forEach(_ bytes: UnsafeBufferPointer<UInt8>, framing: VideoNALFraming,
                        _ visit: (_ unit: Range<Int>, _ payload: Range<Int>) -> Bool) {
        switch framing {
        case .lengthPrefixed(let width):
            guard (1...4).contains(width) else { return }
            var offset = 0
            while bytes.count - offset >= width {
                var count = 0
                for index in offset..<(offset + width) { count = (count << 8) | Int(bytes[index]) }
                let start = offset + width
                guard count > 0, count <= bytes.count - start else { return }
                guard visit(offset..<(start + count), start..<(start + count)) else { return }
                offset = start + count
            }
        case .annexB:
            guard let base = bytes.baseAddress else { return }
            let ranges = AnnexB.nalRanges(UnsafeRawBufferPointer(start: base, count: bytes.count))
            for (i, payload) in ranges.enumerated() {
                // A unit runs from its start code (3 or 4 bytes) to the start code of the next one.
                var codeStart = payload.lowerBound - 3
                if codeStart > 0, bytes[codeStart - 1] == 0 { codeStart -= 1 }
                var end = i + 1 < ranges.count ? ranges[i + 1].lowerBound - 3 : bytes.count
                if i + 1 < ranges.count, end > payload.upperBound, bytes[end - 1] == 0 { end -= 1 }
                guard visit(max(0, codeStart)..<max(end, payload.upperBound), payload) else { return }
            }
        }
    }
}
