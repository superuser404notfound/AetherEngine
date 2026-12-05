import Foundation
import Testing
import AetherLibavformat
import AetherLibavcodec
@testable import AetherEngine

/// AE#1180: `LoadOptions.decryption` decrypts a clear-key CENC MP4 or fragmented MP4 in the demuxer, so
/// both routes get clear samples, and a source loaded without keys fails with a typed error instead of
/// feeding ciphertext to a decoder. The clips are made per test with fresh random keys.
@Suite("AE#1180: clear-key CENC decryption", .serialized, .timeLimit(.minutes(3)))
struct ClearKeyCENCDecryptionTests {

    private static func isRefusal(_ error: any Error) -> Bool {
        if case .encryptedWithoutKey? = error as? DemuxerError { return true }
        if case .encryptedWithoutKey? = error as? AetherEngineError { return true }
        return false
    }

    private static func isWrongKey(_ error: any Error) -> Bool {
        if case .decryptionFailed? = error as? DemuxerError { return true }
        if case .decryptionFailed? = error as? AetherEngineError { return true }
        return false
    }

    private static let wrongKey = Data((0..<16).map { UInt8($0 * 17) })

    // MARK: The keys

    @Test("AE#1180: a key or key ID that is not 16 bytes, or no key at all, is refused")
    func keysAreSixteenBytes() {
        let sixteen = Data(repeating: 1, count: 16)
        let fifteen = Data(repeating: 1, count: 15)
        #expect(ClearKeyDecryption() == nil)
        #expect(ClearKeyDecryption(defaultKey: fifteen) == nil)
        #expect(ClearKeyDecryption(keysByKeyID: [fifteen: sixteen]) == nil)
        #expect(ClearKeyDecryption(keysByKeyID: [sixteen: fifteen]) == nil)
        #expect(ClearKeyDecryption(defaultKey: sixteen, keysByKeyID: [sixteen: fifteen]) == nil)
        #expect(ClearKeyDecryption(defaultKey: sixteen) != nil)
        #expect(ClearKeyDecryption(keysByKeyID: [sixteen: sixteen]) != nil)
    }

    @Test("AE#1180: no description of the keys or of the options carries a key's bytes")
    func keysAreNeverDescribed() throws {
        let key = Data((0..<16).map { UInt8(0xA0 + $0) })
        let keyID = Data((0..<16).map { UInt8(0x10 + $0) })
        let keys = try #require(ClearKeyDecryption(defaultKey: key, keysByKeyID: [keyID: key]))
        let options = LoadOptions(decryption: keys)
        var dumped = ""
        dump(options, to: &dumped)
        let texts = [keys.description, keys.debugDescription, String(describing: keys),
                     String(reflecting: keys), String(describing: options), String(reflecting: options), dumped]
        let hex = EncryptedMP4Fixture.hex(key)
        for text in texts {
            #expect(!text.lowercased().contains(hex))
            #expect(!text.contains("160, 161"))   // the bytes as a decimal array
        }
        #expect(keys.description == "ClearKeyDecryption(defaultKey: set, keyIDs: 1)")
    }

    @Test("AE#1180: the keys name the session, so a reload that changes them is refused")
    func changingKeysNeedsALoad() throws {
        let base = LoadOptions()
        var keyed = base
        keyed.decryption = try #require(ClearKeyDecryption(defaultKey: Data(repeating: 7, count: 16)))
        #expect(SessionOptionCorrection.refusedFields(from: base, to: keyed) == ["decryption"])
        #expect(SessionOptionCorrection.loadIdentityFields.contains("decryption"))
    }

    // MARK: The demuxer

    @Test("AE#1180: without keys the open refuses an encrypted MP4", arguments: [false, true])
    func openRefusesWithoutKey(fragmented: Bool) throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: fragmented, from: fragmented ? .nativeVideo : .videoAndAudio)
        let demuxer = Demuxer()
        defer { demuxer.close() }
        #expect {
            try demuxer.open(reader: DataIOReader(data: clip.data), formatHint: "mp4")
        } throws: { Self.isRefusal($0) }
    }

    @Test("AE#1180: with the default key or the key by its ID, every sample comes out as the clear source's",
          arguments: [(false, false), (false, true), (true, false), (true, true)])
    func decryptedSamplesMatchTheClearSource(fragmented: Bool, byKeyID: Bool) throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: fragmented, from: fragmented ? .nativeVideo : .videoAndAudio)
        let keys = try #require(byKeyID
            ? ClearKeyDecryption(keysByKeyID: [clip.keyID: clip.key])
            : ClearKeyDecryption(defaultKey: clip.key))
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: clip.data), formatHint: "mp4",
                         profile: DemuxerOpenProfile.playback.withDecryption(keys))
        let decrypted = try EncryptedMP4Fixture.payloads(of: demuxer)
        let reference = Demuxer()
        defer { reference.close() }
        try reference.open(reader: DataIOReader(data: clip.clear), formatHint: "mp4")
        let clear = try EncryptedMP4Fixture.payloads(of: reference)
        #expect(clear.count == (fragmented ? 1 : 3))
        #expect(decrypted.count == clear.count)
        for (stream, payloads) in clear {
            #expect(decrypted[stream] == payloads, "stream \(stream) differs from the clear source")
        }
    }

    @Test("AE#1180: a wrong key of the right length, or a key ID the source does not use, is refused at open",
          arguments: [(false, false), (false, true), (true, false), (true, true)])
    func openRefusesAWrongKey(fragmented: Bool, byKeyID: Bool) throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: fragmented, from: fragmented ? .nativeVideo : .videoAndAudio)
        // By key ID: the right key under a key ID the file does not name, with no default to fall back on.
        let keys = try #require(byKeyID
            ? ClearKeyDecryption(keysByKeyID: [Self.wrongKey: clip.key])
            : ClearKeyDecryption(defaultKey: Self.wrongKey))
        let demuxer = Demuxer()
        defer { demuxer.close() }
        #expect {
            try demuxer.open(reader: DataIOReader(data: clip.data), formatHint: "mp4",
                             profile: DemuxerOpenProfile.playback.withDecryption(keys))
        } throws: { Self.isWrongKey($0) }
    }

    @Test("AE#1180: keys given for a clear source change nothing", arguments: [false, true])
    func keysOnAClearSourceAreHarmless(fragmented: Bool) throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: fragmented, from: .nativeVideo)
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: clip.clear), formatHint: "mp4",
                         profile: DemuxerOpenProfile.playback.withDecryption(ClearKeyDecryption(defaultKey: clip.key)))
        #expect(try EncryptedMP4Fixture.payloads(of: demuxer).values.allSatisfy { !$0.isEmpty })
    }

    @Test("AE#1180: an open that skips the check still never hands out an encrypted sample")
    func readGuardCoversEveryOpen() throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: false)
        let demuxer = Demuxer()
        defer { demuxer.close() }
        // The side readers skip the stream analysis, and with it the open-time check.
        try demuxer.open(reader: DataIOReader(data: clip.data), formatHint: "mp4",
                         profile: .subtitleSideDemuxer(callerProbesize: nil, callerMaxAnalyzeDuration: nil))
        #expect { _ = try demuxer.readPacket() } throws: { Self.isRefusal($0) }
    }

    @Test("AE#1180 review: a side reader opened with the session's keys reads clear samples")
    func sideReaderWithKeysReads() throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: false)
        let keys = try #require(ClearKeyDecryption(defaultKey: clip.key))
        let demuxer = Demuxer()
        defer { demuxer.close() }
        // The embedded subtitle readers pace on the video stream, so they read encrypted samples too.
        try demuxer.open(reader: DataIOReader(data: clip.data), formatHint: "mp4",
                         profile: DemuxerOpenProfile.subtitleSideDemuxer(callerProbesize: nil, callerMaxAnalyzeDuration: nil)
                            .withDecryption(keys))
        #expect(try EncryptedMP4Fixture.payloads(of: demuxer).values.allSatisfy { !$0.isEmpty })
    }

    @Test("AE#1180 review: the key check runs once per load, not on the readers that reopen the source")
    func keyCheckRunsOncePerLoad() {
        let keys = ClearKeyDecryption(defaultKey: Data(repeating: 7, count: 16))
        #expect(DemuxerOpenProfile.playback.withDecryption(keys).checksDecryptionKey)
        #expect(!DemuxerOpenProfile.restartReopen.withDecryption(keys).checksDecryptionKey)
        #expect(!DemuxerOpenProfile.stillExtraction.withDecryption(keys).checksDecryptionKey)
        #expect(!DemuxerOpenProfile.iFrameSideDemuxer.withDecryption(keys).checksDecryptionKey)
    }

    @Test("AE#1180 review: swDecodeProbe takes the keys from its options")
    func swDecodeProbeTakesTheKeys() throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: false)
        #expect { _ = try AetherEngine.swDecodeProbe(data: clip.data, formatHint: "mp4") } throws: {
            Self.isRefusal($0)
        }
        let keys = try #require(ClearKeyDecryption(defaultKey: clip.key))
        let result = try AetherEngine.swDecodeProbe(data: clip.data, formatHint: "mp4",
                                                    options: LoadOptions(decryption: keys))
        #expect(result.framesDecoded > 0)
    }

    // MARK: A clear lead

    @Test("AE#1180: a clear lead without keys is refused with encryptedWithoutKey, at open or at the first encrypted read")
    func clearLeadRefusesAtTheFirstEncryptedSample() throws {
        let clip = try EncryptedMP4Fixture.makeWithClearLead()
        let demuxer = Demuxer()
        defer { demuxer.close() }
        // Where it lands depends on how far the open reads ahead (the #409 timestamp repair samples a few
        // packets), so either is right as long as the error is the typed one and no ciphertext comes out.
        #expect {
            try demuxer.open(reader: DataIOReader(data: clip.data), formatHint: "mp4")
            _ = try EncryptedMP4Fixture.payloads(of: demuxer)
        } throws: { Self.isRefusal($0) }
    }

    @Test("AE#1180: with the key, the spliced clear-lead clip reads clear throughout")
    func clearLeadFixtureDecryptsWithTheKey() throws {
        let clip = try EncryptedMP4Fixture.makeWithClearLead()
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: clip.data), formatHint: "mp4",
                         profile: DemuxerOpenProfile.playback.withDecryption(ClearKeyDecryption(defaultKey: clip.key)))
        let clear = Demuxer()
        defer { clear.close() }
        try clear.open(reader: DataIOReader(data: clip.clear), formatHint: "mp4")
        let decrypted = try #require(EncryptedMP4Fixture.payloads(of: demuxer)[0])
        let reference = try #require(EncryptedMP4Fixture.payloads(of: clear)[0])
        #expect(decrypted.count == reference.count * 3)
        #expect(Array(decrypted.suffix(reference.count)) == reference, "the encrypted pass decrypts to the clear samples")
    }

    @Test("AE#1180: a key ID that first shows up after a clear lead fails the read with decryptionFailed")
    func clearLeadMissingKeyIDFails() throws {
        let clip = try EncryptedMP4Fixture.makeWithClearLead()
        let keys = try #require(ClearKeyDecryption(keysByKeyID: [Self.wrongKey: clip.key]))
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: clip.data), formatHint: "mp4",
                         profile: DemuxerOpenProfile.playback.withDecryption(keys))
        #expect { _ = try EncryptedMP4Fixture.payloads(of: demuxer) } throws: { Self.isWrongKey($0) }
    }

    @Test("AE#1180: the error kind of a mid-session read follows the demuxer's refusal")
    func decryptionKindOfReadErrors() {
        #expect(PlaybackErrorKind.decryptionKind(of: DemuxerError.encryptedWithoutKey) == .encryptedWithoutKey)
        #expect(PlaybackErrorKind.decryptionKind(of: DemuxerError.decryptionFailed) == .decryptionFailed)
        #expect(PlaybackErrorKind.decryptionKind(of: DemuxerError.readFailed(code: -5)) == nil)
        let byID = ClearKeyDecryption(keysByKeyID: [Self.wrongKey: Self.wrongKey])
        let withDefault = ClearKeyDecryption(defaultKey: Self.wrongKey, keysByKeyID: [Self.wrongKey: Self.wrongKey])
        #expect(Demuxer.isMissingKeyID(code: -1, ioError: 0, decryption: byID))
        #expect(!Demuxer.isMissingKeyID(code: -1, ioError: 0, decryption: withDefault))
        #expect(!Demuxer.isMissingKeyID(code: -1, ioError: 0, decryption: nil))
        #expect(!Demuxer.isMissingKeyID(code: -5, ioError: 0, decryption: byID))
        // A reader's -1 (deadline, byte budget, close) sets pb->error. That is a read failure with its
        // revive, never a wrong key.
        #expect(!Demuxer.isMissingKeyID(code: -1, ioError: -1, decryption: byID))
    }

    @MainActor
    @Test("AE#1180: a clear lead played without keys ends in encryptedWithoutKey on both routes, never a generic failure",
          arguments: [DecodePath.automatic, .software])
    func clearLeadSurfacesTheTypedKind(path: DecodePath) async throws {
        let clip = try EncryptedMP4Fixture.makeWithClearLead()
        let url = try clip.writeToTemporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions()
        options.preferredDecodePath = path
        // The 24 s clear lead outlasts the open's read-ahead, so the open checks pass. The software reader
        // meets the encrypted part once playback reaches 24 s. The native pump reads ahead and can meet it
        // while the session is still starting, under a loaded machine, which fails the load itself; it
        // then throws the same public error as a refusal at open. Before, both arrived as the generic
        // `vodSourceFailed` / `softwarePipelineFailed`.
        do {
            try await engine.load(url: url, options: options)
            #expect(engine.playbackBackend == (path == .software ? .software : .native))
            try await waitFor { engine.errorInfo != nil }
        } catch {
            #expect(path != .software, "the software route failed at load: \(error)")
            #expect(Self.isRefusal(error), "expected AetherEngineError.encryptedWithoutKey, got \(error)")
        }
        #expect(engine.errorInfo?.kind == .encryptedWithoutKey)
    }

    // MARK: The public surface

    @Test("AE#1180: probe(url:) without keys throws the typed error, with keys it reads the streams")
    func probeNeedsTheKey() throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: true, from: .nativeVideo)
        let url = try clip.writeToTemporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect { _ = try AetherEngine.probe(url: url) } throws: {
            if case .encryptedWithoutKey? = $0 as? AetherEngineError { return true }
            return false
        }
        let keys = try #require(ClearKeyDecryption(defaultKey: clip.key))
        let probe = try AetherEngine.probe(url: url, options: LoadOptions(decryption: keys))
        #expect(probe.videoCodecName == "h264")
        #expect(probe.videoWidth == 128)
    }

    @MainActor
    @Test("AE#1180: load() without keys throws encryptedWithoutKey and publishes its kind")
    func loadWithoutKeyFails() async throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: false)
        let url = try clip.writeToTemporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        do {
            try await engine.load(url: url, options: LoadOptions(autoplay: false))
            Issue.record("the load of an encrypted source without keys returned")
        } catch AetherEngineError.encryptedWithoutKey {
        } catch {
            Issue.record("expected encryptedWithoutKey, got \(error)")
        }
        #expect(engine.errorInfo?.kind == .encryptedWithoutKey)
    }

    @MainActor
    @Test("AE#1180: with keys both routes show a picture", arguments: [DecodePath.automatic, .software])
    func bothRoutesPlayWithTheKey(path: DecodePath) async throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: true, from: .nativeVideo)
        let url = try clip.writeToTemporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(decryption: ClearKeyDecryption(keysByKeyID: [clip.keyID: clip.key]))
        options.preferredDecodePath = path
        try await engine.load(url: url, options: options)
        #expect(engine.playbackBackend == (path == .software ? .software : .native))
        try await waitFor { engine.hasFirstFrameReadyForDisplay }
    }

    /// The shape of a host that hands the engine every byte through its own `IOReader`.
    @MainActor
    @Test("AE#1180: a custom reader's encrypted MP4 and fragmented MP4 show a picture on both routes",
          arguments: [(false, DecodePath.automatic), (false, .software), (true, .automatic), (true, .software)])
    func customReaderPlaysWithTheKey(fragmented: Bool, path: DecodePath) async throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: fragmented, from: .nativeVideo)
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(decryption: ClearKeyDecryption(defaultKey: clip.key))
        options.preferredDecodePath = path
        try await engine.load(source: .custom(DataIOReader(data: clip.data), formatHint: "mp4"), options: options)
        #expect(engine.playbackBackend == (path == .software ? .software : .native))
        try await waitFor { engine.hasFirstFrameReadyForDisplay }
    }

    @MainActor
    @Test("AE#1180: a wrong key fails the load with decryptionFailed on both routes, from a URL or a custom reader",
          arguments: [(false, DecodePath.automatic), (false, .software), (true, .automatic), (true, .software)])
    func wrongKeyFailsTheLoad(customReader: Bool, path: DecodePath) async throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: true, from: .nativeVideo)
        let url = try clip.writeToTemporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(decryption: ClearKeyDecryption(defaultKey: Self.wrongKey), autoplay: false)
        options.preferredDecodePath = path
        do {
            if customReader {
                try await engine.load(source: .custom(DataIOReader(data: clip.data), formatHint: "mp4"), options: options)
            } else {
                try await engine.load(url: url, options: options)
            }
            Issue.record("the load with a wrong key returned")
        } catch {
            #expect(Self.isWrongKey(error), "expected decryptionFailed, got \(error)")
        }
        #expect(engine.errorInfo?.kind == .decryptionFailed)
    }

    @Test("AE#1180: the native route serves clear fMP4: no protection boxes, and a segment decodes alone",
          .offCooperativePool)
    func nativeSegmentsAreClear() throws {
        let clip = try EncryptedMP4Fixture.make(fragmented: false, from: .nativeVideo)
        let url = try clip.writeToTemporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = HLSVideoEngine(url: url, dvModeAvailable: false,
                                     decryption: ClearKeyDecryption(defaultKey: clip.key))
        _ = try session.start()
        defer { session.stop() }
        let provider = try #require(session.provider)
        let initSegment = try #require(provider.initSegment())
        let segment = try #require(provider.mediaSegment(at: 0))
        for box in ["encv", "enca", "sinf", "tenc", "senc"] {
            #expect(initSegment.range(of: Data(box.utf8)) == nil, "init segment carries \(box)")
            #expect(segment.range(of: Data(box.utf8)) == nil, "segment carries \(box)")
        }
        let decoded = try AetherEngine.swDecodeProbe(data: initSegment + segment)
        #expect(decoded.framesDecoded > 0)
    }
}
