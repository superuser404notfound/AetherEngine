import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Testing
import AetherLibavutil
@testable import AetherEngine

@Suite("AetherPlayer#22: a decoded capture keeps the frame's depth and colour", .serialized, .timeLimit(.minutes(3)))
struct DecodedCaptureBufferTests {

    /// A flat frame in main memory, as the software decoder leaves it.
    private func frame(_ format: AVPixelFormat, transfer: AVColorTransferCharacteristic, primaries: AVColorPrimaries,
                       matrix: AVColorSpace, luma: UInt16, chroma: UInt16) throws -> UnsafeMutablePointer<AVFrame> {
        let frame = try #require(av_frame_alloc())
        frame.pointee.format = format.rawValue
        frame.pointee.width = 64
        frame.pointee.height = 36
        frame.pointee.color_trc = transfer
        frame.pointee.color_primaries = primaries
        frame.pointee.colorspace = matrix
        frame.pointee.color_range = AVCOL_RANGE_MPEG
        frame.pointee.chroma_location = AVCHROMA_LOC_LEFT
        try #require(av_frame_get_buffer(frame, 0) >= 0)
        let deep = format == AV_PIX_FMT_YUV420P10LE
        for (plane, lineSize, rows, value) in [(frame.pointee.data.0, frame.pointee.linesize.0, 36, luma),
                                             (frame.pointee.data.1, frame.pointee.linesize.1, 18, chroma),
                                             (frame.pointee.data.2, frame.pointee.linesize.2, 18, chroma)] {
            let bytes = UnsafeMutableRawPointer(try #require(plane))
            for offset in stride(from: 0, to: Int(lineSize) * rows, by: deep ? 2 : 1) {
                if deep { bytes.storeBytes(of: value, toByteOffset: offset, as: UInt16.self) }
                else { bytes.storeBytes(of: UInt8(value), toByteOffset: offset, as: UInt8.self) }
            }
        }
        return frame
    }

    private func tag(_ buffer: CVPixelBuffer, _ key: CFString) -> String? {
        CVBufferCopyAttachment(buffer, key, nil) as? String
    }

    @Test("a PQ frame keeps its ten bits and its tags")
    func pq() throws {
        var made: UnsafeMutablePointer<AVFrame>? = try frame(
            AV_PIX_FMT_YUV420P10LE, transfer: AVCOL_TRC_SMPTE2084, primaries: AVCOL_PRI_BT2020,
            matrix: AVCOL_SPC_BT2020_NCL, luma: 601, chroma: 515)
        defer { av_frame_free(&made) }
        let source = try #require(made)
        let buffer = try #require(DecodedStillBuffer.buffer(from: source, sar: AVRational(num: 4, den: 3),
                                                            isDolbyVisionNoBaseLayer: false))
        #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(tag(buffer, kCVImageBufferTransferFunctionKey) == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        #expect(tag(buffer, kCVImageBufferColorPrimariesKey) == kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        #expect(tag(buffer, kCVImageBufferChromaLocationTopFieldKey) == kCVImageBufferChromaLocation_Left as String)
        #expect(SoftwareStillExtractor.sampleAspect(of: buffer).num == 4)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let lumaPlane = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        let luma = lumaPlane.load(as: UInt16.self)
        let chromaPlane = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
        let chroma = chromaPlane.load(as: UInt16.self)
        // Codes no 8-bit picture can hold.
        #expect(luma >> 6 == 601)
        #expect(chroma >> 6 == 515)
    }

    @Test("an SDR frame stays 8-bit and names its colour space")
    func sdr() throws {
        var made: UnsafeMutablePointer<AVFrame>? = try frame(
            AV_PIX_FMT_YUV420P, transfer: AVCOL_TRC_BT709, primaries: AVCOL_PRI_BT709,
            matrix: AVCOL_SPC_BT709, luma: 120, chroma: 128)
        defer { av_frame_free(&made) }
        let source = try #require(made)
        let buffer = try #require(DecodedStillBuffer.buffer(from: source, sar: AVRational(num: 1, den: 1),
                                                            isDolbyVisionNoBaseLayer: false))
        #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(CVBufferCopyAttachment(buffer, kCVImageBufferCGColorSpaceKey, nil) != nil)
        #expect(CVBufferCopyAttachment(buffer, kCVImageBufferPixelAspectRatioKey, nil) == nil)
    }

    @Test("the static metadata in force goes onto a PQ frame, grey and RGB give no buffer")
    func metadataAndUnusualLayouts() throws {
        var made: UnsafeMutablePointer<AVFrame>? = try frame(
            AV_PIX_FMT_YUV420P10LE, transfer: AVCOL_TRC_SMPTE2084, primaries: AVCOL_PRI_BT2020,
            matrix: AVCOL_SPC_BT2020_NCL, luma: 601, chroma: 515)
        defer { av_frame_free(&made) }
        let source = try #require(made)
        let level = Data([0x03, 0xE8, 0x01, 0x90])
        let square = AVRational(num: 1, den: 1)
        let buffer = try #require(DecodedStillBuffer.buffer(from: source, sar: square, isDolbyVisionNoBaseLayer: false,
                                                            hdr10: .init(masteringDisplay: nil, contentLightLevel: level)))
        #expect(CVBufferCopyAttachment(buffer, kCVImageBufferContentLightLevelInfoKey, nil) as? Data == level)
        for format in [AV_PIX_FMT_GRAY10LE, AV_PIX_FMT_GBRP] {
            source.pointee.format = format.rawValue
            #expect(DecodedStillBuffer.buffer(from: source, sar: square, isDolbyVisionNoBaseLayer: false) == nil)
        }
        source.pointee.format = AV_PIX_FMT_YUV420P10LE.rawValue
    }

    @Test("planes that are no picture without their RPU give no buffer")
    func noRPU() throws {
        var made: UnsafeMutablePointer<AVFrame>? = try frame(
            AV_PIX_FMT_YUV420P10LE, transfer: AVCOL_TRC_UNSPECIFIED, primaries: AVCOL_PRI_UNSPECIFIED,
            matrix: AVCOL_SPC_UNSPECIFIED, luma: 500, chroma: 512)
        defer { av_frame_free(&made) }
        let source = try #require(made)
        #expect(DecodedStillBuffer.buffer(from: source, sar: AVRational(num: 1, den: 1),
                                          isDolbyVisionNoBaseLayer: true) == nil)
    }

    #if DolbyVisionStillReshaping
    private static func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/user/\(name)")
    }
    private static let profile5 = fixture("Patterns_Of_Nature_DoVi_24_P5_UHD_HEVC-10mbps_DD+JOC-768kbps_iOS.mp4")
    private static let profile81 = fixture("Patterns_Of_Nature_HDR10-P8.1_UHD_24_H265-10Mbps_DD+JOC-768Kbps.mp4")

    /// Average PQ code of a coarse grid of cells, in BT.2020.
    private static func cells(_ buffer: CVPixelBuffer) throws -> [Float] {
        let picture = CIImage(cvPixelBuffer: buffer)
        let space = try #require(CGColorSpace(name: CGColorSpace.itur_2100_PQ))
        let small = picture.transformed(by: CGAffineTransform(scaleX: 32 / picture.extent.width,
                                                              y: 18 / picture.extent.height),
                                        highQualityDownsample: true)
        var out = [Float](repeating: 0, count: 32 * 18 * 4)
        CIContext().render(small, toBitmap: &out, rowBytes: 32 * 16, bounds: CGRect(x: 0, y: 0, width: 32, height: 18),
                           format: .RGBAf, colorSpace: space)
        return out.enumerated().filter { $0.offset % 4 != 3 }.map(\.element)
    }

    /// The same film mastered as Profile 5 and as Profile 8.1, whose base layer is HDR10. The reshaped
    /// Profile 5 picture has to be that HDR10 picture. Not at every scene: at 14 s the Profile 5 master has
    /// far stronger oranges, and mpv shows the same difference between the two files.
    @Test("a reshaped Profile 5 frame matches the HDR10 base layer of the same film",
          .enabled(if: FileManager.default.fileExists(atPath: DecodedCaptureBufferTests.profile5.path)
                   && FileManager.default.fileExists(atPath: DecodedCaptureBufferTests.profile81.path)))
    func profile5MatchesHDR10() async throws {
        var sides: [[Float]] = []
        for url in [Self.profile5, Self.profile81] {
            let extractor = FrameExtractor(url: url)
            let captured = try #require(await extractor.capture(.source(5)))
            await extractor.shutdown()
            let buffer = try #require(captured.pixelBuffer)
            #expect(CVPixelBufferGetWidth(buffer) == 3840)
            #expect(tag(buffer, kCVImageBufferTransferFunctionKey) == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
            if url == Self.profile81 {
                // Five seconds in is no keyframe.
                #expect(CVBufferCopyAttachment(buffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil) != nil)
            }
            sides.append(try Self.cells(buffer))
        }
        let differences = zip(sides[0], sides[1]).map { abs($0 - $1) }
        let mean = differences.reduce(0, +) / Float(differences.count)
        // 0.006 measured, on an average level of 0.117.
        #expect(mean < 0.02)
    }
    #endif
}
