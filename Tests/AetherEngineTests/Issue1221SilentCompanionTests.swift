import Testing
import Foundation
@testable import AetherEngine

/// AE#1221: a Pluto TV channel played fine on the native bypass, the #168 watchdog rerouted it anyway,
/// and the ingest failed because the demuxed audio rendition opened on a bumper segment whose PMT named
/// no audio. The failed reroute was remembered, so every retry failed the same way in half a second.
/// These pin the three pieces: the watchdog's second witness, the verdict memory's new `forget`, and the
/// companion reader stepping over leading segments without audio.
@Suite("AE#1221 silent companion and the watchdog", .offCooperativePool, .timeLimit(.minutes(3)))
struct Issue1221SilentCompanionTests {

    // MARK: - Synthetic MPEG-TS

    /// One 188-byte packet carrying a PSI section on `pid`, padded with 0xFF.
    private static func psiPacket(pid: UInt16, section: [UInt8]) -> [UInt8] {
        var p: [UInt8] = [0x47, 0x40 | UInt8(pid >> 8), UInt8(pid & 0xFF), 0x10, 0x00] + section
        p += [UInt8](repeating: 0xFF, count: 188 - p.count)
        return p
    }

    /// A PMT section listing `streamTypes`, each on its own PID with no descriptors. The CRC is not
    /// checked by the classifier, so four zero bytes stand in for it.
    private static func pmtSection(streamTypes: [UInt8]) -> [UInt8] {
        var streams: [UInt8] = []
        for (i, type) in streamTypes.enumerated() {
            let pid = UInt16(0x100 + i)
            streams += [type, 0xE0 | UInt8(pid >> 8), UInt8(pid & 0xFF), 0xF0, 0x00]
        }
        let body: [UInt8] = [0x00, 0x01, 0xC1, 0x00, 0x00, 0xE1, 0x00, 0xF0, 0x00] + streams + [0, 0, 0, 0]
        return [0x02, 0xB0 | UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body
    }

    private static let pat: [UInt8] = psiPacket(
        pid: 0, section: [0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xF0, 0x00, 0, 0, 0, 0])

    /// PAT, PMT and a few null packets; `marker` lands in the null payload so tests can tell segments apart.
    static func segment(streamTypes: [UInt8], marker: UInt8) -> Data {
        var bytes = pat + psiPacket(pid: 0x1000, section: pmtSection(streamTypes: streamTypes))
        for _ in 0..<3 {
            bytes += [0x47, 0x1F, 0xFF, 0x10] + [UInt8](repeating: marker, count: 184)
        }
        return Data(bytes)
    }

    // MARK: - PMT verdict

    @Test("a PMT with only H.264 declares no audio")
    func videoOnlyPMT() {
        #expect(TransportStreamAudioPresence.classify(Self.segment(streamTypes: [0x1B], marker: 1)) == .noAudio)
        #expect(TransportStreamAudioPresence.classify(Self.segment(streamTypes: [0x1B, 0x15], marker: 1)) == .noAudio,
                "timed ID3 next to the video is still no audio")
    }

    @Test("AAC, AC-3 and private data may all carry audio")
    func audioOrUnknownPMT() {
        for type: UInt8 in [0x0F, 0x81, 0x87, 0x06, 0x11] {
            #expect(TransportStreamAudioPresence.classify(Self.segment(streamTypes: [type], marker: 1)) == .mayCarryAudio,
                    "stream type \(type)")
        }
        #expect(TransportStreamAudioPresence.classify(Self.segment(streamTypes: [0x1B, 0x0F], marker: 1)) == .mayCarryAudio)
    }

    @Test("a second PMT that names audio keeps the segment, whatever the first one said")
    func everyPMTCounts() {
        let silent = Self.segment(streamTypes: [0x1B], marker: 1)
        let audible = Self.segment(streamTypes: [0x0F], marker: 2)
        #expect(TransportStreamAudioPresence.classify(silent + audible) == .mayCarryAudio)
    }

    @Test("only the head of a segment is read")
    func scanStopsAtTheLimit() {
        let filler = Data([UInt8](repeating: 0, count: 188).enumerated().map { $0.offset == 0 ? 0x47 : 0xFF })
        let packets = TransportStreamAudioPresence.scanLimit / 188 + 1
        let late = Data((0..<packets).flatMap { _ in filler }) + Self.segment(streamTypes: [0x1B], marker: 1)
        #expect(TransportStreamAudioPresence.classify(late) == .inconclusive)
    }

    @Test("bytes without a PMT, or not TS at all, prove nothing")
    func inconclusive() {
        #expect(TransportStreamAudioPresence.classify(Data(Self.pat)) == .inconclusive)
        #expect(TransportStreamAudioPresence.classify(Data(repeating: 0xFF, count: 400)) == .inconclusive)
        #expect(TransportStreamAudioPresence.classify(Data()) == .inconclusive)
    }

    // MARK: - Watchdog and memory

    @Test("a decoded picture keeps the native session even with no video track listed")
    func presentationSizeDisarms() {
        var dog = RemoteHLSIngestFallback.Watchdog(graceTicks: 2)
        let seen = dog.tick(videoTrackCount: 0, presentsVideo: true, variantsAdvertiseVideo: true)
        #expect(seen == .disarm)
        var blind = RemoteHLSIngestFallback.Watchdog(graceTicks: 2)
        let first = blind.tick(videoTrackCount: 0, presentsVideo: false, variantsAdvertiseVideo: true)
        let second = blind.tick(videoTrackCount: 0, presentsVideo: false, variantsAdvertiseVideo: true)
        #expect(first == .keepWaiting)
        #expect(second == .fire, "no track and no picture is still the #168 shape")
    }

    @Test("the probe's HEVC-in-TS verdict outranks a presentation size")
    func probeEvidenceBeforePresentationSize() {
        var dog = RemoteHLSIngestFallback.Watchdog(graceTicks: 8)
        let verdict = dog.tick(videoTrackCount: 0, presentsVideo: true, variantsAdvertiseVideo: true,
                               carriageEvidence: .transportStreamHEVC)
        #expect(verdict == .fire)
    }

    @Test("only a stream the ingest opened and could not play is remembered, never a network failure")
    func streamShapedFailures() {
        typealias E = HLSVideoEngine.HLSVideoEngineError
        #expect(RemoteHLSIngestFallback.ingestFailureIsStreamShaped(
            E.openFailed(reason: HLSVideoEngine.companionWithoutAudioReason)))
        #expect(RemoteHLSIngestFallback.ingestFailureIsStreamShaped(E.noVideoStream))
        #expect(!RemoteHLSIngestFallback.ingestFailureIsStreamShaped(
            E.openFailed(reason: "demuxed-audio companion produced no classifiable first segment")),
            "a companion whose ingest died is the origin's moment")
        #expect(!RemoteHLSIngestFallback.ingestFailureIsStreamShaped(URLError(.timedOut)))
        #expect(!RemoteHLSIngestFallback.ingestFailureIsStreamShaped(HLSIngestError.ingestStalled))
    }

    // MARK: - Companion reader

    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var data = Data()
        var done = false
    }

    private func drain(_ reader: any IOReader) async throws -> Data {
        let box = Box()
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 32 * 1024)
            while true {
                let n = buf.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32($0.count)) }
                if n <= 0 { break }
                box.lock.withLock { box.data.append(contentsOf: buf[0..<Int(n)]) }
            }
            box.lock.withLock { box.done = true }
        }
        try await waitFor { box.lock.withLock { box.done } }
        return box.lock.withLock { box.data }
    }

    private static func playlist(segments: Int) -> Data {
        Data((["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:4", "#EXT-X-MEDIA-SEQUENCE:0"]
              + (0..<segments).flatMap { ["#EXTINF:4.0,", "seg\($0).ts"] } + ["#EXT-X-ENDLIST"])
            .joined(separator: "\n").utf8)
    }

    private func serve(_ origin: RangeFilesOrigin, _ segments: [Data]) {
        origin.serve("/a/audio.m3u8", Self.playlist(segments: segments.count))
        for (k, bytes) in segments.enumerated() { origin.serve("/a/seg\(k).ts", bytes, contentType: "video/mp2t") }
    }

    @Test("a companion steps over a leading bumper without audio and starts on the first segment with it")
    func companionSkipsLeadingBumper() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        let bumper = Self.segment(streamTypes: [0x1B], marker: 0xB0)
        let audio = (1...2).map { Self.segment(streamTypes: [0x0F], marker: UInt8($0)) }
        serve(origin, [bumper] + audio)

        let reader = HLSLiveIngestReader(
            playlistURL: try #require(URL(string: origin.baseURL + "/a/audio.m3u8")),
            httpHeaders: [:], role: .companionAudio)
        defer { reader.close() }
        #expect(reader.resolveSegmentFormatHint() == "mpegts")
        #expect(try await drain(reader) == audio.reduce(Data(), +))
    }

    @Test("past the cap the silent segments go through, so a rendition that never carries audio fails as before")
    func companionSkipIsBounded() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        let cap = HLSLiveIngestReader.maxSilentLeadingSegments
        let silent = (0...cap).map { Self.segment(streamTypes: [0x1B], marker: UInt8(0xB0 + $0)) }
        serve(origin, silent)

        let reader = HLSLiveIngestReader(
            playlistURL: try #require(URL(string: origin.baseURL + "/a/audio.m3u8")),
            httpHeaders: [:], role: .companionAudio)
        defer { reader.close() }
        // An ENDLIST join takes only the last few segments; start at the top so all of them are read.
        reader.setJoinsAtPlaylistStart(true)
        let got = try await drain(reader)
        #expect(got == silent[cap], "got \(got.count) bytes, terminal \(String(describing: reader.terminalError))")
    }

    @Test("the main video reader never skips a segment")
    func mainVideoKeepsEverySegment() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        let video = (0..<2).map { Self.segment(streamTypes: [0x1B], marker: UInt8($0)) }
        serve(origin, video)

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/a/audio.m3u8")))
        defer { reader.close() }
        #expect(try await drain(reader) == video.reduce(Data(), +))
    }
}
