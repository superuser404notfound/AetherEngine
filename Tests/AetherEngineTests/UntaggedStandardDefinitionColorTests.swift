import CoreVideo
import Foundation
import Testing
import AetherLibavutil
@testable import AetherEngine

/// An untagged 720x576 MPEG-2 film showed a colour cast against its source (Cb -5.6, Cr -7.3) when read
/// as BT.709. The guess is made once, on the stream's description, so the muxer's `colr`, the
/// VideoToolbox format description, the libavcodec frame backfill and stills all read the same tags.
@Suite(.timeLimit(.minutes(3)))
struct UntaggedStandardDefinitionColorTests {

    private func described(
        _ primaries: AVColorPrimaries = AVCOL_PRI_UNSPECIFIED,
        _ transfer: AVColorTransferCharacteristic = AVCOL_TRC_UNSPECIFIED,
        _ matrix: AVColorSpace = AVCOL_SPC_UNSPECIFIED,
        _ range: AVColorRange = AVCOL_RANGE_UNSPECIFIED
    ) -> ColorDescription {
        ColorDescription(primaries: primaries, transfer: transfer, matrix: matrix, range: range)
    }

    @Test("an untagged 576-line picture is BT.601 with EBU primaries")
    func untaggedPALIsBT601() throws {
        let guess = try #require(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 720, height: 576))
        #expect(guess == described(AVCOL_PRI_BT470BG, AVCOL_TRC_SMPTE170M, AVCOL_SPC_BT470BG))
    }

    @Test("an untagged 480- or 486-line picture is BT.601 with SMPTE-C primaries", arguments: [480, 486] as [Int32])
    func untaggedNTSCIsBT601(height: Int32) throws {
        let guess = try #require(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 720, height: height))
        #expect(guess == described(AVCOL_PRI_SMPTE170M, AVCOL_TRC_SMPTE170M, AVCOL_SPC_SMPTE170M))
    }

    @Test("any other SD size keeps BT.709 primaries under the BT.601 matrix, as mpv guesses",
          arguments: [(720, 540), (704, 396), (640, 360), (720, 492), (1024, 574)] as [(Int32, Int32)])
    func otherSizesKeepBT709Primaries(width: Int32, height: Int32) throws {
        let guess = try #require(ColorDescription.standardDefinitionGuess(for: .unspecified, width: width, height: height))
        #expect(guess == described(AVCOL_PRI_BT709, AVCOL_TRC_SMPTE170M, AVCOL_SPC_SMPTE170M))
    }

    @Test("a larger picture, or one that declares its primaries or matrix, keeps what it says")
    func declaredOrLargerIsLeftAlone() {
        #expect(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 1280, height: 720) == nil)
        #expect(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 1920, height: 540) == nil)
        #expect(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 1024, height: 600) == nil)
        #expect(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 0, height: 0) == nil)
        #expect(ColorDescription.standardDefinitionGuess(
            for: described(AVCOL_PRI_BT709), width: 720, height: 576) == nil)
        #expect(ColorDescription.standardDefinitionGuess(
            for: described(AVCOL_PRI_UNSPECIFIED, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709), width: 720, height: 576) == nil)
    }

    @Test("a declared PQ or HLG transfer is HDR, not BT.601",
          arguments: [AVCOL_TRC_SMPTE2084, AVCOL_TRC_ARIB_STD_B67])
    func declaredHDRTransferIsLeftAlone(transfer: AVColorTransferCharacteristic) {
        #expect(ColorDescription.standardDefinitionGuess(
            for: described(AVCOL_PRI_UNSPECIFIED, transfer), width: 720, height: 576) == nil)
    }

    @Test("a declared transfer and range are kept")
    func declaredTransferAndRangeKept() throws {
        let guess = try #require(ColorDescription.standardDefinitionGuess(
            for: described(AVCOL_PRI_UNSPECIFIED, AVCOL_TRC_BT709, AVCOL_SPC_UNSPECIFIED, AVCOL_RANGE_JPEG),
            width: 720, height: 576))
        #expect(guess.transfer == AVCOL_TRC_BT709)
        #expect(guess.range == AVCOL_RANGE_JPEG)
    }

    @Test("the buffer tags a decoded frame gets from the guess are BT.601 on the BT.709 curve")
    func presentedTagsFollowTheGuess() throws {
        let pal = try #require(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 720, height: 576))
        #expect(ColorAttachments.presented(pal) == ColorAttachments.Tags(
            primaries: kCVImageBufferColorPrimaries_EBU_3213,
            transfer: kCVImageBufferTransferFunction_ITU_R_709_2,
            matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4))
        let ntsc = try #require(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 720, height: 480))
        #expect(ColorAttachments.presented(ntsc).primaries == kCVImageBufferColorPrimaries_SMPTE_C)
    }

    @Test("RGB pixel formats are not given a YCbCr matrix")
    func rgbIsExcluded() {
        #expect(Demuxer.isRGBPixelFormat(AV_PIX_FMT_RGB24.rawValue))
        #expect(Demuxer.isRGBPixelFormat(AV_PIX_FMT_BGRA.rawValue))
        #expect(!Demuxer.isRGBPixelFormat(AV_PIX_FMT_YUV420P.rawValue))
        #expect(!Demuxer.isRGBPixelFormat(-1))
    }

    // MARK: - Through the demuxer

    /// What `codecpar` says after a real open of a one-frame 720x576 H.264 file with no colour tags.
    private func openedColor(_ base64: String, profile: DemuxerOpenProfile) throws -> ColorDescription {
        let data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        return try ProbeTestFixtures.withFile(data) { url in
            let demuxer = Demuxer()
            defer { demuxer.close() }
            try demuxer.open(url: url, profile: profile)
            return try #require(demuxer.withStream(at: demuxer.videoStreamIndex) { stream in
                stream.pointee.codecpar.map { ColorDescription(codecpar: $0) }
            } ?? nil)
        }
    }

    @Test("the demuxer writes the guess into codecpar on a real open")
    func demuxerMarksTheStream() throws {
        #expect(try openedColor(Self.untagged576Base64, profile: .playback)
                == described(AVCOL_PRI_BT470BG, AVCOL_TRC_SMPTE170M, AVCOL_SPC_BT470BG))
    }

    @Test("a 10-bit untagged SD stream marked HDR by the host stays HDR")
    func hostReadingWins() throws {
        let color = try openedColor(Self.untagged576TenBitBase64, profile: .playback.withUntaggedVideoColor(.hdr10))
        #expect(color.primaries == AVCOL_PRI_BT2020)
        #expect(color.transfer == AVCOL_TRC_SMPTE2084)
        #expect(color.matrix == AVCOL_SPC_BT2020_NCL)
    }

    /// `ffmpeg -f lavfi -i color=c=gray:size=720x576 -frames:v 1 -c:v libx264 -crf 51 -pix_fmt yuv420p`
    static let untagged576Base64 = """
    AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAMXbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAACgAAQAAAQAAAAAAAAAA
    AAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAkF0cmFrAAAAXHRr
    aGQAAAADAAAAAAAAAAAAAAABAAAAAAAAACgAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAtAA
    AAJAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAAoAAAAAAABAAAAAAG5bWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAyAAAAAgBVxAAA
    AAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABZG1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5m
    AAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAASRzdGJsAAAAwHN0c2QAAAAAAAAAAQAAALBhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAA
    AAAAAtACQABIAAAASAAAAAAAAAABFUxhdmM2My4yNC4xMDAgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAANmF2Y0MBZAAe/+EAGWdkAB6s2UC0
    EmwEQAAAAwBAAAAMg8WLZYABAAZo6+BlLIv9+PgAAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAACfLgAAAAAAAAAGHN0dHMAAAAAAAAA
    AQAAAAEAAAIAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAABAAAAAQAAABRzdHN6AAAAAAAAAy8AAAABAAAAFHN0Y28AAAAAAAAAAQAAA0cAAABi
    dWR0YQAAAFptZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAC1pbHN0AAAAJal0b28AAAAdZGF0YQAAAAEAAAAA
    TGF2ZjYzLjE2LjEwMAAAAAhmcmVlAAADN21kYXQAAAKvBgX//6vcRem95tlIt5Ys2CDZI+7veDI2NCAtIGNvcmUgMTY1IHIzMjIyIGIzNTYw
    NWEgLSBILjI2NC9NUEVHLTQgQVZDIGNvZGVjIC0gQ29weWxlZnQgMjAwMy0yMDI1IC0gaHR0cDovL3d3dy52aWRlb2xhbi5vcmcveDI2NC5o
    dG1sIC0gb3B0aW9uczogY2FiYWM9MSByZWY9MyBkZWJsb2NrPTE6MDowIGFuYWx5c2U9MHgzOjB4MTEzIG1lPWhleCBzdWJtZT03IHBzeT0x
    IHBzeV9yZD0xLjAwOjAuMDAgbWl4ZWRfcmVmPTEgbWVfcmFuZ2U9MTYgY2hyb21hX21lPTEgdHJlbGxpcz0xIDh4OGRjdD0xIGNxbT0wIGRl
    YWR6b25lPTIxLDExIGZhc3RfcHNraXA9MSBjaHJvbWFfcXBfb2Zmc2V0PS0yIHRocmVhZHM9MTIgbG9va2FoZWFkX3RocmVhZHM9MiBzbGlj
    ZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZy
    YW1lcz0zIGJfcHlyYW1pZD0yIGJfYWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5
    aW50PTI1MCBrZXlpbnRfbWluPTI1IHNjZW5lY3V0PTQwIGludHJhX3JlZnJlc2g9MCByY19sb29rYWhlYWQ9NDAgcmM9Y3JmIG1idHJlZT0x
    IGNyZj01MS4wIHFjb21wPTAuNjAgcXBtaW49MCBxcG1heD02OSBxcHN0ZXA9NCBpcF9yYXRpbz0xLjQwIGFxPTE6MS4wMACAAAAAeGWIhABf
    L3wAAAMAAAMAAGKwBQgAgGASEAI4AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
    AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAFRQ==
    """

    /// The same with `-pix_fmt yuv420p10le`.
    static let untagged576TenBitBase64 = """
    AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAMYbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAACgAAQAAAQAAAAAAAAAA
    AAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAkJ0cmFrAAAAXHRr
    aGQAAAADAAAAAAAAAAAAAAABAAAAAAAAACgAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAtAA
    AAJAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAAoAAAAAAABAAAAAAG6bWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAyAAAAAgBVxAAA
    AAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABZW1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5m
    AAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAASVzdGJsAAAAwXN0c2QAAAAAAAAAAQAAALFhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAA
    AAAAAtACQABIAAAASAAAAAAAAAABFUxhdmM2My4yNC4xMDAgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAAN2F2Y0MBbgAe/+EAGmduAB6mzZQL
    QSbARAAAAwAEAAADAMg8WLZYAQAGaOvgZSyL/fr6AAAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAAn5IAAAAAAAAABhzdHRzAAAAAAAA
    AAEAAAABAAACAAAAABxzdHNjAAAAAAAAAAEAAAABAAAAAQAAAAEAAAAUc3RzegAAAAAAAAMxAAAAAQAAABRzdGNvAAAAAAAAAAEAAANIAAAA
    YnVkdGEAAABabWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAtaWxzdAAAACWpdG9vAAAAHWRhdGEAAAABAAAA
    AExhdmY2My4xNi4xMDAAAAAIZnJlZQAAAzltZGF0AAACrwYF//+r3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NSByMzIyMiBiMzU2
    MDVhIC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyNSAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQu
    aHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9
    MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBk
    ZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTEyIGxvb2thaGVhZF90aHJlYWRzPTIgc2xp
    Y2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9jb21wYXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJm
    cmFtZXM9MyBiX3B5cmFtaWQ9MiBiX2FkYXB0PTEgYl9iaWFzPTAgZGlyZWN0PTEgd2VpZ2h0Yj0xIG9wZW5fZ29wPTAgd2VpZ2h0cD0yIGtl
    eWludD0yNTAga2V5aW50X21pbj0yNSBzY2VuZWN1dD00MCBpbnRyYV9yZWZyZXNoPTAgcmNfbG9va2FoZWFkPTQwIHJjPWNyZiBtYnRyZWU9
    MSBjcmY9NTEuMCBxY29tcD0wLjYwIHFwbWluPTAgcXBtYXg9ODEgcXBzdGVwPTQgaXBfcmF0aW89MS40MCBhcT0xOjEuMDAAgAAAAHpliIQA
    I/8lCdEAAAMAAAMAAGhwBLwAgGASEAI4AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
    AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAFRQ==
    """
}
