import Testing
@testable import AetherEngine

@Suite("A refused seek to the start is asked again just past zero")
struct RefusedStartSeekTests {
    @Test("a playlist that ended under the player, its range collapsed onto the end")
    func collapsedRange() {
        #expect(NativeAVPlayerHost.startWasRefused(finished: false, asked: 0, actual: 53.62, seekableStart: 64.33, seekableEnd: 64.33))
    }

    @Test("the second ask is never taken for another refusal")
    func askedOnce() {
        #expect(!NativeAVPlayerHost.startWasRefused(
            finished: false, asked: NativeAVPlayerHost.startPastRefusalSeconds, actual: 53.62, seekableStart: 64.33, seekableEnd: 64.33))
        #expect(NativeAVPlayerHost.seekCompletionReachedTarget(
            finished: true, actual: NativeAVPlayerHost.startPastRefusalSeconds, target: 0))
    }

    @Test("a landing, a range that starts at zero, a sliding window, another target and a playhead at the start are left alone")
    func leavesTheRest() {
        #expect(!NativeAVPlayerHost.startWasRefused(finished: true, asked: 0, actual: 0, seekableStart: 64.33, seekableEnd: 64.33))
        #expect(!NativeAVPlayerHost.startWasRefused(finished: false, asked: 0, actual: 53.62, seekableStart: 0, seekableEnd: 64.33))
        #expect(!NativeAVPlayerHost.startWasRefused(finished: false, asked: 16.34, actual: 53.62, seekableStart: 64.33, seekableEnd: 64.33))
        #expect(!NativeAVPlayerHost.startWasRefused(finished: false, asked: 0, actual: 0.2, seekableStart: 64.33, seekableEnd: 64.33))
        #expect(!NativeAVPlayerHost.startWasRefused(finished: false, asked: 0, actual: 53.62, seekableStart: 40, seekableEnd: 70))
        #expect(!NativeAVPlayerHost.startWasRefused(finished: false, asked: 0, actual: .nan, seekableStart: 64.33, seekableEnd: 64.33))
    }
}
