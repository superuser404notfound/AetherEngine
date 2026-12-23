import Foundation
import AetherLibavformat

/// A forward-only source that delivers a fragmented MP4 stream one segment at a time: no read returns
/// bytes of two segments, and the source says when the bytes delivered so far end on a segment.
/// `HLSLiveIngestReader` is one for an `EXT-X-MAP` playlist; a host's own reader, such as one for an
/// endless fMP4 stream over a WebSocket, conforms the same way.
///
/// Conformance is the opt-in that tells FFmpeg the source cannot seek. The `mp4` demuxer treats a
/// source it thinks is seekable as a file: it skips every `mdat` to read the next `moof` and so
/// reads a live stream to its end before the first packet. `Demuxer.open(reader:)` honors it in two
/// parts, each with its own condition. `AVIOContext.seekable` is cleared only when `formatHint` is
/// exactly `"mp4"` and the reader has refused the open-time seekability probe; a `nil` or `"mov"`
/// hint leaves the source seekable to FFmpeg and still hits that read-ahead. The live index trim is
/// keyed to the detected container instead: a reader that refused the probe gets it over a fragmented
/// MP4 container even under a `nil` or `"mov"` hint. A conforming reader that seeks, such as a DVR
/// spool or one class used for both VOD and live, keeps its real byte axis and gets neither.
///
/// `deliveredUpToSegmentBoundary` reports that the bytes delivered so far end exactly where a segment
/// ends: the next byte the reader returns must start a new segment, a `moof`, or an `styp`/`sidx`
/// that precedes one. A boundary reported inside a `moof`+`mdat` pair resets the demuxer mid-fragment
/// and corrupts the stream, so return false when you are not sure the read landed on a segment end.
/// A false negative only defers the trim to a later boundary; it costs an index entry, never
/// correctness.
///
/// The value describes the last completed `read` and stays the same until the next one, even if more
/// data arrives in the meantime. It is read on the engine's demux thread during packet reads, so a
/// reader that appends from another thread is responsible for making it safe to read there.
public protocol FragmentedSegmentBoundarySource: AnyObject {
    /// True when the last read ended exactly at the end of a segment.
    var deliveredUpToSegmentBoundary: Bool { get }
}

/// Keeps the `mp4` demuxer's index bounded on an endless fMP4 stream.
///
/// FFmpeg's `mp4` demuxer adds an index entry for every sample of every fragment it reads and frees
/// none of them on a forward-only source: about 61 bytes per packet, so a 50 fps channel with AAC grows
/// by about 21 MB an hour. MPEG-TS keeps no such index. Measured in docs/measurements.md (live fMP4
/// demux index growth).
///
/// The demuxer drops all of it by itself when its byte position reads 0 at a packet read
/// (`mov_read_packet`, the reset FFmpeg's own HLS demuxer uses after a seek) and then reads the next
/// fragment from where it stands. So at a segment boundary, with the AVIO buffer fully consumed, the
/// position is set to 0. The `moov` state (tracks, sample descriptions, `trex` defaults) is kept, and
/// the next fragment's samples are placed by their own `tfdt`, so the packets read do not change.
enum FragmentedLiveIndexTrim {
    /// Whether the read position is at a segment boundary the index can be dropped at. Every byte
    /// handed to the AVIO buffer must be consumed (`bufferedBytes == 0`), the last one must end a
    /// segment, and the position must not already be 0 (a reset that the demuxer has not read past).
    /// The source is asked last and only then: it takes the FIFO's lock, and this runs before every
    /// packet read while bytes are almost always still buffered.
    static func isAtTrimPoint(bufferedBytes: Int, position: Int64,
                              deliveredUpToSegmentBoundary: @autoclosure () -> Bool) -> Bool {
        bufferedBytes == 0 && position > 0 && deliveredUpToSegmentBoundary()
    }

    /// Applies the trim to the AVIO context when it is at a trim point. Returns whether it did.
    static func trimIfAtSegmentBoundary(_ pb: UnsafeMutablePointer<AVIOContext>,
                                        source: FragmentedSegmentBoundarySource) -> Bool {
        let buffered = pb.pointee.buf_ptr.map { pointer in
            pb.pointee.buf_end.map { $0 - pointer } ?? 0
        } ?? 0
        guard isAtTrimPoint(bufferedBytes: buffered, position: pb.pointee.pos,
                            deliveredUpToSegmentBoundary: source.deliveredUpToSegmentBoundary) else {
            return false
        }
        pb.pointee.buf_ptr = pb.pointee.buffer
        pb.pointee.buf_end = pb.pointee.buffer
        pb.pointee.pos = 0
        pb.pointee.eof_reached = 0
        return true
    }
}
