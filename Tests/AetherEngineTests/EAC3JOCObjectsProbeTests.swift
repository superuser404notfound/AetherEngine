import Testing
import Foundation
@testable import AetherEngine
import AetherLibavformat
import AetherLibavcodec

/// The check for E-AC-3 JOC tracks whose objects Apple's decoder turns into silence, and the `dec3`
/// rewrite that sends such a track to the core decoder instead.
@Suite(.timeLimit(.minutes(3)))
struct EAC3JOCObjectsProbeTests {

    // MARK: Verdict

    @Test("one audible object sample decides for the objects at once")
    func objectsAudibleDecidesAtOnce() {
        var v = EAC3JOCObjectsProbe.Verdict()
        v.note(corePeak: 0.3, objectsPeak: 0)
        v.note(corePeak: 0.3, objectsPeak: 0.0001)
        #expect(v.decision == .objectsAudible)
        v.note(corePeak: 0.3, objectsPeak: 0)
        #expect(v.decision == .objectsAudible)
        #expect(v.framesSeen == 2)
    }

    @Test("silent objects need enough audible core frames, and quiet core frames do not count")
    func silentObjectsNeedAudibleCore() {
        var v = EAC3JOCObjectsProbe.Verdict()
        for _ in 0..<200 { v.note(corePeak: 0.0005, objectsPeak: 0) }
        #expect(v.decision == .pending)
        for _ in 0..<(EAC3JOCObjectsProbe.Verdict.requiredAudibleFrames - 1) {
            v.note(corePeak: 0.2, objectsPeak: 0)
        }
        #expect(v.decision == .pending)
        v.note(corePeak: 0.2, objectsPeak: 0)
        #expect(v.decision == .objectsSilent)
    }

    @Test("a programme that stays quiet ends undecided at the frame budget")
    func quietProgrammeEndsUndecided() {
        var v = EAC3JOCObjectsProbe.Verdict()
        for _ in 0..<EAC3JOCObjectsProbe.Verdict.frameBudget { v.note(corePeak: 0, objectsPeak: 0) }
        guard case .undecided = v.decision else {
            Issue.record("expected undecided, got \(v.decision)")
            return
        }
    }

    // MARK: Serving

    @Test("silent objects serve the init without the extension, and the first form holds")
    func servedFormLatches() throws {
        let probe = EAC3JOCObjectsProbe()
        for _ in 0..<EAC3JOCObjectsProbe.Verdict.requiredAudibleFrames {
            probe.noteForTesting(corePeak: 0.2, objectsPeak: 0)
        }
        let initData = Self.initSegment(dec3: [0x18, 0x00, 0x20, 0x0F, 0x00, 0x01, 0x10])
        let served = probe.servedInit(initData)
        #expect(served == EAC3SampleEntry.removingJOCExtension(from: initData))
        #expect(probe.servedInit(initData) == served)
    }

    @Test("audible objects serve the init unchanged, and a later silent reading does not flip it")
    func audibleKeepsInit() {
        let probe = EAC3JOCObjectsProbe()
        probe.noteForTesting(corePeak: 0.2, objectsPeak: 0.1)
        let initData = Self.initSegment(dec3: [0x18, 0x00, 0x20, 0x0F, 0x00, 0x01, 0x10])
        #expect(probe.servedInit(initData) == initData)
    }

    // MARK: dec3 rewrite

    @Test("the rewrite drops the two extension bytes and shortens every enclosing box")
    func rewriteShortensBoxes() throws {
        let initData = Self.initSegment(dec3: [0x18, 0x00, 0x20, 0x0F, 0x00, 0x01, 0x10])
        let out = try #require(EAC3SampleEntry.removingJOCExtension(from: initData))
        #expect(out.count == initData.count - 2)
        let boxes = Self.walk([UInt8](out))
        #expect(boxes["dec3"]?.payload == [0x18, 0x00, 0x20, 0x0F, 0x00])
        for name in ["moov", "trak", "mdia", "minf", "stbl", "stsd", "ec-3"] {
            let before = try #require(Self.walk([UInt8](initData))[name]?.size)
            #expect(boxes[name]?.size == before - 2, "\(name)")
        }
        // The top level still adds up to the file.
        #expect(boxes["ftyp"]!.size + boxes["moov"]!.size == out.count)
    }

    @Test("a substream with dependents keeps its chan_loc byte")
    func rewriteKeepsChanLoc() throws {
        // num_dep_sub = 1 in the third substream byte, then the chan_loc byte, then the extension.
        let dec3: [UInt8] = [0x18, 0x00, 0x20, 0x0F, 0x02, 0x80, 0x01, 0x10]
        #expect(EAC3SampleEntry.bytesBeforeExtension(Array(dec3)) == 6)
        let out = try #require(EAC3SampleEntry.removingJOCExtension(from: Self.initSegment(dec3: dec3)))
        #expect(Self.walk([UInt8](out))["dec3"]?.payload == Array(dec3.prefix(6)))
    }

    @Test("no extension, or a file that carries media, is left alone")
    func rewriteRefuses() {
        #expect(EAC3SampleEntry.removingJOCExtension(
            from: Self.initSegment(dec3: [0x18, 0x00, 0x20, 0x0F, 0x00])) == nil)
        var withMedia = Self.initSegment(dec3: [0x18, 0x00, 0x20, 0x0F, 0x00, 0x01, 0x10])
        withMedia.append(contentsOf: Self.box("mdat", [0, 0, 0, 0]))
        #expect(EAC3SampleEntry.removingJOCExtension(from: withMedia) == nil)
    }

    // MARK: Real frames (local only)

    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/user")
    private static let silentObjects = fixtures.appendingPathComponent("joc-objects-silent-dune2.ec3")
    private static let audibleObjects = fixtures.appendingPathComponent("joc-objects-audible-robabank.ec3")
    private static let channelVoices = fixtures.appendingPathComponent("ddp-joc.mp4")

    /// Ten seconds of each title from the Discord report, cut from the engine's own HLS output; they
    /// cannot be committed. Both are 768 kbit/s DD+ JOC 5.1 with the same `dec3`.
    @Test("the reported title decides silent, the other JOC title decides audible",
          .enabled(if: FileManager.default.fileExists(atPath: EAC3JOCObjectsProbeTests.silentObjects.path)
                   && FileManager.default.fileExists(atPath: EAC3JOCObjectsProbeTests.audibleObjects.path)))
    func realFrames() async throws {
        await AtmosDecoderPrimer.shared.ensurePrimed()
        for (url, expected) in [(Self.silentObjects, EAC3JOCObjectsProbe.Decision.objectsSilent),
                                (Self.audibleObjects, .objectsAudible)] {
            let probe = EAC3JOCObjectsProbe()
            for frame in Self.syncFrames(try Data(contentsOf: url)) { probe.feed(frame) }
            let decision = try await Self.decision(of: probe, within: 20)
            if decision == .pending {
                print("[EAC3JOCObjectsProbeTests] no ec+3 decoder here, skipping")
                return
            }
            #expect(decision == expected, "\(url.lastPathComponent)")
        }
    }

    /// Dolby's kit signal (download in `AtmosConfirmationJOCTests`): a voice names one speaker after the other,
    /// so a decode with too few channels misses some of them.
    @Test("objects are heard wherever the core is, on every speaker",
          .enabled(if: FileManager.default.fileExists(atPath: EAC3JOCObjectsProbeTests.channelVoices.path),
                   "drop Dolby's DDP JOC test signal at Fixtures/user/ddp-joc.mp4"))
    func everySpeakerIsHeard() async throws {
        await AtmosDecoderPrimer.shared.ensurePrimed()
        let frames = try Self.eac3Frames(of: Self.channelVoices)
        try #require(!frames.isEmpty)
        let window = EAC3JOCObjectsProbe.Verdict.requiredAudibleFrames
        for start in stride(from: 0, to: frames.count, by: window) {
            guard let peaks = EAC3JOCObjectsProbe.peaksForTesting(Array(frames[start...].prefix(window))) else {
                print("[EAC3JOCObjectsProbeTests] no ec+3 decoder here, skipping")
                return
            }
            guard peaks.core >= EAC3JOCObjectsProbe.Verdict.audibleFloor else { continue }
            #expect(peaks.objects > peaks.core / 4, "frames from \(start)")
        }
    }

    /// The engine's own silent Atmos stream: real JOC whose core is silent too. Nothing there may read
    /// as silent objects, with or without a system decoder (CI has none).
    @Test("a silent JOC programme never reads as silent objects") @MainActor
    func silentProgrammeIsNoFalseAlarm() async throws {
        await AtmosDecoderPrimer.shared.ensurePrimed()
        let probe = EAC3JOCObjectsProbe()
        let frames = try Self.eac3Frames(of: AtmosOutputActivator.silentAtmosStream)
        try #require(!frames.isEmpty)
        var fed = 0
        while fed < EAC3JOCObjectsProbe.Verdict.frameBudget {
            for frame in frames { probe.feed(frame) }
            fed += frames.count
        }
        #expect(try await Self.decision(of: probe, within: 20) != .objectsSilent)
    }

    // MARK: Helpers

    /// Polls without blocking the test's thread; nudges the probe so a backlog decodes once the
    /// decoder opens.
    static func decision(of probe: EAC3JOCObjectsProbe, within seconds: Double) async throws -> EAC3JOCObjectsProbe.Decision {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let d = probe.decision
            if d != .pending { return d }
            probe.nudgeForTesting()
            try await Task.sleep(for: .milliseconds(50))
        }
        return probe.decision
    }

    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let size = UInt32(8 + payload.count)
        return [UInt8(size >> 24), UInt8((size >> 16) & 0xFF), UInt8((size >> 8) & 0xFF), UInt8(size & 0xFF)]
            + Array(type.utf8) + payload
    }

    /// ftyp + a moov whose one track carries an `ec-3` sample entry with the given `dec3` payload.
    static func initSegment(dec3: [UInt8]) -> Data {
        let ec3 = box("ec-3", [UInt8](repeating: 0, count: 6) + [0, 1] + [UInt8](repeating: 0, count: 8)
                      + [0, 6, 0, 16, 0, 0, 0, 0, 0xBB, 0x80, 0, 0] + box("dec3", dec3))
        let stsd = box("stsd", [0, 0, 0, 0, 0, 0, 0, 1] + ec3)
        let stbl = box("stbl", stsd + box("stts", [0, 0, 0, 0, 0, 0, 0, 0]))
        let moov = box("moov", box("mvhd", [UInt8](repeating: 0, count: 100))
                       + box("trak", box("mdia", box("minf", stbl))))
        return Data(box("ftyp", Array("iso6".utf8) + [0, 0, 0, 0]) + moov)
    }

    /// The first box of each type, found through the same containers the rewrite walks.
    static func walk(_ b: [UInt8]) -> [String: (size: Int, payload: [UInt8])] {
        var found: [String: (size: Int, payload: [UInt8])] = [:]
        func visit(_ start: Int, _ end: Int) {
            var o = start
            while o + 8 <= end {
                let size = Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
                guard size >= 8, o + size <= end else { return }
                let type = String(decoding: b[(o + 4)..<(o + 8)], as: UTF8.self)
                if found[type] == nil { found[type] = (size, Array(b[(o + 8)..<(o + size)])) }
                switch type {
                case "moov", "trak", "mdia", "minf", "stbl": visit(o + 8, o + size)
                case "stsd": visit(o + 16, o + size)
                case "ec-3": visit(o + 36, o + size)
                default: break
                }
                o += size
            }
        }
        visit(0, b.count)
        return found
    }

    static func eac3Frames(of url: URL) throws -> [[UInt8]] {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: url)
        var frames: [[UInt8]] = []
        while let packet = try demuxer.readPacket() {
            defer { var p: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&p) }
            guard demuxer.stream(at: packet.pointee.stream_index)?.pointee.codecpar?.pointee.codec_id == AV_CODEC_ID_EAC3,
                  let data = packet.pointee.data else { continue }
            frames.append(Array(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))))
        }
        return frames
    }

    static func syncFrames(_ data: Data) -> [[UInt8]] {
        let b = [UInt8](data)
        var frames: [[UInt8]] = []
        var i = 0
        while i + 4 < b.count {
            guard b[i] == 0x0B, b[i + 1] == 0x77 else { i += 1; continue }
            let bytes = (((Int(b[i + 2]) & 0x07) << 8 | Int(b[i + 3])) + 1) * 2
            frames.append(Array(b[i..<min(b.count, i + bytes)]))
            i += bytes
        }
        return frames
    }
}
