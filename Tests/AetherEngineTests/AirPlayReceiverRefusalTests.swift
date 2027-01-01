import AVFoundation
import Foundation
import Testing
@testable import AetherEngine

/// AE#1356: an LG TV refuses out loud, with -11870 on the sender's item, where an Apple TV just never
/// starts. That failure went straight to `.error`, and a receiver that did not start on the media
/// playlist either left the session hanging with no answer at all.
@MainActor
@Suite("A receiver that refuses the stream gets the media playlist, then a verdict (AE#1356)", .timeLimit(.minutes(3)))
struct AirPlayReceiverRefusalTests {

    private func refusal() -> NSError {
        NSError(domain: AVFoundationErrorDomain, code: -11870, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -60034),
        ])
    }

    @Test("only AVFoundation's own -11870 is a receiver's refusal")
    func refusalCode() {
        #expect(AVError.Code.externalPlaybackNotSupportedForAsset.rawValue == -11870)
        #expect(AirPlayPlaylistDecision.isReceiverRefusal(refusal()))
        #expect(!AirPlayPlaylistDecision.isReceiverRefusal(NSError(domain: NSOSStatusErrorDomain, code: -11870)))
        // A server iOS reclaimed says nothing about the receiver (AE#1217).
        #expect(!AirPlayPlaylistDecision.isReceiverRefusal(NSError(domain: NSURLErrorDomain, code: -1004)))
        #expect(!AirPlayPlaylistDecision.isReceiverRefusal(NSError(domain: AVFoundationErrorDomain, code: -11868)))
        #expect(!AirPlayPlaylistDecision.isReceiverRefusal(nil))
    }

    @Test("it is taken over only while the receiver holds a master")
    func routedOnlyWithAMasterOnTheReceiver() {
        let host = NativeAVPlayerHost()
        #expect(host.receiverRefusalRoute(refusal()) == nil)
        host.receiverHoldsMaster = { false }
        #expect(host.receiverRefusalRoute(refusal()) == nil)
        host.receiverHoldsMaster = { true }
        #expect(host.receiverRefusalRoute(refusal()) == .receiverRefusal(code: -11870))
        #expect(host.receiverRefusalRoute(NSError(domain: NSURLErrorDomain, code: -1004)) == nil)
        #expect(ItemFailureRoute.receiverRefusal(code: -11870).disposition == .absorbed(.displayRejection))
    }

    /// AE#1541: an Apple TV in SDR failed the sender's item with -11868 after a flicker to `.playing`.
    /// That went to the deferred confirmation, the wedge recovery cleared it, and the TV kept its spinner.
    @Test("a display refusal is the receiver's while it holds the master and the clock has not moved",
          arguments: [-11868, -11848])
    func displayRefusalOnTheReceiver(code: Int) {
        let error = NSError(domain: AVFoundationErrorDomain, code: code, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: "CoreMediaErrorDomain", code: -17223),
        ])
        let host = NativeAVPlayerHost()
        host.setMountForTesting(start: 0, clock: 0)
        #expect(host.receiverRefusalRoute(error) == nil, "the display in front of the viewer")
        host.receiverHoldsMaster = { true }
        #expect(host.receiverRefusalRoute(error) == .receiverRefusal(code: code))
        host.markPlayedForTesting()
        #expect(host.receiverRefusalRoute(error) == .receiverRefusal(code: code), "the flicker is no start")
        host.setMountForTesting(start: 300, clock: 0)
        #expect(host.receiverRefusalRoute(error) == .receiverRefusal(code: code), "a receiver that reports 0")
        for tick in 0...6 { host.notePlayedTick(300 + Double(tick) * 0.1, playing: true) }
        #expect(host.receiverRefusalRoute(error) == nil, "it played")
        host.notePlayedTick(100, playing: true)
        #expect(host.receiverRefusalRoute(error) == nil, "a seek back does not undo that")
        #expect(host.positionAfterReceiverRefusal(currentTime: 100) == 100)
        host.setMountForTesting(start: 300, clock: 0)
        host.notePlayedTick(0, playing: true)
        host.notePlayedTick(300, playing: true)
        #expect(host.receiverRefusalRoute(error) == .receiverRefusal(code: code), "a jump is no start")
        host.receiverHoldsMaster = { false }
        #expect(host.receiverRefusalRoute(error) == nil)
        host.receiverHoldsLastPlaylist = { true }
        #expect(host.receiverRefusalRoute(error) == .receiverRefusal(code: code), "the media playlist too")
        #expect(host.receiverRefusalRoute(refusal()) == .receiverRefusal(code: -11870))
    }

    @Test("a malformed playlist behind the same code is no refusal")
    func malformedPlaylistIsNoRefusal() {
        let error = NSError(domain: AVFoundationErrorDomain, code: -11848, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: "CoreMediaErrorDomain", code: -12642),
        ])
        #expect(!AirPlayPlaylistDecision.isReceiverDisplayRefusal(error, clockMoved: false))
    }

    @Test("the media playlist goes in at the resume position, not at the 0 the receiver reported")
    func positionAfterRefusal() {
        let host = NativeAVPlayerHost()
        host.setMountForTesting(start: 300, clock: 0)
        #expect(host.positionAfterReceiverRefusal(currentTime: 0) == 300)
        #expect(host.positionAfterReceiverRefusal(currentTime: 300.2) == 300.2)
        host.setMountForTesting(start: nil, clock: 0)
        #expect(host.positionAfterReceiverRefusal(currentTime: 12) == 12)
    }

    /// The gate spent two masters and a reduced one on a receiver that had already said no.
    @Test("the readiness gate goes to the media playlist without a second master")
    func gateSkipsTheReload() {
        #expect(StartupReadinessGate.nextAction(
            outcome: .dead, attempt: 1, masterAlreadyFellBack: false, hasMediaFallbackURL: true,
            refusedByReceiver: true) == .fallBackToMedia)
        #expect(StartupReadinessGate.nextAction(
            outcome: .dead, attempt: 1, masterAlreadyFellBack: true, hasMediaFallbackURL: true,
            refusedByReceiver: true) == .giveUp)
        // The flicker to .playing latched as ready before the refusal was read.
        #expect(StartupReadinessGate.nextAction(
            outcome: .ready, attempt: 1, masterAlreadyFellBack: false, hasMediaFallbackURL: true,
            refusedByReceiver: true) == .fallBackToMedia)
        #expect(StartupReadinessGate.nextAction(
            outcome: .dead, attempt: 1, masterAlreadyFellBack: false, hasMediaFallbackURL: true) == .reloadMaster)
    }

    @Test("a failed item keeps the code and says it was the receiver")
    func surfacedKind() {
        let info = NativeAVPlayerHost.itemFailureInfo(desc: "x", itemError: refusal())
        #expect(info.kind == .airPlayReceiverRefused)
        #expect(info.underlyingDomain == AVFoundationErrorDomain)
        #expect(info.underlyingCode == -11870)
        let other = NativeAVPlayerHost.itemFailureInfo(
            desc: "x", itemError: NSError(domain: AVFoundationErrorDomain, code: -11800))
        #expect(other.kind == .nativeItemFailed)
    }

    /// AE#1541: a host that loads paused plays once the item is ready. The watch had ended by then, so a
    /// receiver that stayed silent kept its spinner for good.
    @Test("the start watch waits for play instead of ending, on either playlist")
    func watchWaitsForPlay() {
        func waits(_ master: Bool, playing: Bool, background: Bool = false) -> Bool {
            AirPlayPlaylistDecision.startWatchWaits(
                servedMaster: master, mayPlay: playing, backgrounded: background)
        }
        #expect(waits(true, playing: false) && waits(false, playing: false))
        #expect(!waits(true, playing: true) && !waits(false, playing: true))
        #expect(!waits(true, playing: true, background: true))
        #expect(waits(false, playing: true, background: true))
    }

    /// A call right after `play()` pauses the player and leaves the play intent up. Read as a refusal, it
    /// kept the receiver off the HDR master for the rest of the process (AE#1541).
    @Test("a call or Siri is a pause for the start watch, until somebody plays again")
    @MainActor func systemStopHoldsTheWatch() {
        let engine = AetherEngine()
        defer { engine.stop() }
        let host = NativeAVPlayerHost()
        func waits() -> Bool {
            AirPlayPlaylistDecision.startWatchWaits(
                servedMaster: true, mayPlay: engine.airPlayStartWatchMayJudge(host: host), backgrounded: false)
        }
        host.play()
        #expect(!waits())
        host.noteSystemStop()
        #expect(host.transportIntentIsPlaying && waits())
        // The startup gate and the recoveries call the host's play(), not the engine's.
        host.play()
        #expect(!waits())
        engine.noteAudioInterruptionBegan()
        #expect(waits())
        _ = engine.noteAudioInterruptionEnded()
        #expect(!waits())
    }

    /// The fallback itself can be slow, so the media playlist gets longer than the master and a pause
    /// against the play intent does not cut it short.
    @Test("the media playlist is judged by its deadline alone")
    func mediaVerdict() {
        func verdict(_ elapsed: Double, clock: Double = 0, fetched: Bool = false) -> AirPlayPlaylistDecision.ReceiverStart {
            AirPlayPlaylistDecision.mediaReceiverStart(
                elapsed: elapsed, clockAdvanced: clock, receiverFetchedSegment: fetched)
        }
        #expect(verdict(14.75) == .keepWatching)
        #expect(verdict(15) == .refused)
        #expect(verdict(15, clock: 0.5) == .started)
        #expect(verdict(15, fetched: true) == .started)
    }
}
