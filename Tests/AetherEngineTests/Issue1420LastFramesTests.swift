import Combine
import Foundation
import Testing
@testable import AetherEngine

/// AE#1420: without sound the software path reported the end while the decoder's last frames were not shown.
@Suite("Software on demand: the last frames play out", .timeLimit(.minutes(3)))
struct Issue1420LastFramesTests {

    @Test("the wait ends on the last frame, on a clock that stands, and never runs past its bound")
    func waitEnds() {
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        func at(_ seconds: Double) -> DispatchTime { DispatchTime(uptimeNanoseconds: 1_000_000_000 + UInt64(seconds * 1e9)) }

        let tail = EndOfMediaTail(lastFrameSeconds: 10, clockSeconds: 9, now: start)
        #expect(tail.isStillPlaying(clockSeconds: 9.5, now: at(1.9)))
        #expect(tail.isStillPlaying(clockSeconds: 9.5, now: at(3.8)))
        #expect(!tail.isStillPlaying(clockSeconds: 9.5, now: at(3.95)), "the clock stands")
        tail.resumed(now: at(60))
        #expect(tail.isStillPlaying(clockSeconds: 9.5, now: at(60.1)))
        #expect(!tail.isStillPlaying(clockSeconds: 10, now: at(60.2)))

        let broken = EndOfMediaTail(lastFrameSeconds: 90_000, clockSeconds: 9, now: start)
        #expect(!broken.isStillPlaying(clockSeconds: 14, now: start))
        #expect(!EndOfMediaTail(lastFrameSeconds: 10, clockSeconds: .nan, now: start)
            .isStillPlaying(clockSeconds: .nan, now: start))
    }

    /// 4 fps, 12 s, no audio track: the last frame is due at 11.75 s.
    @MainActor
    @Test("a file without sound ends on its last frame")
    func silentFileReachesItsLastFrame() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        let data = OneSecondGOPFixture.data
        try await engine.load(source: .custom(ProbeRecordingReader(data: data), formatHint: "mp4"),
                              startPosition: 8, options: LoadOptions(preferredDecodePath: .software))
        // Read at the moment of the end: a later timer tick would hide a position that is still old there.
        var positionAtEnd: Double?
        let watch = engine.$state.sink { if $0 == .ended, positionAtEnd == nil { positionAtEnd = engine.currentTime } }
        defer { watch.cancel() }
        try await waitFor { engine.state == .ended || engine.errorInfo != nil }
        #expect(engine.errorInfo == nil)
        #expect(try #require(positionAtEnd) >= 11.75)
    }
}
