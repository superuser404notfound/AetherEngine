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
    /// 8.4 and Profile 5 file as `p84.mp4` and `p5.mp4`, AV1 10.4 and 10.0 as `av1_104.mp4` and `rv/av1_100u.mp4`.
    static let clips = ProcessInfo.processInfo.environment["AETHER_DV_PULSE_DIR"]

    final class Seen: @unchecked Sendable {
        let lock = NSLock()
        var types = Set<OSType>(), primaries = Set<String>(), transfers = Set<String>()
        var frames = 0, withRPU = 0, onSurface = 0
        var luma: [Double] = []
        var compatibility = Set<String>()
        var payloads: [String: Int] = [:]
        /// 10-bit code values of the luma plane, every 16th sample.
        static func meanLuma(_ buffer: CVPixelBuffer) -> Double {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return -1 }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            var sum = 0, count = 0
            for y in Swift.stride(from: 0, to: CVPixelBufferGetHeight(buffer), by: 16) {
                let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
                for x in Swift.stride(from: 0, to: CVPixelBufferGetWidth(buffer), by: 16) {
                    sum += Int(row[x] >> 6); count += 1
                }
            }
            return Double(sum) / Double(count)
        }
        func take(_ buffer: CVPixelBuffer) {
            let rpu = CVBufferCopyAttachment(buffer, DoviDisplayMetadata.rpuDataKey as CFString, nil) as? Data
            let id = CVBufferCopyAttachment(buffer, DoviDisplayMetadata.compatibilityIDKey as CFString, nil)
            let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
            lock.lock(); defer { lock.unlock() }
            luma.append(Self.meanLuma(buffer))
            frames += 1
            types.insert(CVPixelBufferGetPixelFormatType(buffer))
            if let p = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) { primaries.insert("\(p)") }
            if let t = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) { transfers.insert("\(t)") }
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
              + "compat \(seen.compatibility), payloads \(seen.payloads.count), primaries \(seen.primaries), "
              + "luma \(seen.luma.last ?? -1)")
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

    /// `rv/`: `p5.mp4` with BT.2020 primaries and PQ declared, and with the full-range flag cleared
    /// (`hevc_metadata`).
    @Test("a Profile 5 with declared primaries comes out as the same IPT frames",
          .enabled(if: clips != nil), .timeLimit(.minutes(3)))
    func profile5DeclaredPrimaries() throws {
        let plain = try decode("p5.mp4", dolbyVision: true, packets: 90)
        let variant = try decode("rv/p5_tagged.mp4", dolbyVision: true, packets: 90)
        #expect(variant.withRPU == variant.frames)
        #expect(variant.primaries.isEmpty)
        #expect(plain.transfers == [kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String])
        #expect(variant.transfers == plain.transfers)
        #expect(variant.types == plain.types)
        #expect(plain.luma.max() ?? 0 > 50)
        #expect(variant.luma == plain.luma)
    }

    @Test("a real Profile 5 moves to the software host, one without the full-range flag does not",
          .enabled(if: clips != nil), .timeLimit(.minutes(3)),
          arguments: [("p5.mp4", true), ("rv/p5_tagged.mp4", true), ("rv/p5_range0.mp4", false), ("p84.mp4", false)])
    func profile5Opens(_ name: String, _ opens: Bool) throws {
        let demuxer = Demuxer()
        try demuxer.open(url: URL(fileURLWithPath: try #require(Self.clips)).appendingPathComponent(name))
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        #expect(HEVCDolbyVision.opensProfile5(stream: stream) == opens)
    }

    @Test("AV1 10.0 and 10.4 frames carry the RPU through dav1d",
          .enabled(if: clips != nil), .timeLimit(.minutes(3)), arguments: ["av1_104.mp4", "rv/av1_100u.mp4"])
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
        if name == "rv/av1_100u.mp4" {
            #expect(seen.primaries.isEmpty)
            #expect(seen.types == [kCVPixelFormatType_420YpCbCr10BiPlanarFullRange])
        }
    }

    private func withStream(
        profile: UInt8, compatibility: UInt8, codec: AVCodecID,
        transfer: AVColorTransferCharacteristic = AVCOL_TRC_UNSPECIFIED,
        matrix: AVColorSpace = AVCOL_SPC_UNSPECIFIED, range: AVColorRange = AVCOL_RANGE_JPEG, _ body: (UnsafeMutablePointer<AVStream>) throws -> Void
    ) throws {
        let context = try #require(avformat_alloc_context())
        defer { avformat_free_context(context) }
        let stream = try #require(avformat_new_stream(context, nil))
        let par = try #require(stream.pointee.codecpar)
        par.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        par.pointee.codec_id = codec
        par.pointee.width = 3840
        par.pointee.height = 2160
        par.pointee.color_trc = transfer
        par.pointee.color_space = matrix
        par.pointee.color_range = range
        let size = MemoryLayout<AVDOVIDecoderConfigurationRecord>.size
        let side = try #require(av_packet_side_data_new(
            &par.pointee.coded_side_data, &par.pointee.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF, size, 0))
        memset(side.pointee.data, 0, size)
        side.pointee.data.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) {
            $0.pointee.dv_version_major = 1
            $0.pointee.dv_profile = profile
            $0.pointee.dv_level = 6
            $0.pointee.rpu_present_flag = 1
            $0.pointee.bl_present_flag = 1
            $0.pointee.dv_bl_signal_compatibility_id = compatibility
        }
        try body(stream)
    }

    @Test("a Profile 5 that names a matrix, or has no hvcC, does not leave the native route", .timeLimit(.minutes(3)))
    func profile5Admission() throws {
        try withStream(profile: 5, compatibility: 0, codec: AV_CODEC_ID_HEVC) {
            #expect(HEVCDolbyVision(stream: $0)?.kind == .ipt)
            #expect(!HEVCDolbyVision.opensProfile5(stream: $0))
        }
        try withStream(profile: 5, compatibility: 0, codec: AV_CODEC_ID_HEVC, range: AVCOL_RANGE_MPEG) {
            #expect(HEVCDolbyVision(stream: $0) == nil)
        }
        try withStream(profile: 5, compatibility: 0, codec: AV_CODEC_ID_HEVC, matrix: AVCOL_SPC_BT709) {
            #expect(HEVCDolbyVision(stream: $0) == nil)
            #expect(!HEVCDolbyVision.opensProfile5(stream: $0))
        }
    }

    @Test("the base-layer option takes the RPU off AV1 10.1 and 10.4, never off 10.0", .timeLimit(.minutes(3)))
    func av1BaseLayerOnly() throws {
        for (id, kind) in [(UInt8(1), AV1DolbyVisionRPU.Kind.hdr10Base), (4, .hlgBase), (0, .ipt)] {
            try withStream(profile: 10, compatibility: id, codec: AV_CODEC_ID_AV1) {
                #expect(AV1DolbyVisionRPU.kind(stream: $0) == kind)
                #expect(AV1DolbyVisionRPU.kind(stream: $0, baseLayerOnly: true) == (kind == .ipt ? .ipt : nil))
            }
        }
        // A 10.0 record over a YCbCr base is no IPT.
        try withStream(profile: 10, compatibility: 0, codec: AV_CODEC_ID_AV1,
                       transfer: AVCOL_TRC_SMPTE2084, matrix: AVCOL_SPC_BT2020_NCL) {
            #expect(AV1DolbyVisionRPU.kind(stream: $0) == nil)
        }
    }

    @Test("a picture without a base layer is nothing the AirPlay transcoder can encode", .timeLimit(.minutes(3)))
    func iptIsNotTranscoded() {
        #expect(VideoRoutingPolicy.decodesToIPT(codecID: AV_CODEC_ID_AV1, dvProfile: 10, dvBlCompatID: 0))
        #expect(VideoRoutingPolicy.decodesToIPT(codecID: AV_CODEC_ID_HEVC, dvProfile: 5, dvBlCompatID: 0))
        #expect(VideoRoutingPolicy.decodesToIPT(codecID: AV_CODEC_ID_HEVC, dvProfile: 20, dvBlCompatID: 0))
        #expect(!VideoRoutingPolicy.decodesToIPT(codecID: AV_CODEC_ID_AV1, dvProfile: 10, dvBlCompatID: 1))
        #expect(!VideoRoutingPolicy.decodesToIPT(codecID: AV_CODEC_ID_HEVC, dvProfile: 8, dvBlCompatID: 1))
        #expect(!VideoRoutingPolicy.decodesToIPT(
            codecID: AV_CODEC_ID_HEVC, dvProfile: 5, dvBlCompatID: 0, presentsDolbyVisionBaseLayer: true))
    }

    private func frame(rpu: Data?, matrix: CFString?) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &made)
        let buffer = try #require(made)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        if let matrix { CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate) }
        if let rpu {
            CVBufferSetAttachment(buffer, DoviDisplayMetadata.rpuDataKey as CFString, rpu as CFData, .shouldPropagate)
        }
        return buffer
    }

    @Test("Picture in Picture subtitles leave an IPT frame alone and keep the RPU of any other", .timeLimit(.minutes(3)))
    func subtitleCompositor() throws {
        let compositor = SubtitleFrameCompositor(styleProvider: { .standard }, observesSystemStyle: false)
        compositor.update(cues: [SubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("Hello"))],
                          enabled: true, delaySeconds: 0)
        let ipt = try frame(rpu: Data([1, 2, 3]), matrix: nil)
        #expect(compositor.composite(ipt, ptsSeconds: 1) === ipt)
        let base = try frame(rpu: Data([4, 5, 6]), matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020)
        let output = compositor.composite(base, ptsSeconds: 1)
        #expect(output !== base)
        let surface = try #require(CVPixelBufferGetIOSurface(output)?.takeUnretainedValue())
        #expect(IOSurfaceCopyValue(surface, DoviDisplayMetadata.rpuDataKey as CFString) as? Data == Data([4, 5, 6]))
    }

    @Test("only PQ with an RPU, no matrix and no compatibility ID is IPT", .timeLimit(.minutes(3)))
    func iptDetection() throws {
        #expect(AV1DolbyVisionRPU.isIPT(try frame(rpu: Data([1]), matrix: nil)))
        #expect(!AV1DolbyVisionRPU.isIPT(try frame(rpu: nil, matrix: nil)))
        // 8.1 or composed Profile 7 whose VUI names no matrix.
        let base = try frame(rpu: Data([1]), matrix: nil)
        CVBufferSetAttachment(base, DoviDisplayMetadata.compatibilityIDKey as CFString, "1" as CFString, .shouldPropagate)
        #expect(!AV1DolbyVisionRPU.isIPT(base))
    }

    @Test("the normalizer's copy has the RPU on its IOSurface", .timeLimit(.minutes(3)))
    func normalizerCopyKeepsTheRPU() throws {
        let source = try frame(rpu: Data([9, 9]), matrix: nil)
        let output = VideoToolboxOutputMetadataNormalizer().applyingOutputMetadata(
            to: source, isModifiable: false, colorPrimaries: nil, transferFunction: nil, yCbCrMatrix: nil,
            pixelAspectRatio: AVRational(num: 64, den: 45))
        #expect(output !== source)
        let surface = try #require(CVPixelBufferGetIOSurface(output)?.takeUnretainedValue())
        #expect(IOSurfaceCopyValue(surface, DoviDisplayMetadata.rpuDataKey as CFString) as? Data == Data([9, 9]))
    }

    @MainActor
    @Test("a still of a Dolby Vision frame gets back what the readback drops", .timeLimit(.minutes(3)))
    func heldStillKeepsDolbyVision() throws {
        let shown = try frame(rpu: Data([7]), matrix: nil)
        let renderer = SampleBufferRenderer()
        renderer.enqueue(pixelBuffer: shown, pts: CMTime(value: 1, timescale: 24))
        renderer.drainReorderBuffer()
        CVBufferRemoveAllAttachments(shown)
        renderer.restoreDolbyVision(onShown: shown)
        #expect(AV1DolbyVisionRPU.isIPT(shown))
        #expect(SampleBufferRenderer.dolbyVisionAttachments(of: try frame(rpu: nil, matrix: nil)) == nil)
    }
}
