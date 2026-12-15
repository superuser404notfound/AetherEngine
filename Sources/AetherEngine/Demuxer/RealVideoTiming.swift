/// RealMedia can stamp consecutive B pictures 1 ms apart just after the
/// reference picture they precede. Their first slice carries a 13-bit clock
/// in milliseconds. Use the reference to unwrap it on the container timeline.
/// See FFmpeg libavcodec/rv34_parser.c and libavcodec/rv40.c.
struct RealVideoTiming {
    private var reference: (time: Int64, clock: Int)?
    private var previousTime: Int64?

    mutating func presentationTime(_ time: Int64, packet: UnsafeRawBufferPointer) -> Int64 {
        // The first byte is the slice count minus one, followed by 8 bytes per slice.
        guard let count = packet.first else {
            self = Self()
            return time
        }
        let start = 1 + 8 * (Int(count) + 1)
        guard packet.count >= start + 4, packet[start] & 0x80 == 0,
              packet[start + 1] & 0xc0 == 0, time >= 0 else {
            self = Self()
            return time
        }
        let kind = packet[start] >> 5
        let clock = (Int(packet[start + 1] & 7) << 10)
            | (Int(packet[start + 2]) << 2) | Int(packet[start + 3] >> 6)
        guard kind == 3 else {
            previousTime = reference?.time
            reference = (time, clock)
            return time
        }
        // Keep a B picture already timed before its reference. Reject a reconstruction
        // that would cross the previous reference or precede the start of the file.
        guard let reference, time >= reference.time else { return time }
        let distance = Int64((reference.clock - clock) & 0x1fff)
        let candidate = reference.time - distance
        guard distance > 0, candidate > (previousTime ?? -1) else { return time }
        return candidate
    }
}
