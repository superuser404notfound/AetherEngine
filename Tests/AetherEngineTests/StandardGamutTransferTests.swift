import CoreVideo
import Foundation
import Testing
import AetherLibavutil
@testable import AetherEngine

/// AE#1263: an x264 Blu-ray encode that tags BT.709 primaries and matrix but no transfer reached
/// AVPlayer without a curve, and QuickTime drew it hotter (median luma 117 against 105 tagged).
@Suite(.timeLimit(.minutes(3)))
struct StandardGamutTransferTests {

    private func described(
        _ primaries: AVColorPrimaries = AVCOL_PRI_UNSPECIFIED,
        _ transfer: AVColorTransferCharacteristic = AVCOL_TRC_UNSPECIFIED,
        _ matrix: AVColorSpace = AVCOL_SPC_UNSPECIFIED,
        _ range: AVColorRange = AVCOL_RANGE_UNSPECIFIED
    ) -> ColorDescription {
        ColorDescription(primaries: primaries, transfer: transfer, matrix: matrix, range: range)
    }

    @Test("BT.709 primaries and matrix without a transfer get the BT.709 curve, range kept")
    func bt709GetsItsCurve() throws {
        let guess = try #require(ColorDescription.standardGamutTransferGuess(
            for: described(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709, AVCOL_RANGE_MPEG)))
        #expect(guess == described(AVCOL_PRI_BT709, AVCOL_TRC_BT709, AVCOL_SPC_BT709, AVCOL_RANGE_MPEG))
    }

    @Test("a side left out is read as the system the other side names")
    func missingSideFollowsTheOther() throws {
        #expect(ColorDescription.standardGamutTransferGuess(for: described(AVCOL_PRI_BT709))
                == described(AVCOL_PRI_BT709, AVCOL_TRC_BT709, AVCOL_SPC_BT709))
        #expect(ColorDescription.standardGamutTransferGuess(
            for: described(AVCOL_PRI_UNSPECIFIED, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709))
                == described(AVCOL_PRI_BT709, AVCOL_TRC_BT709, AVCOL_SPC_BT709))
        #expect(ColorDescription.standardGamutTransferGuess(for: described(AVCOL_PRI_BT470BG))
                == described(AVCOL_PRI_BT470BG, AVCOL_TRC_SMPTE170M, AVCOL_SPC_BT470BG))
    }

    @Test("a BT.601 system gets the BT.601 curve, which CoreVideo names BT.709")
    func bt601GetsItsCurve() throws {
        let guess = try #require(ColorDescription.standardGamutTransferGuess(
            for: described(AVCOL_PRI_SMPTE170M, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_SMPTE170M)))
        #expect(guess.transfer == AVCOL_TRC_SMPTE170M)
        #expect(ColorAttachments.presented(guess).transfer == kCVImageBufferTransferFunction_ITU_R_709_2)
    }

    @Test("a declared transfer, BT.2020, another system or no tags at all are left alone")
    func everythingElseIsLeftAlone() {
        #expect(ColorDescription.standardGamutTransferGuess(
            for: described(AVCOL_PRI_BT709, AVCOL_TRC_BT709, AVCOL_SPC_BT709)) == nil)
        #expect(ColorDescription.standardGamutTransferGuess(
            for: described(AVCOL_PRI_BT709, AVCOL_TRC_GAMMA22, AVCOL_SPC_BT709)) == nil)
        #expect(ColorDescription.standardGamutTransferGuess(
            for: described(AVCOL_PRI_BT2020, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT2020_NCL)) == nil)
        #expect(ColorDescription.standardGamutTransferGuess(
            for: described(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT2020_NCL)) == nil)
        #expect(ColorDescription.standardGamutTransferGuess(
            for: described(AVCOL_PRI_SMPTE432)) == nil)
        #expect(ColorDescription.standardGamutTransferGuess(for: .unspecified) == nil)
    }

    @Test("the demuxer writes the BT.709 curve into codecpar on a real open")
    func demuxerMarksTheStream() throws {
        let data = try #require(Data(base64Encoded: Self.hd709NoTransferBase64, options: .ignoreUnknownCharacters))
        let color = try ProbeTestFixtures.withFile(data) { url in
            let demuxer = Demuxer()
            defer { demuxer.close() }
            try demuxer.open(url: url, profile: .playback)
            return try #require(demuxer.withStream(at: demuxer.videoStreamIndex) { stream in
                stream.pointee.codecpar.map { ColorDescription(codecpar: $0) }
            } ?? nil)
        }
        #expect(color.primaries == AVCOL_PRI_BT709)
        #expect(color.transfer == AVCOL_TRC_BT709)
        #expect(color.matrix == AVCOL_SPC_BT709)
    }

    /// `ffmpeg -f lavfi -i color=c=gray:size=1280x720 -frames:v 1 -c:v libx264 -crf 51 -pix_fmt yuv420p
    /// -x264-params colorprim=bt709:colormatrix=bt709`
    static let hd709NoTransferBase64 = """
    AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAA7ptZGF0AAACrwYF//+r3EXpvebZSLeWLNgg2SPu73gyNjQgLSBj
    b3JlIDE2NSByMzIyMiBiMzU2MDVhIC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyNSAtIGh0dHA6Ly93d3cu
    dmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBt
    ZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9
    MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTEyIGxvb2th
    aGVhZF90aHJlYWRzPTIgc2xpY2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9jb21wYXQ9MCBjb25z
    dHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9MyBiX3B5cmFtaWQ9MiBiX2FkYXB0PTEgYl9iaWFzPTAgZGlyZWN0PTEgd2VpZ2h0Yj0xIG9wZW5f
    Z29wPTAgd2VpZ2h0cD0yIGtleWludD0yNTAga2V5aW50X21pbj0yNSBzY2VuZWN1dD00MCBpbnRyYV9yZWZyZXNoPTAgcmNfbG9va2FoZWFk
    PTQwIHJjPWNyZiBtYnRyZWU9MSBjcmY9NTEuMCBxY29tcD0wLjYwIHFwbWluPTAgcXBtYXg9NjkgcXBzdGVwPTQgaXBfcmF0aW89MS40MCBh
    cT0xOjEuMDAAgAAAAPtliIQAXy98AAADAAADAAADAAQdAAADAygAAAQLAAAGIgAACnAAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMA
    AAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMA
    AAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMA
    AAMAAAMAAAMAAAMAAAMAAAMAAAMDSwAAAxptb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAAPoAAAAKAABAAABAAAAAAAAAAAAAAAAAQAAAAAA
    AAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAACRHRyYWsAAABcdGtoZAAAAAMAAAAA
    AAAAAAAAAAEAAAAAAAAAKAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAFAAAAAtAAAAAAACRl
    ZHRzAAAAHGVsc3QAAAAAAAAAAQAAACgAAAAAAAEAAAAAAbxtZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAADIAAAACAFXEAAAAAAAtaGRscgAA
    AAAAAAAAdmlkZQAAAAAAAAAAAAAAAFZpZGVvSGFuZGxlcgAAAAFnbWluZgAAABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAA
    AAAAAAABAAAADHVybCAAAAABAAABJ3N0YmwAAADDc3RzZAAAAAAAAAABAAAAs2F2YzEAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAFAALQAEgA
    AABIAAAAAAAAAAEVTGF2YzYzLjI0LjEwMCBsaWJ4MjY0AAAAAAAAAAAAAAAY//8AAAA5YXZjQwFkAB//4QAcZ2QAH6zZQFAFuwFqAgQCgAAA
    AwCAAAAZB4wYywEABmjr4GUsi/34+AAAAAAQcGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAALjEAAAAAAAAAAYc3R0cwAAAAAAAAABAAAAAQAA
    AgAAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAEAAAABAAAAFHN0c3oAAAAAAAADsgAAAAEAAAAUc3RjbwAAAAAAAAABAAAAMAAAAGJ1ZHRhAAAA
    Wm1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAG1kaXJhcHBsAAAAAAAAAAAAAAAALWlsc3QAAAAlqXRvbwAAAB1kYXRhAAAAAQAAAABMYXZmNjMu
    MTYuMTAw
    """
}
