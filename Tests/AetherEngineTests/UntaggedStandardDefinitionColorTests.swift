import CoreVideo
import Testing
import AetherLibavutil
@testable import AetherEngine

/// An untagged 720x576 MPEG-2 film showed a colour cast against its source (Cb -5.6, Cr -7.3) when read
/// as BT.709. The guess is made once, on the stream's description, so the muxer's `colr`, the
/// VideoToolbox format description, the libavcodec frame backfill and stills all read the same tags.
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

    @Test("an untagged 480-line picture is BT.601 with SMPTE-C primaries")
    func untaggedNTSCIsBT601() throws {
        let guess = try #require(ColorDescription.standardDefinitionGuess(for: .unspecified, width: 720, height: 480))
        #expect(guess == described(AVCOL_PRI_SMPTE170M, AVCOL_TRC_SMPTE170M, AVCOL_SPC_SMPTE170M))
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
}
