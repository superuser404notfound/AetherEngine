import CoreMedia
import Foundation
import Testing
@testable import AetherEngine

/// A live MPEG-TS joined shortly before the 33-bit wrap starts on negative times. The display layer drops
/// frames on a negative clock, so the renderers of such a session run on positive ones.
@Suite("Live join below the 33-bit wrap", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct LiveJoinBelowZeroTests {

    @Test("the session's clock starts below zero and the renderers' clock does not", arguments: [nil, 600.0] as [Double?])
    func renderersStartAboveZero(window: Double?) async throws {
        let engine = try AetherEngine()
        engine.volume = 0
        defer { engine.stop() }
        let delivered = ProbeTestBox(0)
        engine.softwareHostLoadedForTesting = { host in
            host.observeDeliveredAudioForTesting { delivered.update { $0 += 1 } }
        }
        let start = (Int64(1) << 33) - 20 * 90_000
        let data = Self.moved(try LongGOPTransportStreamFixture.data(), toStartAt: start)
        try await engine.load(
            source: .custom(ProbeRecordingReader(data: data), formatHint: "mpegts"),
            options: LoadOptions(isLive: true, dvrWindowSeconds: window, autoplay: false, preferredDecodePath: .software))
        let host = try #require(engine.softwareHost)
        engine.play()
        try await waitFor {
            (delivered.value >= 8 && host.layerFramesForTesting > 0 && host.audioOutputForTesting?.isCommandedToRun == true)
                || engine.errorInfo != nil
        }
        #expect(engine.errorInfo == nil)
        engine.pause()

        let output = try #require(host.audioOutputForTesting)
        let origin = try #require(output.timeline.origin)
        #expect(origin < 0)
        // The first stamp to arrive fixes the origin. When that is the first picture, the clock can still
        // start on the audio packet before it, 23 ms earlier.
        #expect(output.resumeTime.seconds - origin > RendererTimelinePolicy.headroomSeconds - 1)
        #expect(output.resumeTime.seconds < 0, "the source axis above the renderers stays as it was")
    }

    /// The stream with every PTS, DTS and PCR moved so that its first PES starts at `start`, modulo 2^33.
    private static func moved(_ data: Data, toStartAt start: Int64) -> Data {
        var bytes = [UInt8](data)
        let mask = (Int64(1) << 33) - 1
        var shift: Int64?
        func stamp(_ at: Int) -> Int64 {
            Int64(bytes[at] >> 1 & 7) << 30 | Int64(bytes[at + 1]) << 22 | Int64(bytes[at + 2] >> 1) << 15
                | Int64(bytes[at + 3]) << 7 | Int64(bytes[at + 4] >> 1)
        }
        func move(_ at: Int) {
            if shift == nil { shift = start - stamp(at) }
            let value = (stamp(at) + (shift ?? 0)) & mask
            bytes[at] = bytes[at] & 0xF1 | UInt8(value >> 30 & 7) << 1
            bytes[at + 1] = UInt8(value >> 22 & 0xFF)
            bytes[at + 2] = UInt8(value >> 15 & 0x7F) << 1 | 1
            bytes[at + 3] = UInt8(value >> 7 & 0xFF)
            bytes[at + 4] = UInt8(value & 0x7F) << 1 | 1
        }
        var clocks: [Int] = []
        for packet in stride(from: 0, to: bytes.count - 187, by: 188) {
            var payload = packet + 4
            if bytes[packet + 3] & 0x20 != 0 {
                if bytes[packet + 4] >= 7, bytes[packet + 5] & 0x10 != 0 { clocks.append(packet + 6) }
                payload += 1 + Int(bytes[packet + 4])
            }
            guard bytes[packet + 1] & 0x40 != 0, bytes[packet + 3] & 0x10 != 0, payload + 19 <= packet + 188,
                  bytes[payload] == 0, bytes[payload + 1] == 0, bytes[payload + 2] == 1 else { continue }
            let flags = bytes[payload + 7] >> 6
            if flags & 2 != 0 { move(payload + 9) }
            if flags == 3 { move(payload + 14) }
        }
        for at in clocks {
            let base = Int64(bytes[at]) << 25 | Int64(bytes[at + 1]) << 17 | Int64(bytes[at + 2]) << 9
                | Int64(bytes[at + 3]) << 1 | Int64(bytes[at + 4] >> 7)
            let value = (base + (shift ?? 0)) & mask
            bytes[at] = UInt8(value >> 25 & 0xFF)
            bytes[at + 1] = UInt8(value >> 17 & 0xFF)
            bytes[at + 2] = UInt8(value >> 9 & 0xFF)
            bytes[at + 3] = UInt8(value >> 1 & 0xFF)
            bytes[at + 4] = bytes[at + 4] & 0x7F | UInt8(value & 1) << 7
        }
        return Data(bytes)
    }
}
