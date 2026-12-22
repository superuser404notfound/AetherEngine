import AetherLibavcodec
import AetherLibavformat
import CoreVideo
import CryptoKit
import Foundation
import IOSurface
import Testing
@testable import AetherEngine

@Suite("HEVC Dolby Vision on the software host")
struct HEVCDolbyVisionSoftwareHostTests {
    @Test("8.1 and Profile 7 get an 8.1 record, everything else none", .timeLimit(.minutes(3)))
    func recordPerProfile() throws {
        let single = try #require(HEVCDolbyVision(profile: 8, compatibilityID: 1, level: 6))
        #expect(!single.convertsProfile7)
        #expect(single.record.count == 24)
        #expect([UInt8](single.record.prefix(5)) == [0x01, 0x00, 0x10, 0x35, 0x10])
        #expect(single.record.dropFirst(5).allSatisfy { $0 == 0 })

        let dual = try #require(HEVCDolbyVision(profile: 7, compatibilityID: 6, level: 6))
        #expect(dual.convertsProfile7)
        #expect(dual.record == single.record)

        #expect(HEVCDolbyVision(profile: 5, compatibilityID: 0, level: 6) == nil)
        #expect(HEVCDolbyVision(profile: 8, compatibilityID: 2, level: 6) == nil)
        #expect(HEVCDolbyVision(profile: 8, compatibilityID: 4, level: 6) == nil)
    }

    /// `AETHER_DV_PULSE_DIR`: the clips of `Probes/DolbyVisionPulse/Scripts/build.sh`.
    static let clips = ProcessInfo.processInfo.environment["AETHER_DV_PULSE_DIR"]

    final class Seen: @unchecked Sendable {
        let lock = NSLock()
        var frames = 0, withRPU = 0, onSurface = 0
        var compatibility = Set<String>()
        var payloads: [String: Int] = [:]
        func take(_ buffer: CVPixelBuffer) {
            let rpu = CVBufferCopyAttachment(buffer, DoviDisplayMetadata.rpuDataKey as CFString, nil) as? Data
            let id = CVBufferCopyAttachment(buffer, DoviDisplayMetadata.compatibilityIDKey as CFString, nil)
            let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
            lock.lock(); defer { lock.unlock() }
            frames += 1
            if let rpu {
                withRPU += 1
                payloads[SHA256.hash(data: rpu).prefix(4).map { String(format: "%02x", $0) }.joined(), default: 0] += 1
            }
            if let id { compatibility.insert("\(id)") }
            if let surface, IOSurfaceCopyValue(surface, DoviDisplayMetadata.rpuDataKey as CFString) != nil { onSurface += 1 }
        }
    }

    private func decode(_ name: String, dolbyVision: Bool, packets: Int = 300) throws -> Seen {
        let url = URL(fileURLWithPath: try #require(Self.clips)).appendingPathComponent(name)
        let demuxer = Demuxer()
        try demuxer.open(url: url)
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        let decoder = HardwareVideoDecoder()
        decoder.wantsHEVCDolbyVision = dolbyVision
        let seen = Seen()
        try decoder.open(stream: stream) { buffer, _, _ in seen.take(buffer) }
        var sent = 0
        while sent < packets, let packet = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            if packet.pointee.stream_index == demuxer.videoStreamIndex {
                let size = packet.pointee.size
                decoder.decode(packet: packet)
                #expect(packet.pointee.size == size)
                sent += 1
            }
            av_packet_free(&owned)
        }
        decoder.close()
        print("[pulse] \(name) dv=\(dolbyVision): frames \(seen.frames), rpu \(seen.withRPU), surface \(seen.onSurface), "
              + "compat \(seen.compatibility), payloads \(seen.payloads)")
        return seen
    }

    @Test("every frame carries the RPU, only when asked",
          .enabled(if: clips != nil), .timeLimit(.minutes(3)), arguments: ["pulse_l2.mp4", "p7fel_l2.mp4"])
    func everyFrameCarriesTheRPU(_ name: String) throws {
        let with = try decode(name, dolbyVision: true)
        #expect(with.frames > 290)
        #expect(with.withRPU == with.frames)
        #expect(with.onSurface == with.frames)
        #expect(with.payloads.count >= 2)
        let without = try decode(name, dolbyVision: false)
        #expect(without.withRPU == 0)
        #expect(without.onSurface == 0)
    }
}
