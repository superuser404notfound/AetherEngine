import AetherLibavcodec
import AetherLibavformat
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import IOSurface
import Testing
@testable import AetherEngine

@Suite("HEVC Dolby Vision on the software host")
struct HEVCDolbyVisionSoftwareHostTests {
    @Test("the record each profile gets", .timeLimit(.minutes(3)))
    func recordPerProfile() throws {
        func head(_ profile: Int, _ compatibility: Int) throws -> [UInt8] {
            let dv = try #require(HEVCDolbyVision(profile: profile, compatibilityID: compatibility, level: 6))
            #expect(dv.record.count == 24)
            #expect(dv.record.dropFirst(5).allSatisfy { $0 == 0 })
            return [UInt8](dv.record.prefix(5))
        }
        // As Dolby's own files carry them.
        #expect(try head(8, 1) == [0x01, 0x00, 0x10, 0x35, 0x10])
        #expect(try head(8, 4) == [0x01, 0x00, 0x10, 0x35, 0x40])
        #expect(try head(5, 0) == [0x01, 0x00, 0x0A, 0x35, 0x00])
        #expect(try head(7, 6) == head(8, 1))
        #expect(HEVCDolbyVision(profile: 7, compatibilityID: 6, level: 6)?.convertsProfile7 == true)
        #expect(HEVCDolbyVision(profile: 5, compatibilityID: 0, level: 6)?.atomName == "dvcC")
        #expect(HEVCDolbyVision(profile: 5, compatibilityID: 0, level: 6)?.codecType == kCMVideoCodecType_DolbyVisionHEVC)
        #expect(HEVCDolbyVision(profile: 8, compatibilityID: 2, level: 6) == nil)
        #expect(HEVCDolbyVision(profile: 20, compatibilityID: 0, level: 6) == nil)
    }

    /// `AETHER_DV_PULSE_DIR`: the clips of `Probes/DolbyVisionPulse/Scripts/build.sh`, and any
    /// 8.4 and Profile 5 file as `p84.mp4` and `p5.mp4`, AV1 10.4 and 10.0 as `av1_104.mp4` and `av1_100.mp4`.
    static let clips = ProcessInfo.processInfo.environment["AETHER_DV_PULSE_DIR"]

    final class Seen: @unchecked Sendable {
        let lock = NSLock()
        var types = Set<OSType>(), primaries = Set<String>()
        var frames = 0, withRPU = 0, onSurface = 0
        var compatibility = Set<String>()
        var payloads: [String: Int] = [:]
        func take(_ buffer: CVPixelBuffer) {
            let rpu = CVBufferCopyAttachment(buffer, DoviDisplayMetadata.rpuDataKey as CFString, nil) as? Data
            let id = CVBufferCopyAttachment(buffer, DoviDisplayMetadata.compatibilityIDKey as CFString, nil)
            let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
            lock.lock(); defer { lock.unlock() }
            frames += 1
            types.insert(CVPixelBufferGetPixelFormatType(buffer))
            if let p = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) { primaries.insert("\(p)") }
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
              + "compat \(seen.compatibility), payloads \(seen.payloads.count), primaries \(seen.primaries)")
        return seen
    }

    @Test("every frame carries the RPU, only when asked",
          .enabled(if: clips != nil), .timeLimit(.minutes(3)), arguments: ["pulse_l2.mp4", "p7fel_l2.mp4", "p84.mp4", "p5.mp4"])
    func everyFrameCarriesTheRPU(_ name: String) throws {
        let with = try decode(name, dolbyVision: true)
        #expect(with.frames > 290)
        #expect(with.withRPU == with.frames)
        #expect(with.onSurface == with.frames)
        #expect(with.payloads.count >= 2)
        if name == "p5.mp4" {
            #expect(with.types == [kCVPixelFormatType_420YpCbCr10BiPlanarFullRange])
            #expect(with.primaries.isEmpty)
        }
        let without = try decode(name, dolbyVision: false)
        #expect(without.withRPU == 0)
        #expect(without.onSurface == 0)
    }

    @Test("AV1 10.0 and 10.4 frames carry the RPU through dav1d",
          .enabled(if: clips != nil), .timeLimit(.minutes(3)), arguments: ["av1_104.mp4", "av1_100.mp4"])
    func av1FramesCarryTheRPU(_ name: String) throws {
        let demuxer = Demuxer()
        try demuxer.open(url: URL(fileURLWithPath: try #require(Self.clips)).appendingPathComponent(name))
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        let decoder = SoftwareVideoDecoder()
        let seen = Seen()
        try decoder.open(stream: stream) { buffer, _, _ in seen.take(buffer) }
        while let packet = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            if packet.pointee.stream_index == demuxer.videoStreamIndex { decoder.decode(packet: packet) }
            av_packet_free(&owned)
        }
        decoder.close()
        print("[pulse] \(name): frames \(seen.frames), rpu \(seen.withRPU), surface \(seen.onSurface), compat "
              + "\(seen.compatibility), types \(seen.types), primaries \(seen.primaries)")
        #expect(seen.frames > 50)
        #expect(seen.withRPU == seen.frames)
        #expect(seen.onSurface == seen.frames)
        #expect(seen.compatibility.isEmpty)
        if name == "av1_100.mp4" {
            #expect(seen.primaries.isEmpty)
            #expect(seen.types == [kCVPixelFormatType_420YpCbCr10BiPlanarFullRange])
        }
    }
}
