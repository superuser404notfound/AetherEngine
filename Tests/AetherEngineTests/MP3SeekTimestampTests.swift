import Foundation
import Testing
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// AE#1299: a second flush after the seek used to put every packet behind the audio clock.
@Suite(.offCooperativePool, .timeLimit(.minutes(3)))
struct MP3SeekTimestampTests {
    @Test("AE#1299: MP3 seeks keep the first packet on the source timeline", arguments: [false, true])
    func sourceTimeAfterSeek(variableBitrate: Bool) throws {
        // MPEG-2.5 Layer III, 8 kHz mono. Each silent frame spans 576 samples (72 ms).
        // Alternate 8 and 16 kb/s for the VBR case. Neither stream has a seek table.
        var data = Data()
        for index in 0..<500 {
            let doubleRate = variableBitrate && index.isMultiple(of: 2)
            data.append(contentsOf: [0xff, 0xe3, doubleRate ? 0x28 : 0x18, 0xc4])
            data.append(Data(count: (doubleRate ? 144 : 72) - 4))
        }
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "mp3")
        defer { demuxer.close() }
        let timeBase = try #require(demuxer.stream(at: 0)?.pointee.time_base)
        for target in [18.0, 27.0, 9.0] {
            try #require(demuxer.seekBounded(to: target, timeout: 5))
            var packet = try demuxer.readPacket()
            defer { trackedPacketFree(&packet) }
            let pts = try #require(packet?.pointee.pts)
            let seconds = Double(pts) * Double(timeBase.num) / Double(timeBase.den)
            #expect(abs(seconds - target) <= 0.072)
        }
    }
}
