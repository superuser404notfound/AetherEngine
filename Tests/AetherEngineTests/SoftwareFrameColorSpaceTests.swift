import CoreMedia
import CoreVideo
import Foundation
import Testing
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// A BT.709 film on the software route went to the display layer with its colour tags and no colour space.
/// macOS drew it with a darker curve than the same film on the native route, whose frames VideoToolbox gives
/// the space. An SDR frame now carries `ColorAttachments.colorSpace(for:)` of its own tags, a deinterlaced one
/// included, whatever the deinterlacer wrote. HDR and Dolby Vision frames are unchanged.
@Suite("An SDR software frame carries the colour space of its tags", .timeLimit(.minutes(3)))
struct SoftwareFrameColorSpaceTests {

    // MARK: - SDR

    @Test("an SDR frame carries the space the native route shows its tags in",
          arguments: [("BT.709", "h264", bt709), ("BT.601", "h264", bt601),
                      ("BT.709 primaries, BT.601 matrix", "h264", mixed), ("untagged HD", "h264", untaggedHD),
                      ("BT.2020 SDR", "hevc", bt2020SDR)])
    func sdrFrameCarriesItsColorSpace(name: String, format: String, clip: String) throws {
        let frame = try #require(try decode(clip, formatHint: format).first)
        let space = try #require(frame.space, "\(name)")
        #expect(space == ColorAttachments.colorSpace(for: try #require(frame.tags)), "\(name)")
    }

    @Test("the BT.709 space is the one VideoToolbox attaches")
    func bt709IsCoreMediasSpace() throws {
        let frame = try #require(try decode(Self.bt709, formatHint: "h264").first)
        #expect(frame.space?.name as String? == "kCGColorSpaceCoreMedia709")
    }

    // MARK: - Deinterlaced frames

    /// The untagged stream's frames came off the GPU deinterlacer without a space, and the CPU one writes none.
    @Test("a deinterlaced SDR frame carries the space of its tags, whichever deinterlacer made it",
          arguments: [("untagged HD", interlacedUntaggedHD), ("BT.709", progressiveThenInterlaced)],
          [DeinterlaceMode.auto, .software])
    func deinterlacedFrameCarriesItsColorSpace(clip: (name: String, matroska: String), mode: DeinterlaceMode) throws {
        let frames = try decode(clip.matroska, formatHint: "matroska", deinterlace: mode)
        #expect(!frames.isEmpty)
        for frame in frames {
            let tags = try #require(frame.tags)
            #expect(frame.space == ColorAttachments.colorSpace(for: tags), "\(clip.name), \(mode)")
        }
    }

    /// For BT.470 tags the GPU deinterlacer writes a gamma level and a space made from it. The space drew PAL
    /// far too dark. The gamma level no longer matched the format description the renderer had kept from the
    /// progressive frames, so it lost every interlaced one and the picture froze.
    @Test("a BT.470 stream that turns interlaced keeps its colour space, and the renderer loses no frame",
          arguments: [("PAL", [5, 5, 5]), ("NTSC", [6, 4, 6])] as [(String, [UInt8])], [DeinterlaceMode.auto, .software])
    @MainActor
    func bt470StreamThatTurnsInterlaced(clip: (name: String, tags: [UInt8]), mode: DeinterlaceMode) throws {
        let matroska = try Self.retagged(Self.progressiveThenInterlaced, as: clip.tags)
        let renderer = SampleBufferRenderer()
        let frames = try decode(matroska, formatHint: "matroska", deinterlace: mode, into: renderer)
        renderer.drainReorderBuffer()
        #expect(frames.count >= 14, "six progressive and eight interlaced pictures")
        for frame in frames {
            let space = try #require(frame.space, "\(clip.name), \(mode)")
            #expect(space == ColorAttachments.colorSpace(for: try #require(frame.tags)), "\(clip.name), \(mode)")
            #expect(!frame.hasGammaLevel, "\(clip.name), \(mode)")
        }
        let cadence = renderer.takeCadence()
        #expect(cadence.lostBeforeLayer == 0, "\(clip.name), \(mode)")
        #expect(cadence.handedOver == frames.count, "\(clip.name), \(mode)")
    }

    // MARK: - Unchanged frames

    @Test("a PQ or HLG frame gets no colour space", arguments: [("PQ", pq), ("HLG", hlg)])
    func hdrFrameGetsNone(name: String, hevc: String) throws {
        let frame = try #require(try decode(hevc, formatHint: "hevc").first)
        #expect(frame.space == nil, "\(name)")
    }

    @Test("a Dolby Vision stream gets none either, though its base layer is tagged SDR")
    func dolbyVisionFrameGetsNone() throws {
        let frames = try decode(Self.bt709, formatHint: "h264", dolbyVision: true)
        #expect(try #require(frames.first).space == nil)
    }

    // MARK: - Decoding

    private struct Frame {
        var tags: ColorAttachments.Tags?
        var space: CGColorSpace?
        var hasGammaLevel: Bool

        init(_ buffer: CVPixelBuffer) {
            func attachment(_ key: CFString) -> CFTypeRef? { CVBufferCopyAttachment(buffer, key, nil) }
            if let primaries = attachment(kCVImageBufferColorPrimariesKey),
               let transfer = attachment(kCVImageBufferTransferFunctionKey),
               let matrix = attachment(kCVImageBufferYCbCrMatrixKey) {
                tags = .init(primaries: primaries as! CFString, transfer: transfer as! CFString, matrix: matrix as! CFString)
            }
            space = attachment(kCVImageBufferCGColorSpaceKey).map { $0 as! CGColorSpace }
            hasGammaLevel = attachment(kCVImageBufferGammaLevelKey) != nil
        }
    }

    /// Filled on the decoding thread, which is the test's own.
    private final class Frames: @unchecked Sendable { var all: [Frame] = [] }

    /// The colour attachments of every frame, which also goes to `renderer` when there is one.
    private func decode(_ base64: String, formatHint: String, dolbyVision: Bool = false,
                        deinterlace: DeinterlaceMode = .auto, into renderer: SampleBufferRenderer? = nil) throws -> [Frame] {
        let data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: formatHint)
        defer { demuxer.close() }
        let index = demuxer.videoStreamIndex
        let stream = try #require(demuxer.stream(at: index))
        if dolbyVision { try addDolbyVisionRecord(to: stream) }

        let frames = Frames()
        let decoder = SoftwareVideoDecoder()
        decoder.decodesSingleThreaded = true
        decoder.deinterlaceConfig = DeinterlaceConfig(mode: deinterlace)
        try decoder.open(stream: stream) { buffer, pts, _ in
            frames.all.append(Frame(buffer))
            renderer?.enqueue(pixelBuffer: buffer, pts: pts)
        }
        defer { decoder.close() }
        while let packet = try? demuxer.readPacket() {
            if packet.pointee.stream_index == index { decoder.decode(packet: packet) }
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&owned)
        }
        decoder.drainForEndOfStream()
        return frames.all
    }

    /// Profile 8.2: a Dolby Vision stream whose base layer is BT.709 SDR.
    private func addDolbyVisionRecord(to stream: UnsafeMutablePointer<AVStream>) throws {
        let codecpar = try #require(stream.pointee.codecpar)
        let size = MemoryLayout<AVDOVIDecoderConfigurationRecord>.size
        let item = try #require(av_packet_side_data_new(
            &codecpar.pointee.coded_side_data, &codecpar.pointee.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF, size, 0))
        memset(item.pointee.data, 0, size)
        item.pointee.data.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) {
            $0.pointee.dv_version_major = 1
            $0.pointee.dv_profile = 8
            $0.pointee.rpu_present_flag = 1
            $0.pointee.bl_present_flag = 1
            $0.pointee.dv_bl_signal_compatibility_id = 2
        }
    }

    /// An MPEG-2 clip with other colour tags: the three bytes after each sequence display extension's header.
    private static func retagged(_ base64: String, as tags: [UInt8]) throws -> String {
        var data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        let header = Data([0, 0, 1, 0xB5, 0x2B]), old = header + [1, 1, 1]
        #expect(data.range(of: old) != nil)
        while let range = data.range(of: old) { data.replaceSubrange(range, with: header + tags) }
        return data.base64EncodedString()
    }

    // MARK: - Fixtures: flat grey from ffmpeg's `color` source, tagged with `setparams`

    /// One 64x64 libx264 frame, BT.709 in all three.
    static let bt709 = "AAAAAWdkAAqscgREJsBagICAoAAAAwAgAAAGQeJEsIwAAAABaOhDgZSyLAAAAWWIgQAL/y98AQlsB+Vh"

    /// The same tagged SMPTE 170M in all three.
    static let bt601 = "AAAAAWdkAAqscgREJsBagwMDIAAAAwAgAAAGQeJEsIwAAAABaOhDgZSyLAAAAWWIgQAL/y98AQlsB+Vh"

    /// The same with BT.709 primaries and transfer and a SMPTE 170M matrix.
    static let mixed = "AAAAAWdkAAqscgREJsBagICDIAAAAwAgAAAGQeJEsIwAAAABaOhDgZSyLAAAAWWIgQAL/y98AQlsB+Vh"

    /// One 1280x720 libx264 frame with no colour tags.
    static let untaggedHD = """
    AAAAAWdkADKscgRAUAW7ARAAAAMAEAAAAwMg8YMYRgAAAAFo6EOBlLIsAAABZYiBAAv/L3wAAAMAAAMAAAMABB0AAAMDKAAABAsAAAYiAAAKcAAA
    AwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAA
    AwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAA
    AwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwNL
    """

    /// One 64x64 10-bit libx265 frame, BT.2020 and PQ.
    static let pq = """
    AAAAAUABDAH//wIgAAADAJAAAAMAAAMAHpWYCQAAAAFCAQECIAAAAwCQAAADAAADAB6gIIEE2WVmkkyvAWoSIBIIAAADAAgAAAMAyEAAAAABRAHB
    crQiQAAAASgBrwZY/d3KJA==
    """

    /// The same with HLG.
    static let hlg = """
    AAAAAUABDAH//wIgAAADAJAAAAMAAAMAHpWYCQAAAAFCAQECIAAAAwCQAAADAAADAB6gIIEE2WVmkkyvAWoSJBIIAAADAAgAAAMAyEAAAAABRAHB
    crQiQAAAASgBrwZY/d3KJA==
    """

    /// The same in SDR: BT.2020 with its own 10-bit transfer, which is the BT.709 curve.
    static let bt2020SDR = """
    AAAAAUABDAH//wIgAAADAJAAAAMAAAMAHpWYCQAAAAFCAQECIAAAAwCQAAADAAADAB6gIIEE2WVmkkyvAWoSHBIIAAADAAgAAAMAyEAAAAABRAHB
    crQiQAAAASgBrwZY/d3KJA==
    """

    /// Three interlaced 1280x720 libx264 frames with no colour tags.
    static let interlacedUntaggedHD = """
    GkXfo6NChoEBQveBAULygQRC84EIQoKIbWF0cm9za2FCh4EEQoWBAhhTgGcBAAAAAAADshFNm3TAv4THYo26TbuLU6uEFUmpZlOsgaFNu4tTq4QW
    VK5rU6yB8U27jFOrhBJUw2dTrIIBl027jFOrhBxTu2tTrIIDluwBAAAAAAAAUwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFUmpZsu/hN1lBCAq17GDD0JATYCNTGF2ZjYzLjE2LjEwMFdBjUxh
    dmY2My4xNi4xMDBzpJD39vqMwnsSQISnzSsJbCrCRImIQF4AAAAAAAAWVK5rQKC/hA8MR+iuAQAAAAAAAJHXgQFzxYhp3qAMyMZi3ZyBACK1nIN1
    bmSIgQCGj1ZfTVBFRzQvSVNPL0FWQ4OBASPjg4QCYloA4JWwggUAuoIC0JqBAZ2BCVWwhFW5gQFV7oEA7AEAAAAAAAACAABjorEBZAA+/+EAG2dk
    AD6sWEQFALvy4CIAAAMAAgAAAwBkPjx8IwEAB2j4QgGUsiz9+PgAElTDZ0CDv4SrzvAnc3OgY8CAZ8iaRaOHRU5DT0RFUkSHjUxhdmY2My4xNi4x
    MDBzc9djwItjxYhp3qAMyMZi3WfIokWjh0VOQ09ERVJEh5VMYXZjNjMuMjQuMTAwIGxpYngyNjRnyKFFo4hEVVJBVElPTkSHkzAwOjAwOjAwLjEy
    MDAwMDAwMAAfQ7Z1QXC/hH3CtsTngQCjQRSBAACAAAABDGWIgQQN/ymJ/8AAAAMAAAMAAAMAAAMAADAvAAADAAADAAAf3AAAAwAAAwAAAwAAAwAA
    AwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAA
    AwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAA
    AwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAADgmjpoEAKAAAAAAeQZoRLI3/AAADAAADAAADAAADAAADAAAD
    AAADACbgo6aBAFAAAAAAHkGaIioi/wAAAwAAAwAAAwAAAwAAAwAAAwAAAwAtYRxTu2uXv4QdfgLfu4+zgQC3iveBAfGCAiDwgQk=
    """

    /// Six progressive, then eight interlaced 64x64 MPEG-2 frames, BT.709.
    static let progressiveThenInterlaced = """
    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
    QAAAAQP7LSlIi0pSkRaUpSItKUpEQAAAAQT7LSlIi0pSkRaUpSItKUpEQKNAk4EBaIAAAAGzBABAE///4BgAAAG1FIIAAQAAAAABtSsBAQEBAgIA
    AAABuAAIAcAAAAEAAA//+AAAAbWP//OAAAAAAQH7LSlIi0pSkRaUpSItKUpEQAAAAQL7LSlIi0pSkRaUpSItKUpEQAAAAQP7LSlIi0pSkRaUpSIt
    KUpEQAAAAQT7LSlIi0pSkRaUpSItKUpEQKNAk4EBkIAAAAGzBABAE///4BgAAAG1FIIAAQAAAAABtSsBAQEBAgIAAAABuAAIAEAAAAEAAA//+AAA
    AbWP//OAAAAAAQH7LSlIi0pSkRaUpSItKUpEQAAAAQL7LSlIi0pSkRaUpSItKUpEQAAAAQP7LSlIi0pSkRaUpSItKUpEQAAAAQT7LSlIi0pSkRaU
    pSItKUpEQKNAk4EBuIAAAAGzBABAE///4BgAAAG1FIIAAQAAAAABtSsBAQEBAgIAAAABuAAIAMAAAAEAAA//+AAAAbWP//OAAAAAAQH7LSlIi0pS
    kRaUpSItKUpEQAAAAQL7LSlIi0pSkRaUpSItKUpEQAAAAQP7LSlIi0pSkRaUpSItKUpEQAAAAQT7LSlIi0pSkRaUpSItKUpEQKNAk4EB4IAAAAGz
    BABAE///4BgAAAG1FIIAAQAAAAABtSsBAQEBAgIAAAABuAAIAUAAAAEAAA//+AAAAbWP//OAAAAAAQH7LSlIi0pSkRaUpSItKUpEQAAAAQL7LSlI
    i0pSkRaUpSItKUpEQAAAAQP7LSlIi0pSkRaUpSItKUpEQAAAAQT7LSlIi0pSkRaUpSItKUpEQKNAk4ECCIAAAAGzBABAE///4BgAAAG1FIIAAQAA
    AAABtSsBAQEBAgIAAAABuAAIAcAAAAEAAA//+AAAAbWP//OAAAAAAQH7LSlIi0pSkRaUpSItKUpEQAAAAQL7LSlIi0pSkRaUpSItKUpEQAAAAQP7
    LSlIi0pSkRaUpSItKUpEQAAAAQT7LSlIi0pSkRaUpSItKUpEQBxTu2tBCL+Egb7GL7uPs4Eot4r3gQHxggHy8IEJu4+zgVC3iveBAfGCAfLwgZu7
    kLOBeLeL94EB8YIB8vCCAS27kLOBoLeL94EB8YIB8vCCAb+7kLOByLeL94EB8YIB8vCCAlG7kLOB8LeL94EB8YIB8vCCAuO7kbOCARi3i/eBAfGC
    AfLwggN1u5GzggFAt4v3gQHxggHy8IIEC7uRs4IBaLeL94EB8YIB8vCCBKG7kbOCAZC3i/eBAfGCAfLwggU3u5GzggG4t4v3gQHxggHy8IIFzbuR
    s4IB4LeL94EB8YIB8vCCBmO7kbOCAgi3i/eBAfGCAfLwggb5u5GzggIwt4v3gQHxggHy8IIHjw==
    """
}
