import CoreGraphics
import Foundation
import Testing
@testable import AetherEngine

/// Which area a native load declares (AE#1260): the host's own, a survey's answer, or none.
@MainActor
@Suite("Picture area declared by a native load")
struct PictureAreaLoadDeclarationTests {
    private let scope = CGRect(x: 0, y: 132.0 / 1080, width: 1, height: 816.0 / 1080)

    @Test("the host's own area wins over the survey (AE#1260)", .timeLimit(.minutes(3)))
    func hostAreaWins() async throws {
        let engine = try AetherEngine()
        var options = LoadOptions()
        options.declaredPictureArea = scope
        options.declaresDetectedPictureArea = true
        engine.setLoadedOptionsForTesting(options)
        engine.detectedPictureArea = .settled(.fullFrame)
        let area = try await engine.declaredPictureAreaForNativeLoad(isLive: false, demuxer: nil, generation: 0)
        #expect(area == scope)
    }

    @Test("a reload reuses the survey's answer instead of measuring again (AE#1260)", .timeLimit(.minutes(3)))
    func reloadReusesAnswer() async throws {
        let engine = try AetherEngine()
        var options = LoadOptions()
        options.declaresDetectedPictureArea = true
        engine.setLoadedOptionsForTesting(options)
        engine.detectedPictureArea = .settled(PictureArea(rect: scope))
        #expect(try await engine.declaredPictureAreaForNativeLoad(isLive: false, demuxer: nil, generation: 0) == scope)
        engine.detectedPictureArea = .unsettled
        #expect(try await engine.declaredPictureAreaForNativeLoad(isLive: false, demuxer: nil, generation: 0) == nil)
        engine.detectedPictureArea = .settled(.fullFrame)
        #expect(try await engine.declaredPictureAreaForNativeLoad(isLive: false, demuxer: nil, generation: 0) == nil)
    }

    @Test("without the option nothing is surveyed or declared (AE#1260)", .timeLimit(.minutes(3)))
    func offByDefault() async throws {
        let engine = try AetherEngine()
        engine.setLoadedOptionsForTesting(LoadOptions())
        #expect(try await engine.declaredPictureAreaForNativeLoad(isLive: false, demuxer: nil, generation: 0) == nil)
        #expect(engine.detectedPictureArea == nil)
    }

    @Test("live and HDR sources are not surveyed (AE#1260)", .timeLimit(.minutes(3)))
    func skipsWhereNothingCouldBeDeclared() async throws {
        let engine = try AetherEngine()
        var options = LoadOptions()
        options.declaresDetectedPictureArea = true
        engine.setLoadedOptionsForTesting(options)
        #expect(try await engine.declaredPictureAreaForNativeLoad(isLive: true, demuxer: nil, generation: 0) == nil)
        engine.sourceVideoFormat = .hdr10
        #expect(try await engine.declaredPictureAreaForNativeLoad(isLive: false, demuxer: nil, generation: 0) == nil)
        #expect(engine.detectedPictureArea == nil)
    }
}
