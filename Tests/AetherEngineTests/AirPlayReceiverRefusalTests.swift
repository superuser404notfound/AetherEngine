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
