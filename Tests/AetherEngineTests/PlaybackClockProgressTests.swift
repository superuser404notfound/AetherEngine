import Testing
@testable import AetherEngine

/// AE#1400: `progress` was declared, reset and documented, but nothing ever wrote it.
@Suite("Playback progress")
@MainActor
struct PlaybackClockProgressTests {

    @Test("on demand it is currentTime over duration, clamped, and 0 without a duration")
    func onDemand() throws {
        let engine = try AetherEngine()
        engine.clock.currentTime = 15
        #expect(engine.progress == 0)
        engine.duration = 60
        #expect(engine.progress == 0.25)
        engine.clock.currentTime = 45
        #expect(engine.progress == 0.75)
        engine.clock.currentTime = 61
        #expect(engine.progress == 1)
        engine.duration = .nan
        #expect(engine.progress == 0)
        engine.duration = 60
        engine.stop()
        #expect(engine.progress == 0)
    }

    @Test("on live it is the place in the DVR window, and 0 without one")
    func live() throws {
        let engine = try AetherEngine()
        engine.isLive = true
        engine.duration = 100
        engine.clock.currentTime = 50
        #expect(engine.progress == 0)
        engine.clock.seekableLiveRange = 20...60
        #expect(engine.progress == 0.75)
        engine.clock.seekableLiveRange = nil
        #expect(engine.progress == 0)
    }

    @Test("a subscriber gets each change once")
    func publishesChangesOnly() {
        let clock = PlaybackClock()
        var values: [Float] = []
        let subscription = clock.$progress.sink { values.append($0) }
        defer { subscription.cancel() }
        clock.titleSeconds = 100
        clock.currentTime = 50
        clock.currentTime = 50
        clock.currentTime = 100
        #expect(values == [0, 0.5, 1])
    }
}
