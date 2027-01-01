// The transcode route (`LoadOptions.transcodesVideoForAirPlayReceiver`) end to end on a native
// session: a source no AirPlay receiver is handed as it is comes out of the loopback server as HEVC or
// H.264 fMP4 whose every segment opens on a keyframe, carries every frame once, and decodes.
import AVFoundation
import VideoToolbox
import Foundation
import Testing
@testable import AetherEngine
import AetherLibavcodec
import AetherLibavutil

private func fixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")
        .appendingPathComponent(name)
}

private func fixtureExists(_ name: String) -> Bool {
    FileManager.default.fileExists(atPath: fixtureURL(name).path)
}

private func hardwareEncodes(_ codec: VideoTranscodeCodec, tenBit: Bool = false) -> Bool {
    VideoTranscoder.hardwareEncoderAvailable(codec: codec, width: 1280, height: 720, isTenBit: tenBit)
}

/// One video fragment of a segment: its `tfdt`, and for each sample whether it is a sync sample.
private struct VideoRun {
    var decodeTime: UInt64
    var sync: [Bool]
}

private struct BoxReader {
    let data: Data

    func u32(_ off: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: off, as: UInt32.self)) }
    }

    func boxes(_ range: Range<Int>) -> [(String, Range<Int>)] {
        var out: [(String, Range<Int>)] = []
        var off = range.lowerBound
        while off + 8 <= range.upperBound {
            let size = Int(u32(off))
            guard size >= 8, off + size <= range.upperBound else { break }
            let type = String(bytes: data[data.startIndex + off + 4..<data.startIndex + off + 8],
                              encoding: .isoLatin1) ?? "????"
            out.append((type, (off + 8)..<(off + size)))
            off += size
        }
        return out
    }

    /// Track 1 is the video track.
    func videoRuns() -> [VideoRun] {
        var runs: [VideoRun] = []
        for (type, moof) in boxes(0..<data.count) where type == "moof" {
            for (t2, traf) in boxes(moof) where t2 == "traf" {
                var track: UInt32 = 0
                var defaultFlags: UInt32 = 0
                var run = VideoRun(decodeTime: 0, sync: [])
                for (t3, body) in boxes(traf) {
                    let base = body.lowerBound
                    let flags = u32(base) & 0x00FF_FFFF
                    switch t3 {
                    case "tfhd":
                        track = u32(base + 4)
                        var off = base + 8
                        if flags & 0x1 != 0 { off += 8 }
                        if flags & 0x2 != 0 { off += 4 }
                        if flags & 0x8 != 0 { off += 4 }
                        if flags & 0x10 != 0 { off += 4 }
                        if flags & 0x20 != 0 { defaultFlags = u32(off) }
                    case "tfdt":
                        run.decodeTime = data[data.startIndex + base] == 1
                            ? UInt64(u32(base + 4)) << 32 | UInt64(u32(base + 8))
                            : UInt64(u32(base + 4))
                    case "trun":
                        let count = Int(u32(base + 4))
                        var off = base + 8
                        if flags & 0x1 != 0 { off += 4 }
                        var firstFlags: UInt32?
                        if flags & 0x4 != 0 { firstFlags = u32(off); off += 4 }
                        for index in 0..<count {
                            if flags & 0x100 != 0 { off += 4 }
                            if flags & 0x200 != 0 { off += 4 }
                            var sampleFlags = index == 0 ? (firstFlags ?? defaultFlags) : defaultFlags
                            if flags & 0x400 != 0 { sampleFlags = u32(off); off += 4 }
                            if flags & 0x800 != 0 { off += 4 }
                            run.sync.append(sampleFlags & 0x0001_0000 == 0)
                        }
                    default:
                        break
                    }
                }
                if track == 1, !run.sync.isEmpty { runs.append(run) }
            }
        }
        return runs
    }
}

private struct ServedSession {
    var playlist: String
    var initSegment: Data
    var segments: [Data]
    var durations: [Double]
}

private func serve(_ fixture: String, codec: VideoTranscodeCodec, only index: Int? = nil) throws -> ServedSession {
    try serve(fixtureURL(fixture), codec: codec, only: index)
}

private func serve(_ source: URL, codec: VideoTranscodeCodec, only index: Int? = nil,
                   startingAt seconds: Double? = nil) throws -> ServedSession {
    let engine = HLSVideoEngine(url: source, dvModeAvailable: false, videoTranscode: codec)
    engine.initialStartSeconds = seconds
    _ = try engine.start()
    defer { engine.stop() }
    let mediaURL = try #require(engine.mediaPlaylistURL)
    let playlist = try String(contentsOf: mediaURL, encoding: .utf8)
    let lines = playlist.split(whereSeparator: \.isNewline).map(String.init)
    let uris = lines.filter { $0.hasSuffix(".mp4") && !$0.hasPrefix("#") }
    let durations = lines.filter { $0.hasPrefix("#EXTINF:") }
        .compactMap { Double($0.dropFirst("#EXTINF:".count).split(separator: ",").first ?? "") }
    let mapLine = try #require(lines.first { $0.hasPrefix("#EXT-X-MAP:") }, "no init in:\n\(playlist)")
    let initName = try #require(mapLine.split(separator: "\"").dropFirst().first.map(String.init))
    let base = mediaURL.deletingLastPathComponent()
    let wanted = index.map { [uris[$0]] } ?? uris
    return ServedSession(
        playlist: playlist,
        initSegment: try Data(contentsOf: base.appendingPathComponent(initName)),
        segments: try wanted.map { try Data(contentsOf: base.appendingPathComponent($0)) },
        durations: durations)
}

/// Decodes `initSegment + segments` with AVFoundation and returns the video track's codec and how
/// many frames came out.
private func decode(_ session: ServedSession) async throws -> (codec: FourCharCode, frames: Int, transfer: String?) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcode-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("served.mp4")
    var bytes = session.initSegment
    session.segments.forEach { bytes.append($0) }
    try bytes.write(to: file)

    let asset = AVURLAsset(url: file)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let description = try #require(try await track.load(.formatDescriptions).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    ])
    reader.add(output)
    #expect(reader.startReading(), "the served stream does not decode: \(String(describing: reader.error))")
    var frames = 0
    while output.copyNextSampleBuffer() != nil { frames += 1 }
    #expect(reader.status == .completed, "decode stopped: \(String(describing: reader.error))")
    let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any]
    return (CMFormatDescriptionGetMediaSubType(description), frames,
            extensions?[kCVImageBufferTransferFunctionKey as String] as? String)
}

/// The luma of the first picture AVFoundation decodes out of `initSegment + segments`.
private func firstPicture(_ session: ServedSession) async throws -> [UInt8] {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("transcode-test-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    try session.segments.reduce(session.initSegment, +).write(to: file)
    let asset = AVURLAsset(url: file)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    ])
    reader.add(output)
    #expect(reader.startReading())
    defer { reader.cancelReading() }
    let buffer = try #require(output.copyNextSampleBuffer().flatMap(CMSampleBufferGetImageBuffer))
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
    let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
    return (0..<CVPixelBufferGetHeightOfPlane(buffer, 0)).flatMap { row in
        UnsafeRawBufferPointer(start: base + row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), count: width)
    }
}

private func meanDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return .infinity }
    return Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count)
}

private func fourCC(_ text: String) -> FourCharCode {
    text.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
}

@Suite("AirPlay transcode route: a native session serves the hardware encode", .serialized)
struct AirPlayTranscodeSessionTests {

    @Test("VP9 comes out as HEVC, every segment opening on a keyframe, every frame once",
          .enabled(if: fixtureExists("transcode-vp9.webm") && hardwareEncodes(.hevc),
                   "run Scripts/fetch-fixtures.sh; needs a hardware HEVC encoder"),
          .timeLimit(.minutes(3)))
    func vp9ToHEVC() async throws {
        let session = try serve("transcode-vp9.webm", codec: .hevc)
        // The plan folds the 2 s tail into the segment before it.
        #expect(session.segments.count == 3, "a 14 s title on the 4 s grid:\n\(session.playlist)")
        #expect(abs(session.durations.reduce(0, +) - 14) < 0.2)
        var frames = 0
        for (index, segment) in session.segments.enumerated() {
            let runs = BoxReader(data: segment).videoRuns()
            let sync = runs.flatMap(\.sync)
            #expect(sync.first == true, "segment \(index) does not open on a keyframe")
            #expect(sync.dropFirst().allSatisfy { !$0 }, "segment \(index) holds a keyframe it was not asked for")
            frames += sync.count
        }
        #expect(frames == 336)
        let decoded = try await decode(session)
        #expect(decoded.codec == fourCC("hvc1"))
        #expect(decoded.frames == 336)
    }

    @Test("H.264 is the rung below for an SDR source",
          .enabled(if: fixtureExists("transcode-vp9.webm") && hardwareEncodes(.h264),
                   "run Scripts/fetch-fixtures.sh; needs a hardware H.264 encoder"),
          .timeLimit(.minutes(3)))
    func vp9ToH264() async throws {
        let session = try serve("transcode-vp9.webm", codec: .h264)
        let decoded = try await decode(session)
        #expect(decoded.codec == fourCC("avc1"))
        #expect(decoded.frames == 336)
    }

    @Test("a segment asked for cold is the one a session read in order produced",
          .enabled(if: fixtureExists("transcode-vp9.webm") && hardwareEncodes(.hevc),
                   "run Scripts/fetch-fixtures.sh; needs a hardware HEVC encoder"),
          .timeLimit(.minutes(3)))
    func seekLandsOnTheSameSegment() async throws {
        let inOrder = try serve("transcode-vp9.webm", codec: .hevc)
        let cold = try serve("transcode-vp9.webm", codec: .hevc, only: 2)
        let expected = BoxReader(data: try #require(inOrder.segments.last)).videoRuns()
        let actual = BoxReader(data: try #require(cold.segments.first)).videoRuns()
        #expect(actual.first?.decodeTime == expected.first?.decodeTime)
        #expect(actual.flatMap(\.sync).count == expected.flatMap(\.sync).count)
        #expect(actual.first?.sync.first == true)
        // The cold segment decodes on its own: nothing in it refers to a frame before its keyframe.
        #expect(try await decode(cold).frames == expected.flatMap(\.sync).count)
    }

    /// The coded pictures are the same in both files, so only a decoder that was told the build tells them apart.
    @Test("a session started mid-file is decoded by the x264 build the first picture names",
          .enabled(if: fixtureExists("transcode-x264-444.mkv") && hardwareEncodes(.hevc),
                   "run Scripts/fetch-fixtures.sh; needs a hardware HEVC encoder"),
          .timeLimit(.minutes(3)))
    func midFileStartKnowsTheX264Build() async throws {
        let source = try Data(contentsOf: fixtureURL("transcode-x264-444.mkv"))
        let text = Data("x264 - core ".utf8)
        let digits = try #require(source.range(of: text)).upperBound
        func started(naming build: String) async throws -> [UInt8] {
            var bytes = source
            bytes.replaceSubrange(digits..<digits + 3, with: Data(build.utf8))
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("x264-\(UUID().uuidString).mkv")
            defer { try? FileManager.default.removeItem(at: file) }
            try bytes.write(to: file)
            return try await firstPicture(try serve(file, codec: .hevc, only: 2, startingAt: 9))
        }
        let standard = try await started(naming: "165")
        #expect(meanDifference(standard, try await started(naming: "164")) < 1)
        #expect(meanDifference(standard, try await started(naming: "148")) > 3)
    }

    @Test("interlaced MPEG-2 is deinterlaced to one frame a field",
          .enabled(if: fixtureExists("transcode-mpeg2i.ts")
                   && VideoTranscoder.hardwareEncoderAvailable(codec: .hevc, width: 720, height: 576, isTenBit: false),
                   "run Scripts/fetch-fixtures.sh; needs a hardware HEVC encoder"),
          .timeLimit(.minutes(3)))
    func interlacedMPEG2() async throws {
        let session = try serve("transcode-mpeg2i.ts", codec: .hevc)
        for (index, segment) in session.segments.enumerated() {
            #expect(BoxReader(data: segment).videoRuns().first?.sync.first == true,
                    "segment \(index) does not open on a keyframe")
        }
        let decoded = try await decode(session)
        #expect(decoded.codec == fourCC("hvc1"))
        // 350 frames of two fields each; the deinterlacer holds a field at either end.
        #expect((690...700).contains(decoded.frames), "\(decoded.frames) frames from 700 fields")
    }

    @Test("10-bit PQ AV1 comes out as HEVC Main10 that still says PQ",
          .enabled(if: fixtureExists("transcode-av1-hdr.mkv") && hardwareEncodes(.hevc, tenBit: true),
                   "run Scripts/fetch-fixtures.sh; needs a hardware 10-bit HEVC encoder"),
          .timeLimit(.minutes(3)))
    func hdrAV1() async throws {
        let session = try serve("transcode-av1-hdr.mkv", codec: .hevc)
        let decoded = try await decode(session)
        #expect(decoded.codec == fourCC("hvc1"))
        #expect(decoded.frames == 336)
        #expect(decoded.transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String))
    }

    @Test("10-bit HLG AV1 comes out as HEVC Main10 that still says HLG",
          .enabled(if: fixtureExists("transcode-av1-hlg.mkv") && hardwareEncodes(.hevc, tenBit: true),
                   "run Scripts/fetch-fixtures.sh; needs a hardware 10-bit HEVC encoder"),
          .timeLimit(.minutes(3)))
    func hlgAV1() async throws {
        let session = try serve("transcode-av1-hlg.mkv", codec: .hevc)
        let decoded = try await decode(session)
        #expect(decoded.codec == fourCC("hvc1"))
        #expect(decoded.frames == 336)
        #expect(decoded.transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String))
    }
}

@Suite("AirPlay transcode route: the encoder", .serialized)
struct VideoTranscoderTests {

    private func frame(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        return try #require(buffer)
    }

    private func hevcTranscoder() throws -> VideoTranscoder {
        try VideoTranscoder(configuration: .init(
            codec: .hevc, width: 1280, height: 720, isTenBit: false, frameRate: 24,
            colorPrimaries: AVCOL_PRI_BT709, colorTransfer: AVCOL_TRC_BT709, colorMatrix: AVCOL_SPC_BT709,
            fullRange: false, masteringDisplay: nil, contentLightLevel: nil))
    }

    @Test("a seek while the encoder is rebuilt leaves it to the next run",
          .enabled(if: hardwareEncodes(.hevc), "needs a hardware HEVC encoder"), .timeLimit(.minutes(3)))
    func cancelledRebuildIsNotAFailure() throws {
        let transcoder = try hevcTranscoder()
        defer { transcoder.invalidate() }
        let picture = try frame(1280, 720)
        let timeBase = AVRational(num: 1, den: 24)
        let first = transcoder.beginRun()
        transcoder.invalidateSessionForTesting(deadReplacements: 1)
        #expect {
            try transcoder.encode(picture, ptsTicks: 0, durationTicks: 1, timeBase: timeBase,
                                  forceKeyframe: false, run: first, isCancelled: { true })
        } throws: { error in
            if case VideoTranscoderError.cancelled = error { return true }
            return false
        }
        #expect(!transcoder.hasFramesInFlight)

        let second = transcoder.beginRun()
        for tick in 10..<12 {
            try transcoder.encode(picture, ptsTicks: Int64(tick), durationTicks: 1, timeBase: timeBase,
                                  forceKeyframe: false, run: second, isCancelled: { false })
        }
        transcoder.completeFrames()
        let output = try transcoder.takeOutput(run: second)
        #expect(output.map(\.ptsTicks) == [10, 11])
        #expect(output.map(\.isKeyframe) == [true, false])
    }

    @Test("an encoder whose replacements are all dead fails the session",
          .enabled(if: hardwareEncodes(.hevc), "needs a hardware HEVC encoder"), .timeLimit(.minutes(3)))
    func givesUpAfterThreeDeadReplacements() throws {
        let transcoder = try hevcTranscoder()
        defer { transcoder.invalidate() }
        let picture = try frame(1280, 720)
        let run = transcoder.beginRun()
        transcoder.invalidateSessionForTesting(deadReplacements: 3)
        #expect {
            try transcoder.encode(picture, ptsTicks: 0, durationTicks: 1, timeBase: AVRational(num: 1, den: 24),
                                  forceKeyframe: false, run: run, isCancelled: { false })
        } throws: { error in
            if case VideoTranscoderError.encodeFailed = error { return true }
            return false
        }
        #expect(!transcoder.hasFramesInFlight)
    }

    @Test("an encoder the system invalidated is rebuilt and goes on from a keyframe, also when the first replacements are dead",
          .enabled(if: hardwareEncodes(.hevc), "needs a hardware HEVC encoder"),
          .timeLimit(.minutes(3)), arguments: [0, 2])
    func survivesInvalidation(deadReplacements: Int) throws {
        let transcoder = try hevcTranscoder()
        defer { transcoder.invalidate() }
        let picture = try frame(1280, 720)
        let run = transcoder.beginRun()
        let timeBase = AVRational(num: 1, den: 24)
        for tick in 0..<4 {
            try transcoder.encode(picture, ptsTicks: Int64(tick), durationTicks: 1, timeBase: timeBase,
                                  forceKeyframe: false, run: run, isCancelled: { false })
        }
        transcoder.completeFrames()
        #expect(try transcoder.takeOutput(run: run).map(\.isKeyframe) == [true, false, false, false])

        transcoder.invalidateSessionForTesting(deadReplacements: deadReplacements)
        for tick in 4..<8 {
            try transcoder.encode(picture, ptsTicks: Int64(tick), durationTicks: 1, timeBase: timeBase,
                                  forceKeyframe: false, run: run, isCancelled: { false })
        }
        transcoder.completeFrames()
        let after = try transcoder.takeOutput(run: run)
        #expect(after.map(\.ptsTicks) == [4, 5, 6, 7])
        #expect(after.map(\.isKeyframe) == [true, false, false, false])
    }
}

@Suite("AirPlay transcode route: the decision")
struct AirPlayTranscodeDecisionTests {
    private func source(_ codec: AVCodecID, software: Bool, hdr: Bool = false) -> AirPlayTranscodeDecision.Source {
        .init(codecID: codec, width: 1920, height: 1080, isTenBit: hdr, isHDR: hdr, routedSoftware: software)
    }

    private func decide(_ source: AirPlayTranscodeDecision.Source, enabled: Bool = true,
                        refusals: AirPlayTranscodeDecision.ReceiverRefusals = .init(),
                        encoders: Set<VideoTranscodeCodec> = [.hevc, .h264]) -> AirPlayTranscodeDecision {
        AirPlayTranscodeDecision.decide(enabled: enabled, source: source, refusals: refusals) { encoders.contains($0) }
    }

    @Test("what the software host would draw, and AV1 wherever it was routed, goes to HEVC")
    func takesWhatTheReceiverCannotBeHanded() {
        for codec in [AV_CODEC_ID_VP9, AV_CODEC_ID_MPEG2VIDEO, AV_CODEC_ID_VC1, AV_CODEC_ID_MPEG4, AV_CODEC_ID_H264] {
            #expect(decide(source(codec, software: true)) == .taken(.hevc))
        }
        #expect(decide(source(AV_CODEC_ID_AV1, software: false)) == .taken(.hevc))
        #expect(decide(source(AV_CODEC_ID_AV1, software: true)) == .taken(.hevc))
    }

    @Test("what the native route already hands the receiver is left alone")
    func leavesNativeSourcesAlone() {
        #expect(decide(source(AV_CODEC_ID_HEVC, software: false)) == .notTaken(.receiverPlaysSource))
        #expect(decide(source(AV_CODEC_ID_H264, software: false)) == .notTaken(.receiverPlaysSource))
        #expect(decide(source(AV_CODEC_ID_VP9, software: true), enabled: false) == .notTaken(.preferenceOff))
    }

    @Test("the reasons a source stays where the routing left it")
    func reasons() {
        var live = source(AV_CODEC_ID_MPEG2VIDEO, software: true)
        live.isLive = true
        #expect(decide(live) == .notTaken(.live))
        var forwardOnly = source(AV_CODEC_ID_VP9, software: true)
        forwardOnly.isSeekable = false
        #expect(decide(forwardOnly) == .notTaken(.forwardOnlySource))
        var asked = source(AV_CODEC_ID_VP9, software: true)
        asked.hostAskedForSoftware = true
        #expect(decide(asked) == .notTaken(.hostAskedForSoftware))
        var stage = source(AV_CODEC_ID_HEVC, software: true)
        stage.softwareOnlyStage = true
        #expect(decide(stage) == .notTaken(.softwareOnlyStage))
        var ipt = source(AV_CODEC_ID_AV1, software: false, hdr: true)
        ipt.softwareCannotRepresent = true
        #expect(decide(ipt) == .notTaken(.noDecodablePicture))
        #expect(decide(source(AV_CODEC_ID_VP9, software: true), encoders: []) == .notTaken(.noHardwareEncoder))
    }

    @Test("AE#1543: AV1 without a transcode keeps its picture on this device")
    func av1WithoutATranscodeStaysHere() {
        typealias Decision = AirPlayTranscodeDecision
        #expect(Decision.notTaken(.receiverRefusedEveryCodec).keepsPictureOnDevice(codecID: AV_CODEC_ID_AV1))
        #expect(Decision.notTaken(.noHardwareEncoder).keepsPictureOnDevice(codecID: AV_CODEC_ID_AV1))
        #expect(!Decision.taken(.hevc).keepsPictureOnDevice(codecID: AV_CODEC_ID_AV1))
        #expect(Decision.notTaken(.noDecodablePicture).keepsPictureOnDevice(codecID: AV_CODEC_ID_AV1))
        #expect(!Decision.notTaken(.live).keepsPictureOnDevice(codecID: AV_CODEC_ID_AV1))
        #expect(!Decision.notTaken(.receiverRefusedEveryCodec).keepsPictureOnDevice(codecID: AV_CODEC_ID_H264))
    }

    @Test("a receiver that refused HEVC gets H.264 for SDR, and nothing below it")
    func ladder() {
        let sdr = source(AV_CODEC_ID_VP9, software: true)
        var book = AirPlayTranscodeDecision.RefusalBook()
        book.refuse(.hevc, at: 0)
        #expect(decide(sdr, refusals: book.refusals(at: 1)) == .taken(.h264))
        // H.264 carries no HDR a receiver honours, so an HDR source has one rung.
        let hdr = source(AV_CODEC_ID_AV1, software: true, hdr: true)
        #expect(decide(hdr) == .taken(.hevc))
        #expect(decide(hdr, refusals: book.refusals(at: 1)) == .notTaken(.receiverRefusedEveryCodec))
        book.refuse(.h264, at: 1)
        #expect(decide(sdr, refusals: book.refusals(at: 2)) == .notTaken(.receiverRefusedEveryCodec))
        #expect(decide(hdr, encoders: [.h264]) == .notTaken(.noHardwareEncoder))
        #expect(decide(sdr, encoders: [.h264]) == .taken(.h264))
    }

    @Test("a first refusal lapses, a start takes it away, a second one stays")
    func refusalsCorrectThemselves() {
        let lifetime = AirPlayTranscodeDecision.RefusalBook.firstRefusalLifetime
        var book = AirPlayTranscodeDecision.RefusalBook()
        book.refuse(.hevc, at: 100)
        #expect(book.refuses(.hevc, at: 100 + lifetime - 1))
        // A receiver that was only slow gets the codec again.
        #expect(!book.refuses(.hevc, at: 100 + lifetime))
        #expect(!book.refuses(.h264, at: 100))

        var started = book
        started.started(.hevc)
        #expect(!started.refuses(.hevc, at: 101))
        // Playing H.264 says nothing about HEVC.
        var other = book
        other.started(.h264)
        #expect(other.refuses(.hevc, at: 101))

        // Refused again when it was offered again: it has no decoder for it.
        book.refuse(.hevc, at: 100 + lifetime + 5)
        #expect(book.refuses(.hevc, at: 100 + lifetime * 10))
    }

    @Test("the picture follows a receiver only where one was missing at load and the source can come back")
    func followsReceiver() {
        func follows(_ staysLocal: Bool, _ atLoad: Bool?, url: Bool, custom: Bool) -> Bool {
            AetherEngine.airPlayPictureFollowsReceiver(
                staysLocal: staysLocal, receiverAtLoad: atLoad, reopensAtPosition: url, customSourceIsSeekable: custom)
        }
        #expect(follows(true, false, url: true, custom: false))
        #expect(follows(true, false, url: false, custom: true))
        // The receiver had no say, the picture is already there, or nothing can reopen the source.
        #expect(!follows(true, nil, url: true, custom: false))
        #expect(!follows(false, false, url: true, custom: false))
        #expect(!follows(true, true, url: true, custom: false))
        #expect(!follows(true, false, url: false, custom: false))
    }

    @Test("the clock running says a receiver took the codec, wherever the playhead stands")
    func receiverStart() {
        typealias Watch = AirPlayTranscodeDecision.StartWatch
        var playing = Watch(position: 10, at: 0)
        #expect(playing.observe(position: 10.25, at: 0.25, deadline: 20) == .keepWatching)
        #expect(playing.observe(position: 10.5, at: 0.5, deadline: 20) == .started)

        var silent = Watch(position: 10, at: 0)
        #expect(silent.observe(position: 10, at: 19.75, deadline: 20) == .keepWatching)
        #expect(silent.observe(position: 10.1, at: 20, deadline: 20) == .refused)
    }

    @Test("resumed at 40:00, cast, back to the start within 20 s: the receiver is not called a refusal")
    func backwardSeekIsNotARefusal() {
        var watch = AirPlayTranscodeDecision.StartWatch(position: 2400, at: 0)
        var now = 0.0
        var position = 2400.0
        // The receiver plays for three seconds.
        var verdicts: [AirPlayTranscodeDecision.ReceiverStart] = []
        for _ in 0..<12 {
            now += 0.25; position += 0.25
            verdicts.append(watch.observe(position: position, at: now, deadline: 20))
        }
        #expect(verdicts.contains(.started))

        // The same seek on a watch that has seen no playback yet, and playback from the start after it.
        watch = AirPlayTranscodeDecision.StartWatch(position: 2400, at: 0)
        now = 3
        #expect(watch.observe(position: 2400, at: now, deadline: 20) == .keepWatching)
        now = 5; position = 0
        #expect(watch.observe(position: position, at: now, deadline: 20) == .keepWatching)
        var afterSeek: [AirPlayTranscodeDecision.ReceiverStart] = []
        // The receiver buffers at the new place past the deadline counted from the load...
        while now < 21 {
            now += 0.25
            afterSeek.append(watch.observe(position: position, at: now, deadline: 20))
        }
        #expect(!afterSeek.contains(.refused))
        // ...and then plays.
        now += 0.25; position += 0.25
        #expect(watch.observe(position: position, at: now, deadline: 20) == .keepWatching)
        now += 0.25; position += 0.25
        #expect(watch.observe(position: position, at: now, deadline: 20) == .started)
    }

    @Test("a seek forward is not playback, and a receiver silent after it is still called")
    func forwardSeekIsNotAStart() {
        var watch = AirPlayTranscodeDecision.StartWatch(position: 0, at: 0)
        #expect(watch.observe(position: 600, at: 1, deadline: 20) == .keepWatching)
        #expect(watch.progressed == 0)
        #expect(watch.observe(position: 600, at: 20.5, deadline: 20) == .keepWatching)
        #expect(watch.observe(position: 600, at: 21, deadline: 20) == .refused)
    }

}

/// The engine's own load, with the receiver stood in for: a Mac never has a wireless AirPlay route.
@Suite("AirPlay transcode route: what a rebuild and the host's options carry")
struct AirPlayTranscodeCarryTests {
    @Test("AE#1217 review: a rebuild keeps encoding only while the route still applies")
    func rebuildCarriesOnlyALiveRoute() {
        #expect(AetherEngine.transcodeCarriedByRebuild(
            sessionCodec: .hevc, optionOn: true, preferenceRoutesSoftware: false, receiverRefusesCodec: false) == .hevc)
        // The receiver refused it since: carrying it on would bring the black picture straight back.
        #expect(AetherEngine.transcodeCarriedByRebuild(
            sessionCodec: .hevc, optionOn: true, preferenceRoutesSoftware: false, receiverRefusesCodec: true) == nil)
        // A correction turned the route off or asked for software.
        #expect(AetherEngine.transcodeCarriedByRebuild(
            sessionCodec: .hevc, optionOn: false, preferenceRoutesSoftware: false, receiverRefusesCodec: false) == nil)
        #expect(AetherEngine.transcodeCarriedByRebuild(
            sessionCodec: .h264, optionOn: true, preferenceRoutesSoftware: true, receiverRefusesCodec: false) == nil)
        #expect(AetherEngine.transcodeCarriedByRebuild(
            sessionCodec: nil, optionOn: true, preferenceRoutesSoftware: false, receiverRefusesCodec: false) == nil)
    }

    @Test("an audio switch keeps the receiver answer, so the title still follows a receiver picked later")
    func audioSwitchKeepsTheReceiverAnswer() {
        func carried(_ answer: Bool?, session: VideoTranscodeCodec? = nil, codec: VideoTranscodeCodec? = nil,
                     on: Bool = true, software: Bool = false, title: Bool = false) -> Bool? {
            AetherEngine.transcodeReceiverAnswerCarriedByRebuild(
                answer: answer, sessionCodec: session, carriedCodec: codec, optionOn: on,
                hostAskedForSoftware: software, titleChanges: title)
        }
        #expect(carried(false) == false)
        #expect(carried(nil) == nil)
        #expect(carried(true, session: .hevc, codec: .hevc) == true)
        #expect(carried(true, session: .hevc) == nil, "the rebuild dropped the route")
        #expect(carried(false, on: false) == nil)
        #expect(carried(false, software: true) == nil)
        #expect(carried(false, title: true) == nil)
    }

    @Test("AE#1217 review: only the GPU deinterlacer at field rate doubles the encoder's rate")
    func onlyFieldRateOnTheGPUDoubles() {
        #expect(VideoTranscoder.Configuration.deinterlaceMayDoubleRate(DeinterlaceConfig(mode: .auto, fieldRate: .field)))
        #expect(!VideoTranscoder.Configuration.deinterlaceMayDoubleRate(DeinterlaceConfig(mode: .auto, fieldRate: .frame)))
        #expect(!VideoTranscoder.Configuration.deinterlaceMayDoubleRate(DeinterlaceConfig(mode: .software, fieldRate: .field)))
    }
}

@Suite("AirPlay transcode route: the engine's load", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct AirPlayTranscodeLoadTests {

    @Test("VP9 plays on the native route while a video receiver holds the route, seeks and pauses",
          .enabled(if: fixtureExists("transcode-vp9.webm") && hardwareEncodes(.hevc),
                   "run Scripts/fetch-fixtures.sh; needs a hardware HEVC encoder"))
    func playsSeeksAndPauses() async throws {
        AetherEngine.forceAirPlayTranscodeRouteForTesting = true
        defer { AetherEngine.forceAirPlayTranscodeRouteForTesting = false }
        let engine = AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        var options = LoadOptions()
        options.transcodesVideoForAirPlayReceiver = true
        _ = try await engine.load(url: fixtureURL("transcode-vp9.webm"), options: options)
        #expect(engine.playbackBackend == .native)
        #expect(engine.videoTranscode?.codec == .hevc)
        #expect(engine.videoTranscode?.width == 1280)
        engine.play()
        try await waitFor { engine.currentTime > 1 }

        // Into the last segment: the encoder restarts on the keyframe before the target.
        await engine.seek(to: 9)
        try await waitFor { engine.currentTime > 9.5 && engine.currentTime < 13 }
        engine.pause()
        #expect(engine.state == .paused)
        // Read off the player, not `currentTime`: that publishes from a 100 ms observer that hops onto
        // the main actor, and under a loaded full run the main actor went quiet for over 300 ms, so a
        // stale 9.52 looked settled and the real 10.08 arrived after it.
        let player = try #require(engine.currentAVPlayer)
        try await waitFor { player.rate == 0 }
        let pausedAt = player.currentTime().seconds
        try await Task.sleep(for: .milliseconds(600))
        let now = player.currentTime().seconds
        #expect(abs(now - pausedAt) < 0.2, "a paused session kept moving: \(now) from \(pausedAt)")

        // Back before the start of the forward window.
        await engine.seek(to: 2)
        engine.play()
        try await waitFor { engine.currentTime > 2.5 && engine.currentTime < 6 }
    }

    @Test("a session that started on the device and then goes onto a receiver by an item swap is watched",
          .enabled(if: fixtureExists("transcode-vp9.webm") && hardwareEncodes(.hevc),
                   "run Scripts/fetch-fixtures.sh; needs a hardware HEVC encoder"))
    func theSwapOntoAReceiverArmsTheStartWatch() async throws {
        AetherEngine.forceAirPlayTranscodeRouteForTesting = true
        defer { AetherEngine.forceAirPlayTranscodeRouteForTesting = false }
        let engine = AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        var options = LoadOptions()
        options.transcodesVideoForAirPlayReceiver = true
        _ = try await engine.load(url: fixtureURL("transcode-vp9.webm"), options: options)
        #expect(engine.videoTranscode?.codec == .hevc)
        // The route is the receiver's, but the player has not reported external playback yet: nothing
        // to judge a receiver on.
        #expect(engine.airPlayTranscodeWatchdog == nil)
        engine.play()
        try await waitFor { engine.currentTime > 0.5 }

        #if os(macOS)
        // On the Mac the route is the player's own flag (AE#1223), which only a picker sets.
        engine.playerExternalOverrideForTesting = true
        #endif
        engine.handleExternalPlaybackChange(active: true)
        #expect(engine.airPlayActive)
        #expect(engine.airPlayTranscodeWatchdog != nil,
                "the swap onto the receiver left the transcode start unwatched")
    }

    @Test("without a video receiver the source keeps the route the routing chose, and says it could move",
          .enabled(if: fixtureExists("transcode-vp9.webm") && hardwareEncodes(.hevc),
                   "run Scripts/fetch-fixtures.sh; needs a hardware HEVC encoder"))
    func staysOnTheSoftwareHostWithoutAReceiver() async throws {
        let engine = AetherEngine()
        defer { engine.stop() }
        engine.volume = 0
        var options = LoadOptions()
        options.transcodesVideoForAirPlayReceiver = true
        options.autoplay = false
        _ = try await engine.load(url: fixtureURL("transcode-vp9.webm"), options: options)
        #expect(engine.playbackBackend == .software)
        #expect(engine.videoTranscode == nil)
        // The route would take this source for a receiver, so a route change reloads the session.
        #expect(engine.transcodeRouteReceiverAtLoad == false)

        var off = LoadOptions()
        off.autoplay = false
        _ = try await engine.load(url: fixtureURL("transcode-vp9.webm"), options: off)
        #expect(engine.transcodeRouteReceiverAtLoad == nil)
    }
}

/// A measurement, not a pass/fail: `AETHER_TRANSCODE_MEASURE=<file>[:<file>...] swift test --filter
/// AirPlayTranscodeMeasure` serves each file whole through the route and prints how fast the route ran
/// against the title's length, what it wrote, and the process's peak footprint over its own baseline.
@Suite("AirPlay transcode route: measurement", .serialized, .timeLimit(.minutes(20)))
struct AirPlayTranscodeMeasure {

    nonisolated private static var files: [URL] {
        (ProcessInfo.processInfo.environment["AETHER_TRANSCODE_MEASURE"] ?? "")
            .split(separator: ":").map { URL(fileURLWithPath: String($0)) }
    }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    @Test("throughput, bit rate and peak footprint", .enabled(if: !files.isEmpty, "set AETHER_TRANSCODE_MEASURE"))
    func measure() throws {
        for file in Self.files {
            let baseline = Self.footprint()
            let peak = Mutex<UInt64>(baseline)
            let sampling = Mutex(true)
            let sampler = Thread {
                while sampling.withLock({ $0 }) {
                    let now = Self.footprint()
                    peak.withLock { $0 = max($0, now) }
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }
            sampler.start()
            let engine = HLSVideoEngine(url: file, dvModeAvailable: false, videoTranscode: .hevc)
            let started = DispatchTime.now().uptimeNanoseconds
            _ = try engine.start()
            let mediaURL = try #require(engine.mediaPlaylistURL)
            let lines = try String(contentsOf: mediaURL, encoding: .utf8)
                .split(whereSeparator: \.isNewline).map(String.init)
            let uris = lines.filter { $0.hasSuffix(".mp4") && !$0.hasPrefix("#") }
            let duration = lines.filter { $0.hasPrefix("#EXTINF:") }
                .compactMap { Double($0.dropFirst("#EXTINF:".count).split(separator: ",").first ?? "") }
                .reduce(0, +)
            var bytes = 0
            var frames = 0
            var firstSegmentSeconds = 0.0
            for (index, uri) in uris.enumerated() {
                let data = try Data(contentsOf: mediaURL.deletingLastPathComponent().appendingPathComponent(uri))
                if index == 0 {
                    firstSegmentSeconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
                }
                bytes += data.count
                frames += BoxReader(data: data).videoRuns().flatMap(\.sync).count
            }
            let wall = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
            let status = engine.videoTranscodeStatus
            engine.stop()
            sampling.withLock { $0 = false }
            let peakBytes = peak.withLock { $0 }
            print(String(
                format: "MEASURE %@: %dx%d %@ target %d kb/s | %.1f s of video in %.1f s (%.1fx realtime, "
                    + "%.1f ms a frame, %d frames) | first segment after %.2f s | served %.0f kb/s with audio | "
                    + "peak footprint +%.0f MiB over a %.0f MiB baseline",
                file.lastPathComponent, status?.width ?? 0, status?.height ?? 0,
                status?.isTenBit == true ? "10-bit" : "8-bit", (status?.bitRate ?? 0) / 1000,
                duration, wall, duration / wall, wall * 1000 / Double(max(frames, 1)), frames, firstSegmentSeconds,
                Double(bytes) * 8 / 1000 / max(duration, 0.001),
                Double(peakBytes - min(baseline, peakBytes)) / 1_048_576, Double(baseline) / 1_048_576))
        }
    }
}
