import Combine
import Foundation
import Testing
@testable import AetherEngine

/// A Matroska source's attachments are read after the first frame on a second reader, so the fonts no
/// longer sit in front of the startup (AE#1129). The session's own open passes over them; where a
/// second reader is not possible, the open reads them as before.
@Suite(.timeLimit(.minutes(3)))
struct AttachmentReadPlanTests {

    private func plan(skips: Bool = false, readsAtOpen: Bool = false, isLive: Bool = false,
                      sequential: Bool = false, held: Bool = false, serial: Bool = false,
                      canFork: Bool? = nil) -> AttachmentReadPlan {
        AetherEngine.attachmentReadPlan(
            skips: skips, readsAtOpen: readsAtOpen, isLive: isLive, sequentialOrigin: sequential,
            heldSourceConnection: held, originSerial: serial, customReaderCanFork: canFork)
    }

    @Test("AE#1129: a URL source reads after the first frame")
    func urlSourceReadsLater() {
        #expect(plan() == .afterFirstFrame)
        #expect(plan(canFork: true) == .afterFirstFrame)
        #expect(!plan().readsAtOpen)
    }

    @Test("AE#1129: skipping wins over every other input")
    func skippingWins() {
        #expect(plan(skips: true, readsAtOpen: true, isLive: true, canFork: false) == .skip)
        #expect(!AttachmentReadPlan.skip.readsAtOpen)
    }

    @Test("AE#1129: a source that cannot take a second reader reads at open")
    func noSecondReaderReadsAtOpen() {
        #expect(plan(readsAtOpen: true).readsAtOpen)
        #expect(plan(isLive: true).readsAtOpen)
        #expect(plan(sequential: true).readsAtOpen)
        #expect(plan(held: true).readsAtOpen)
        #expect(plan(serial: true).readsAtOpen)
        #expect(plan(canFork: false).readsAtOpen)
    }

    @Test("AE#1129: only Matroska has attachments the open passed over")
    func onlyMatroska() {
        #expect(AetherEngine.deferredAttachmentReadApplies(plan: .afterFirstFrame, containerFormat: "matroska,webm"))
        #expect(!AetherEngine.deferredAttachmentReadApplies(plan: .afterFirstFrame, containerFormat: "mov,mp4,m4a,3gp,3g2,mj2"))
        #expect(!AetherEngine.deferredAttachmentReadApplies(plan: .afterFirstFrame, containerFormat: nil))
        #expect(!AetherEngine.deferredAttachmentReadApplies(plan: .atOpen(reason: "x"), containerFormat: "matroska,webm"))
        #expect(!AetherEngine.deferredAttachmentReadApplies(plan: .skip, containerFormat: "matroska,webm"))
    }

    @Test("AE#1129: the read waits for the first frame and a buffer cushion")
    func startGate() {
        func may(_ picture: Bool, _ frame: Bool, _ now: Double, _ buffered: Double, _ duration: Double = 600) -> Bool {
            AetherEngine.attachmentReadMayStart(hasPicture: picture, firstFrame: frame, currentTime: now,
                                                bufferedPosition: buffered, duration: duration)
        }
        #expect(!may(true, false, 0, 60))     // no picture yet
        #expect(!may(true, true, 0, 10))      // picture, thin buffer
        #expect(may(true, true, 0, 15))       // picture and the cushion
        #expect(may(true, true, 0, 9.6, 10))  // a short file, all of it buffered
        #expect(may(false, false, 0, 20))     // no picture to wait for
        #expect(!may(false, false, 0, 5))
    }

    @Test("readsContainerAttachmentsAtFirstFrame skips the cushion wait and nothing else")
    func firstFrameOptionSkipsTheCushionWait() {
        #expect(AetherEngine.attachmentCushionWaitNanos(atFirstFrame: false, configured: 10_000_000_000) == 10_000_000_000)
        #expect(AetherEngine.attachmentCushionWaitNanos(atFirstFrame: true, configured: 10_000_000_000) == 0)
        // The plan is unchanged: the session's open still passes over the attachments.
        #expect(plan() == .afterFirstFrame)
        #expect(!LoadOptions().readsContainerAttachmentsAtFirstFrame)
    }

    @Test("AE#1226: a finished read counts the fonts and their bytes")
    func finishedCountsFontsAndBytes() {
        #expect(AetherEngine.finishedAttachmentRead([]) == .finished(fonts: 0, bytes: 0))
        let fonts = [FontAttachment(filename: "a.ttf", mimeType: "font/ttf", data: Data(count: 3)),
                     FontAttachment(filename: "b.otf", mimeType: "font/otf", data: Data(count: 5))]
        #expect(AetherEngine.finishedAttachmentRead(fonts) == .finished(fonts: 2, bytes: 8))
    }

    @Test("AE#1226: one container test for the read and the state")
    func matroskaTest() {
        #expect(AetherEngine.isMatroska(containerFormat: "matroska,webm"))
        #expect(!AetherEngine.isMatroska(containerFormat: "mov,mp4,m4a,3gp,3g2,mj2"))
        #expect(!AetherEngine.isMatroska(containerFormat: nil))
    }

    @Test("AE#1129: the side reader reads the attachments and skips the stream analysis")
    func sideReaderReadsAttachments() throws {
        let profile = DemuxerOpenProfile.attachmentSideReader
        #expect(profile.skipStreamInfo)
        #expect(!profile.skipsAttachments)
        #expect(profile.readerLabel == "attachments")
        let url = try writeAttachmentFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try #require(AetherEngine.readAttachments(
            demuxer: Demuxer(), url: url, reader: nil, formatHint: nil, headers: [:]))
        #expect(result.fonts.map(\.filename) == ["a.ttf", "b.otf"])
        #expect(result.fonts.first?.data == Data("AE1129-FONT-A".utf8))
    }
}

@Suite(.serialized, .timeLimit(.minutes(3)))
@MainActor
struct MatroskaAttachmentsAfterFirstFrameTests {

    @Test("AE#1129: a session gets its fonts after load() returns")
    func fontsArriveAfterTheLoad() async throws {
        let url = try writeAttachmentFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        engine.deferredAttachmentCushionWaitNanos = 0
        _ = try await engine.load(url: url, options: LoadOptions())
        #expect(engine.attachmentReadPlan == .afterFirstFrame)
        // The side read starts at the end of the load and publishes after a hop, so the load returns
        // without the fonts; reading them at open had them here.
        #expect(engine.fontAttachments.isEmpty)
        #expect(engine.attachmentReadState == .pending)
        try await waitFor { !engine.fontAttachments.isEmpty }
        #expect(engine.fontAttachments.map(\.filename) == ["a.ttf", "b.otf"])
        // AE#1226: the state follows the fonts in the same main-actor turn.
        #expect(engine.attachmentReadState == AetherEngine.finishedAttachmentRead(engine.fontAttachments))
    }

    @Test("readsContainerAttachmentsAtFirstFrame: the fonts arrive without the cushion wait")
    func fontsArriveRightAfterTheFirstFrame() async throws {
        let url = try writeAttachmentFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        // The production cushion wait (10 s) stays in place: the option alone must skip it.
        var options = LoadOptions()
        options.readsContainerAttachmentsAtFirstFrame = true
        _ = try await engine.load(url: url, options: options)
        #expect(engine.attachmentReadPlan == .afterFirstFrame)
        #expect(engine.fontAttachments.isEmpty)
        try await waitFor { !engine.fontAttachments.isEmpty }
        #expect(engine.fontAttachments.map(\.filename) == ["a.ttf", "b.otf"])
        // Read off the side read, not timed: a loaded runner took 12 s from load() to the fonts with
        // the wait skipped.
        #expect(engine.lastDeferredAttachmentCushionWaitNanos == 0)
    }

    @Test("AE#1129: readsContainerAttachmentsAtOpen has them when load() returns")
    func readAtOpen() async throws {
        let url = try writeAttachmentFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        var options = LoadOptions()
        options.readsContainerAttachmentsAtOpen = true
        _ = try await engine.load(url: url, options: options)
        #expect(engine.attachmentReadPlan.readsAtOpen)
        #expect(engine.fontAttachments.map(\.filename) == ["a.ttf", "b.otf"])
        #expect(engine.deferredAttachmentTask == nil)
        // AE#1226: final when load() returns.
        guard case .finished(let fonts, let bytes) = engine.attachmentReadState else {
            Issue.record("expected finished, got \(engine.attachmentReadState)")
            return
        }
        #expect(fonts == 2)
        #expect(bytes == engine.fontAttachments.reduce(0) { $0 + $1.data.count })
    }

    @Test("AE#1129: skipsContainerAttachments starts no side read")
    func skippingStartsNothing() async throws {
        let url = try writeAttachmentFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        var options = LoadOptions()
        options.skipsContainerAttachments = true
        _ = try await engine.load(url: url, options: options)
        #expect(engine.attachmentReadPlan == .skip)
        #expect(engine.deferredAttachmentTask == nil)
        #expect(engine.fontAttachments.isEmpty)
        #expect(engine.attachmentReadState == .notApplicable)
    }

    /// Review of AE#1226: a load that fails on one of the exits that never reach the side read must not
    /// leave the state pending, or a host holding its lines would hold them for good.
    @Test("AE#1226: a failed load leaves nothing pending")
    func failedLoadLeavesNothingPending() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ae1226-missing-\(UUID().uuidString).mkv")
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        await #expect(throws: (any Error).self) { _ = try await engine.load(url: url, options: LoadOptions()) }
        #expect(engine.attachmentReadState == .notApplicable)
        #expect(engine.attachmentReadLoadID == nil)
    }

    /// Review of AE#1226: a second load of the same file went `.finished` -> `.notApplicable` ->
    /// `.pending`, and a host that ends its hold on anything but `.pending` let its lines go mid-reload.
    @Test("AE#1226: a reload goes from finished straight to pending")
    func reloadHasNoNotApplicableBlink() async throws {
        let url = try writeAttachmentFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        var options = LoadOptions()
        options.readsContainerAttachmentsAtOpen = true
        _ = try await engine.load(url: url, options: options)
        #expect(engine.attachmentReadState == AetherEngine.finishedAttachmentRead(engine.fontAttachments))
        var seen: [AttachmentReadState] = []
        let sink = engine.$attachmentReadState.dropFirst().sink { seen.append($0) }
        defer { sink.cancel() }
        _ = try await engine.load(url: url, options: options)
        #expect(!seen.contains(.notApplicable), "states: \(seen)")
        #expect(seen.last == AetherEngine.finishedAttachmentRead(engine.fontAttachments))
    }

    /// AE#1226: a file without fonts publishes nothing on `fontAttachments`, so only the state says
    /// the read is over.
    @Test("AE#1226: a Matroska file without fonts reports finished with 0 fonts")
    func noFontsFinishesWithZero() async throws {
        let data = try #require(Data(base64Encoded: Issue234SideReaderSeekAnchorTests.fixtureBase64,
                                     options: .ignoreUnknownCharacters))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ae1226-\(UUID().uuidString).mkv")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        engine.deferredAttachmentCushionWaitNanos = 0
        _ = try await engine.load(url: url, options: LoadOptions())
        #expect(engine.attachmentReadPlan == .afterFirstFrame)
        #expect(engine.attachmentReadState == .pending)
        try await waitFor { engine.attachmentReadState != .pending }
        #expect(engine.attachmentReadState == .finished(fonts: 0, bytes: 0))
        #expect(engine.fontAttachments.isEmpty)
    }

    /// The seam holds the read until the file is gone, so the second open fails while the session
    /// keeps the descriptor it already has.
    @Test("AE#1226: a side read that fails reports failed")
    func failedReadReportsFailed() async throws {
        let url = try writeAttachmentFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        engine.deferredAttachmentCushionWaitNanos = 0
        engine.deferredAttachmentReadDelayNanosForTesting = 500_000_000
        _ = try await engine.load(url: url, options: LoadOptions())
        try await waitFor { engine.deferredAttachmentDemuxer != nil }
        try FileManager.default.removeItem(at: url)
        try await waitFor { engine.attachmentReadState != .pending }
        #expect(engine.attachmentReadState == .failed)
        #expect(engine.fontAttachments.isEmpty)
    }

    /// The seam holds the read after it registered its demuxer, so the stop lands inside the read, and
    /// the finished task is awaited. Two guards keep the fonts out: the stop's `markClosed()` aborts the
    /// open, and the token check drops a read that finished anyway. Without both they are published.
    @Test("AE#1129: a side read that outlives its session publishes nothing")
    func stoppedSessionGetsNothing() async throws {
        let url = try writeAttachmentFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        engine.volume = 0
        engine.deferredAttachmentCushionWaitNanos = 0
        engine.deferredAttachmentReadDelayNanosForTesting = 500_000_000
        _ = try await engine.load(url: url, options: LoadOptions())
        try await waitFor { engine.deferredAttachmentDemuxer != nil }
        let task = try #require(engine.deferredAttachmentTask)
        engine.stop()
        await task.value
        #expect(engine.fontAttachments.isEmpty)
        #expect(engine.deferredAttachmentToken == nil)
        #expect(engine.attachmentReadState == .notApplicable)
    }
}

private func writeAttachmentFixture() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ae1129b-\(UUID().uuidString).mkv")
    try Issue1129AttachmentProbeTests.fixture().write(to: url)
    return url
}
