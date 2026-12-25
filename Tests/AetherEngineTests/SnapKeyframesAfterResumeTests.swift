import Foundation
import Testing
@testable import AetherEngine

/// Matroska reads its Cues in the demuxer's first reposition, and on a resume that is the load's own. The
/// keyframe list a seek snaps to (`SWKeyframeSnap`) was read beside it, and both take the demuxer's access
/// lock: when the list got it first, it held the keyframes the open had read (one, on a real film) and
/// was not read again before the first landing, so the first far seek decoded up to a whole GOP.
@Suite("The keyframe list of a resumed AV1 session", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct SnapKeyframesAfterResumeTests {

    /// Lets the reposition stand-in see the host it belongs to.
    @MainActor
    private final class HostBox {
        weak var host: SoftwarePlaybackHost?
        var listCount: Int { host?.snapKeyframeCountForTesting ?? 0 }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @Test("A resume reads the list after the reposition that loads the Cues, whichever would win the lock")
    func resumeReadsTheWholeList() async throws {
        let box = HostBox()
        // Forces the order that lost: a list read beside the reposition is let in first. With the list read
        // after it nothing comes, and the reposition goes on after a second.
        let host = SoftwarePlaybackHost(reposition: { dem, target, budget, queue, superseded in
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while await box.listCount == 0, ContinuousClock.now < deadline {
                do { try await Task.sleep(nanoseconds: 5_000_000) } catch { break }
            }
            return await dem.seekBounded(to: target, timeout: budget, on: queue, isSuperseded: superseded)
        })
        defer { host.stop() }
        box.host = host

        let dem = Demuxer()
        try dem.open(reader: DataIOReader(data: AV1KeyframeClipFixture.data()), formatHint: "matroska")
        // The open must leave the Cues unread, or the order would not matter and the test would prove nothing.
        #expect(dem.indexedKeyframes(streamIndex: dem.videoStreamIndex).count < AV1KeyframeClipFixture.keyframeCount)

        try await host.load(demuxer: dem, startPosition: 20, audioSourceStreamIndex: nil)
        try await waitFor { host.snapKeyframeCountForTesting == AV1KeyframeClipFixture.keyframeCount }
        #expect(host.snapKeyframeCountForTesting == AV1KeyframeClipFixture.keyframeCount)
    }

    @Test("A start from zero still reads the list once, with the keyframes the open found")
    func startFromZeroReadsTheList() async throws {
        let host = SoftwarePlaybackHost()
        defer { host.stop() }
        let dem = Demuxer()
        try dem.open(reader: DataIOReader(data: AV1KeyframeClipFixture.data()), formatHint: "matroska")
        try await host.load(demuxer: dem, startPosition: nil, audioSourceStreamIndex: nil)
        try await waitFor { host.snapKeyframeCountForTesting > 0 }
        #expect(host.snapKeyframeCountForTesting > 0)
    }
}
