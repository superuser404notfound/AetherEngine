import Foundation
import Testing
@testable import AetherEngine

/// AE#515 (split out of #493): the label a loopback session takes back from AVFoundation's own parse.
///
/// On macOS `AVPlayer.availableHDRModes` is `API_UNAVAILABLE`, so `supportsDolbyVision` is false on
/// every Mac unless the host asserts it, and `effectiveVideoFormat` clamps a Profile 5 PQ base to
/// `.hdr10`. Measured in #493 with the assertion off, on a 16" XDR: Profile 5 and Profile 8.1 both
/// strobe against Dolby's reference content, so the RPU reaches the pixels with no claim set anywhere
/// and the clamp was moving nothing but the label. The item's own sample entry is the evidence that
/// takes it back, and it is an upgrade rather than a mirror, because the same parse is right about the
/// item and wrong about the panel everywhere the platform can answer for itself.
struct Issue515LoopbackDolbyVisionLabelTests {

    private func upgrade(
        published: VideoFormat,
        source: VideoFormat = .dolbyVision,
        item: VideoFormat = .dolbyVision,
        servesRecord: Bool = false,
        perModeCapabilities: Bool = false
    ) -> VideoFormat? {
        AetherEngine.dolbyVisionLabelUpgrade(
            publishedFormat: published,
            sourceFormat: source,
            itemFormat: item,
            servesComposableRecord: servesRecord,
            perModeCapabilitiesObservable: perModeCapabilities)
    }

    // MARK: - What it takes back

    @Test("AE#515: a clamped Dolby Vision label is upgraded from the item's dvh1 sample entry")
    func clampedDolbyVisionLabelIsUpgraded() {
        #expect(upgrade(published: .hdr10) == .dolbyVision)
    }

    @Test("AE#515: the upgrade lands once, so a label already reading Dolby Vision is not republished")
    func assertedSessionIsLeftAlone() {
        #expect(upgrade(published: .dolbyVision) == nil)
    }

    // MARK: - What the guard keeps out

    /// The clamp is right whenever the display cannot present HDR at all: macOS on an SDR monitor
    /// resolves the same source to `.sdr` through `supportsHDR10 == false`, and on tvOS a panel parked
    /// in SDR gets `.sdr` from `presentedVideoFormat`. Neither is a session whose label lost a Dolby
    /// Vision it was presenting.
    @Test("AE#515: an SDR label is the clamp being right, and stays")
    func sdrLabelStays() {
        #expect(upgrade(published: .sdr) == nil)
    }

    /// The case that rules out mirroring the `loadRemoteHLS` sink into `loadNative`. A Profile 5 master
    /// carries a `dvh1` sample entry on every panel, so an unguarded copy would relabel a tvOS session
    /// on a panel parked in SDR, or on an HDR10-only panel, as Dolby Vision. There the platform has a
    /// per-mode table and the label follows it.
    @Test("AE#515: a platform that can observe its display keeps its own answer")
    func perModeCapabilityPlatformKeepsItsAnswer() {
        #expect(upgrade(published: .hdr10, perModeCapabilities: true) == nil)
    }

    /// An `hvc1` item with no record served (a source served as its base layer, Profile 8.2) is HDR10
    /// on the panel, and the clamp's label stays.
    @Test("AE#515: an hvc1 item without a served record leaves the label where the clamp put it")
    func hvc1ItemWithoutRecordDoesNotUpgrade() {
        #expect(upgrade(published: .hdr10, item: .hdr10) == nil)
    }

    // MARK: - Sodalite#268: the served record as evidence

    /// Profile 8.1, and Profile 7 served as 8.1, report `hvc1` with the record beside it and compose on a
    /// Mac all the same (AE#493). The record in init.mp4 is the engine's own evidence for that.
    @Test("Sodalite#268: an hvc1 item whose init.mp4 carries the record is labelled Dolby Vision on a Mac")
    func servedRecordUpgradesHvc1Item() {
        #expect(upgrade(published: .hdr10, item: .hdr10, servesRecord: true) == .dolbyVision)
    }

    @Test("Sodalite#268: the served record does not relabel tvOS or iOS, where the table answers")
    func servedRecordKeepsPerModePlatforms() {
        #expect(upgrade(published: .hdr10, item: .hdr10, servesRecord: true, perModeCapabilities: true) == nil)
    }

    @Test("Sodalite#268: the served record does not lift an SDR label or a source the probe calls HDR10")
    func servedRecordKeepsTheOtherGuards() {
        #expect(upgrade(published: .sdr, item: .hdr10, servesRecord: true) == nil)
        #expect(upgrade(published: .hdr10, source: .hdr10, item: .hdr10, servesRecord: true) == nil)
        #expect(upgrade(published: .hlg, item: .hlg, servesRecord: true) == nil)
    }

    @Test("Sodalite#268: which served routes count as a composable record")
    func composableRecordRoutes() {
        typealias E = HLSVideoEngine
        #expect(E.servesComposableDolbyVisionRecord(doviConfig: .keep, dvVariant: .profile5))
        #expect(E.servesComposableDolbyVisionRecord(doviConfig: .keep, dvVariant: .profile81))
        #expect(E.servesComposableDolbyVisionRecord(doviConfig: .rewriteToProfile81, dvVariant: .profile7))
        #expect(E.servesComposableDolbyVisionRecord(doviConfig: .rewriteToProfile5, dvVariant: .profile81))
        #expect(!E.servesComposableDolbyVisionRecord(doviConfig: .strip, dvVariant: .profile81))
        #expect(!E.servesComposableDolbyVisionRecord(doviConfig: .strip, dvVariant: .profile82))
        #expect(!E.servesComposableDolbyVisionRecord(doviConfig: .keep, dvVariant: .none))
        #expect(!E.servesComposableDolbyVisionRecord(doviConfig: .keep, dvVariant: .av1Profile101))
    }

    /// The engine's probe and AVFoundation's parse disagreeing is a packaging fault worth seeing in the
    /// log, not a label to publish: a source the probe did not call Dolby Vision has no RPU to compose.
    @Test("AE#515: a source the probe did not call Dolby Vision is not relabelled by the item alone")
    func itemParseAloneDoesNotRelabel() {
        #expect(upgrade(published: .hdr10, source: .hdr10) == nil)
    }

    /// Boundary, deliberately drawn where the measurement stops. A Profile 8.4 HLG base clamps to
    /// `.hlg`, and an HDR10+ payload can upgrade a Profile 8 base to `.hdr10Plus` before the item parse
    /// arrives. Neither was measured on a macOS display, and in practice the order settles it: this
    /// upgrade runs at `readyToPlay`, the T.35 one on the SEI tap during playback, and each blocks the
    /// other by its own guard.
    @Test("AE#515: only the PQ clamp is taken back, the HLG and HDR10+ labels are not")
    func onlyThePQClampIsTakenBack() {
        #expect(upgrade(published: .hlg) == nil)
        #expect(upgrade(published: .hdr10Plus) == nil)
    }
}
