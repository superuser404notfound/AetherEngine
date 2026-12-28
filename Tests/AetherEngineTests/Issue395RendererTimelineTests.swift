import Foundation
import AVFoundation
import CoreMedia
import Testing
@testable import AetherEngine

/// AE#395: a software session hands its renderers stamps relative to a session origin, so an AirPlay
/// receiver that fails past 2^31 samples of 48 kHz never sees a broadcast clock. The source axis above
/// the renderers must not move.
@Suite("AE#395 renderer timeline")
struct Issue395RendererTimelineTests {

    @Test("a source that starts near zero keeps the stamps it always had")
    func ordinarySourceIsUntouched() {
        #expect(RendererTimelinePolicy.origin(firstSourceSeconds: 0) == 0)
        #expect(RendererTimelinePolicy.origin(firstSourceSeconds: 599) == 0)
        #expect(RendererTimelinePolicy.origin(firstSourceSeconds: RendererTimelinePolicy.headroomSeconds) == 0)
        #expect(RendererTimelinePolicy.origin(firstSourceSeconds: .nan) == 0)
        #expect(RendererTimelinePolicy.origin(firstSourceSeconds: -5) == 0)
    }

    @Test("every clock Jos measured on the Belkin starts its renderers well below the 44739 s line")
    func measuredClocksLandBelowTheLine() {
        let line = Double(Int32.max) / 48000
        for first in [40001.970, 50001.970, 59670.451, 59671.841, 95000.0] {
            let origin = RendererTimelinePolicy.origin(firstSourceSeconds: first)
            let start = first - origin
            #expect(start >= RendererTimelinePolicy.headroomSeconds)
            #expect(start < RendererTimelinePolicy.headroomSeconds + 1)
            #expect(start < line)
        }
    }

    @Test("the origin latches once and both directions are inverses")
    func latchesOnceAndRoundTrips() {
        let timeline = RendererTimeline()
        #expect(timeline.origin == nil)
        let first = timeline.rendererTime(forSource: CMTime(seconds: 59670.451, preferredTimescale: 90000))
        #expect(timeline.origin == 48870)
        #expect(abs(first.seconds - 10800.451) < 0.001)

        // A later, earlier and much later stamp all use the same origin.
        for source in [59671.0, 59000.0, 70000.0] {
            let renderer = timeline.rendererTime(forSource: CMTime(seconds: source, preferredTimescale: 90000))
            #expect(abs(renderer.seconds - (source - 48870)) < 0.001)
            #expect(abs(timeline.sourceTime(forRenderer: renderer).seconds - source) < 0.001)
        }
        #expect(timeline.origin == 48870)
    }

    @Test("a read before the first stamp neither latches nor shifts")
    func readBeforeLatchIsIdentity() {
        let timeline = RendererTimeline()
        let t = CMTime(seconds: 12, preferredTimescale: 90000)
        #expect(timeline.sourceTime(forRenderer: t) == t)
        #expect(timeline.origin == nil)
        #expect(timeline.rendererTime(forSource: .invalid) == .invalid)
        #expect(timeline.origin == nil)
    }

    @Test("the clock anchor reads back on the source axis while the synchronizer runs near the origin")
    func audioOutputClockRoundTrips() {
        let output = AudioOutput()
        output.seekClock(to: CMTime(seconds: 59670.451, preferredTimescale: 90000), rate: 0)
        #expect(abs(output.currentTimeSeconds - 59670.451) < 0.01)
        #expect(abs(output.synchronizer.currentTime().seconds - 10800.451) < 0.01)
        let timebaseSeconds = CMTimebaseGetTime(output.sourceTimebase).seconds
        #expect(abs(timebaseSeconds - 59670.451) < 0.01)
        output.stop()
    }

    @Test("an ordinary session's synchronizer still runs on the source PTS")
    func audioOutputOrdinarySessionUnchanged() {
        let output = AudioOutput()
        output.seekClock(to: CMTime(seconds: 12.5, preferredTimescale: 90000), rate: 0)
        #expect(abs(output.synchronizer.currentTime().seconds - 12.5) < 0.01)
        #expect(output.sourceTimebase === output.synchronizer.timebase)
        output.stop()
    }

    @Test("a live start below zero is placed at the headroom; on demand it keeps origin 0")
    func liveStartBelowZeroIsMoved() {
        for first in [-59.9, -14.219, -0.5] {
            let start = first - RendererTimelinePolicy.origin(firstSourceSeconds: first, isLive: true)
            #expect(start >= RendererTimelinePolicy.headroomSeconds)
            #expect(start < RendererTimelinePolicy.headroomSeconds + 1)
            #expect(RendererTimelinePolicy.origin(firstSourceSeconds: first) == 0)
        }
        #expect(RendererTimelinePolicy.origin(firstSourceSeconds: 0, isLive: true) == 0)
        #expect(RendererTimelinePolicy.origin(firstSourceSeconds: 599, isLive: true) == 0)
        #expect(RendererTimelinePolicy.origin(firstSourceSeconds: -.infinity, isLive: true) == 0)
    }

    @Test("a live clock below zero stays positive on the synchronizer, across the wrap and on a rewind behind it")
    func liveClockBelowZeroAcrossTheWrap() throws {
        let output = AudioOutput()
        defer { output.stop() }
        output.timeline.setLive(true)
        output.seekClock(to: CMTime(seconds: -14.219, preferredTimescale: 90000), rate: 0)
        let origin = try #require(output.timeline.origin)
        for source in [-14.219, 0, 5.5, -13] {
            output.seekClock(to: CMTime(seconds: source, preferredTimescale: 90000), rate: 0)
            #expect(abs(output.currentTimeSeconds - source) < 0.01)
            #expect(output.synchronizer.currentTime().seconds > 0)
            #expect(abs(output.synchronizer.currentTime().seconds - (source - origin)) < 0.01)
            #expect(abs(CMTimebaseGetTime(output.sourceTimebase).seconds - source) < 0.01)
        }
    }

    @MainActor
    @Test("the layer's frames cross the wrap on positive, evenly spaced stamps, on the clock's own axis")
    func layerStampsAcrossTheWrap() {
        let output = AudioOutput()
        defer { output.stop() }
        output.timeline.setLive(true)
        let renderer = SampleBufferRenderer()
        renderer.setTimeline(output.timeline)
        output.seekClock(to: CMTime(value: -90000, timescale: 90000), rate: 0)
        let anchor = output.synchronizer.currentTime()
        var previous: CMTime?
        for frame in 0..<50 {
            let source = CMTime(value: CMTimeValue(-90000 + frame * 3600), timescale: 90000)
            let shown = renderer.sampleTiming(pts: source, nextPTS: nil).pts
            #expect(shown.seconds > 0)
            #expect(abs(CMTimeSubtract(shown, anchor).seconds - Double(frame) * 0.04) < 0.001)
            if let previous { #expect(CMTimeSubtract(shown, previous) == CMTime(value: 3600, timescale: 90000)) }
            previous = shown
        }
    }
}
