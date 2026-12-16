import Foundation
import CoreGraphics
import Testing
@testable import AetherEngine

/// AetherPlayer#21: a slow swipe asks for one frame after the next. Each still used to flush and seek
/// back to the keyframe, so a long GOP was decoded again for every step. A still just ahead of the last
/// one now keeps decoding from there, and must come out the same as a fresh seek would give.
struct ScrubForwardContinuationTests {
    @Test("forward step: resume inside the window, repeat on the last frame, seek otherwise",
          .timeLimit(.minutes(3)))
    func decision() {
        let window: Int64 = 100
        #expect(FrameDecodeContext.forwardStep(targetPTS: 150, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: true) == .resume)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 150, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: false) == .resume)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 201, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: true) == .seek)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 95, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: true) == .repeatLast)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 95, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: false) == .seek)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 90, lastPTS: 100, previousPTS: 90,
                                               windowTicks: window, sameSize: true) == .seek)
        #expect(FrameDecodeContext.forwardStep(targetPTS: 100, lastPTS: 100, previousPTS: nil,
                                               windowTicks: window, sameSize: true) == .seek)
        #expect(FrameDecodeContext.forwardStep(targetPTS: .max, lastPTS: -10, previousPTS: nil,
                                               windowTicks: .max, sameSize: true) == .seek)
    }

    @Test("stepping forward resumes the decoder and matches a fresh seek", .timeLimit(.minutes(3)))
    func forwardMatchesFreshSeek() throws {
        let data = try #require(Data(base64Encoded: FrameDecodeContextHardwareTests.previewFixtureBase64,
                                     options: .ignoreUnknownCharacters))
        let context = FrameDecodeContext(reader: DataIOReader(data: data), formatHint: "mp4", allowsHardwareDecode: false)
        defer { context.close() }
        try context.ensureOpen()

        var actual: Double?
        _ = try #require(context.decodeFrame(at: 0.25, mode: .preview, targetWidth: 16, maxSize: nil,
                                             isCancelled: { false }))
        #expect(context.lastForwardStep == .seek)
        _ = try #require(context.decodeFrame(at: 0.5, mode: .preview, targetWidth: 16, maxSize: nil,
                                             isCancelled: { false }))
        #expect(context.lastForwardStep == .resume)
        let stepped = try #require(context.decodeFrame(at: 0.75, mode: .preview, targetWidth: 16, maxSize: nil,
                                                       isCancelled: { false }, reportDecodedTime: { actual = $0 }))
        #expect(context.lastForwardStep == .resume)
        #expect(actual == 0.75)

        // 0.6 lands on the 0.75 frame again: no decode, same image, same reported time.
        actual = nil
        let repeated = context.decodeFrame(at: 0.6, mode: .preview, targetWidth: 16, maxSize: nil,
                                           isCancelled: { false }, reportDecodedTime: { actual = $0 })
        #expect(context.lastForwardStep == .repeatLast)
        #expect(repeated === stepped)
        #expect(actual == 0.75)

        let fresh = FrameDecodeContext(reader: DataIOReader(data: data), formatHint: "mp4", allowsHardwareDecode: false)
        defer { fresh.close() }
        try fresh.ensureOpen()
        let sought = try #require(fresh.decodeFrame(at: 0.75, mode: .preview, targetWidth: 16, maxSize: nil,
                                                    isCancelled: { false }))
        #expect(fresh.lastForwardStep == .seek)
        let steppedData = try #require(stepped.dataProvider?.data)
        let soughtData = try #require(sought.dataProvider?.data)
        #expect(steppedData as Data == soughtData as Data)
    }

    @Test("backwards, another mode, a cancelled decode and a close all seek again", .timeLimit(.minutes(3)))
    func otherwiseSeeks() throws {
        let data = try #require(Data(base64Encoded: FrameDecodeContextHardwareTests.previewFixtureBase64,
                                     options: .ignoreUnknownCharacters))
        let context = FrameDecodeContext(reader: DataIOReader(data: data), formatHint: "mp4", allowsHardwareDecode: false)
        defer { context.close() }
        try context.ensureOpen()

        var actual: Double?
        _ = context.decodeFrame(at: 0.75, mode: .preview, targetWidth: 16, maxSize: nil, isCancelled: { false })
        _ = try #require(context.decodeFrame(at: 0.25, mode: .preview, targetWidth: 16, maxSize: nil,
                                             isCancelled: { false }, reportDecodedTime: { actual = $0 }))
        #expect(context.lastForwardStep == .seek)
        #expect(actual == 0.25)

        _ = context.decodeFrame(at: 0.5, mode: .snapshot, targetWidth: 0,
                                maxSize: CGSize(width: 16, height: 16), isCancelled: { false })
        #expect(context.lastForwardStep == .seek)

        _ = context.decodeFrame(at: 0.5, mode: .preview, targetWidth: 16, maxSize: nil, isCancelled: { false })
        #expect(context.decodeFrame(at: 0.75, mode: .preview, targetWidth: 16, maxSize: nil,
                                    isCancelled: { true }) == nil)
        _ = context.decodeFrame(at: 1.0, mode: .preview, targetWidth: 16, maxSize: nil, isCancelled: { false })
        #expect(context.lastForwardStep == .seek)

        context.close()
        try context.ensureOpen()
        _ = context.decodeFrame(at: 1.25, mode: .preview, targetWidth: 16, maxSize: nil, isCancelled: { false })
        #expect(context.lastForwardStep == .seek)
    }
}
