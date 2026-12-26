import Testing
import Foundation
@testable import AetherEngine
import AetherLibavcodec
import CoreMedia

/// Local-only, like the other media suites: the inputs and `ffmpeg -c copy -f spdif` output live under
/// `Fixtures/user/iec61937`. Regenerate with:
///
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0" -t 1 -c:a ac3 -b:a 448k tone51.ac3
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=7.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0|SL=c0|SR=c0" -t 1 -c:a eac3 -b:a 768k tone71.eac3
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0" -t 1 -c:a dca -strict -2 tone51.dts
///     ffmpeg -f lavfi -i "sine=f=440:r=48000,pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0" -t 1 -c:a truehd -strict -2 tone51.thd
///     ffmpeg -i fate-suite/dts/master_audio_7.1_24bit.dts -c copy -t 1 ma71.dts
///     for f in *.ac3 *.eac3 *.dts *.ec3 *.thd; do ffmpeg -i $f -c copy -f spdif $f.spdif; done
///     ffmpeg -i ma71.dts -c copy -f spdif -dtshd_rate 192000 -dtshd_fallback_time 0 ma71.dts.hd.spdif
///     ffmpeg -i <a DTS:X track whose peaks overflow type IV at 192 kHz> -c copy -t 3 dtsx-overflow.dts
///     ffmpeg -i dtsx-overflow.dts -c copy -f spdif -dtshd_rate 192000 -dtshd_fallback_time 0 dtsx-overflow.dts.hd.spdif
///     for f in ma71 dtsx-overflow; do ffmpeg -i $f.dts -c copy -f spdif -dtshd_rate 768000 -dtshd_fallback_time 0 $f.dts.hbr.spdif; done
///
/// `joc.ec3` is any E-AC-3 JOC elementary stream.
private func iecFixture(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/user/iec61937").appendingPathComponent(name)
}

private func iecFixturesExist() -> Bool {
    FileManager.default.fileExists(atPath: iecFixture("tone51.ac3.spdif").path)
}

@Suite("SpdifMuxer writes what ffmpeg -f spdif writes", .timeLimit(.minutes(3)),
       .enabled(if: iecFixturesExist(), "generate Fixtures/user/iec61937 (see the comment above)"))
struct SpdifMuxerTests {

    @Test("byte for byte", arguments: [
        ("tone51.ac3", "tone51.ac3.spdif", SpdifMuxer.Codec.ac3),
        ("tone71.eac3", "tone71.eac3.spdif", .eac3),
        ("joc.ec3", "joc.ec3.spdif", .eac3),
        ("tone51.dts", "tone51.dts.spdif", .dts),
        ("ma71.dts", "ma71.dts.spdif", .dts),
        ("ma71.dts", "ma71.dts.hd.spdif", .dtsHD),
        // Frames too large for type IV go as their core, each on its own (AE#1302).
        ("dtsx-overflow.dts", "dtsx-overflow.dts.hd.spdif", .dtsHD),
        // The same over HDMI high bit rate: eight channels at 192 kHz, room for the frames above.
        ("ma71.dts", "ma71.dts.hbr.spdif", .dtsHDHighBitRate),
        ("dtsx-overflow.dts", "dtsx-overflow.dts.hbr.spdif", .dtsHDHighBitRate),
        ("tone51.thd", "tone51.thd.spdif", .trueHD),
    ])
    func matches(name: String, reference: String, codec: SpdifMuxer.Codec) throws {
        let input = iecFixture(name)
        try #require(FileManager.default.fileExists(atPath: input.path), "missing \(name)")
        let expected = try Data(contentsOf: iecFixture(reference))

        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: input)
        let index = demuxer.audioStreamIndex
        let stream = try #require(demuxer.stream(at: index))
        let muxer = try SpdifMuxer(codec: codec, codecpar: stream.pointee.codecpar)
        var produced = [UInt8]()
        while let pkt = try demuxer.readPacket() {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            defer { trackedPacketFree(&p) }
            guard pkt.pointee.stream_index == index, pkt.pointee.size > 0 else { continue }
            produced.append(contentsOf: try muxer.write(pkt))
        }
        #expect(produced.count % muxer.bytesPerFrame == 0)
        #expect(produced.count == expected.count)
        let firstDifference = zip(produced, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset
        #expect(firstDifference == nil, "first differing byte at \(firstDifference ?? -1)")
    }

    @Test("ignoring dialnorm changes the bursts and leaves the packet the audio tap decodes alone",
          arguments: [("tone51.ac3", SpdifMuxer.Codec.ac3), ("joc.ec3", .eac3)])
    func ignoresDialnorm(name: String, codec: SpdifMuxer.Codec) throws {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: iecFixture(name))
        let index = demuxer.audioStreamIndex
        let stream = try #require(demuxer.stream(at: index))
        let muxer = try SpdifMuxer(codec: codec, codecpar: stream.pointee.codecpar, ignoresDialnorm: true)
        // Give each packet a level other than -31 first, whatever the fixture carries.
        var bursts = 0
        while let pkt = try demuxer.readPacket(), bursts < 4 {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            defer { trackedPacketFree(&p) }
            guard pkt.pointee.stream_index == index, pkt.pointee.size > 16, let data = pkt.pointee.data else { continue }
            #expect(av_packet_make_writable(pkt) >= 0)
            // The last bit of the level in AC-3 5.1, the third one in E-AC-3.
            let (position, bit): (Int, UInt8) = codec == .eac3 ? (5, 0x01) : (7, 0x08)
            data[position] &= ~bit
            let before = Array(UnsafeBufferPointer(start: pkt.pointee.data, count: Int(pkt.pointee.size)))
            let burst = try muxer.write(pkt)
            #expect(Array(UnsafeBufferPointer(start: pkt.pointee.data, count: Int(pkt.pointee.size))) == before)
            guard !burst.isEmpty else { continue }
            bursts += 1
            // Behind the 8 byte preamble, as little-endian words.
            #expect(burst[8 + (position ^ 1)] & bit == bit)
        }
        #expect(bursts == 4)
    }

    @Test("a reset in the middle leaves only whole E-AC-3 bursts")
    func resetLeavesWholeBursts() throws {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: iecFixture("tone71.eac3"))
        let index = demuxer.audioStreamIndex
        let stream = try #require(demuxer.stream(at: index))
        let muxer = try SpdifMuxer(codec: .eac3, codecpar: stream.pointee.codecpar)
        var outputs: [Int] = []
        while let pkt = try demuxer.readPacket(), outputs.count < 8 {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            defer { trackedPacketFree(&p) }
            guard pkt.pointee.stream_index == index else { continue }
            if outputs.count == 1 { try muxer.reset() }
            outputs.append(try muxer.write(pkt).count)
        }
        #expect(outputs.allSatisfy { $0 == 0 || $0 == 24576 })
    }

    @Test("a pause burst is Pa Pb Pc=3 Pd=32, the gap, and zeros up to the next one")
    func pauseBurstLayout() throws {
        let bytes = try #require(SoftwareBitstreamPassthrough.pauseBursts(frames: 7, channels: 2, gapSourceSamples: 480))
        #expect(bytes.count == 28)
        #expect(Array(bytes[0..<12]) == [0x72, 0xF8, 0x1F, 0x4E, 0x03, 0x00, 0x20, 0x00, 0xE0, 0x01, 0x00, 0x00])
        #expect(Array(bytes[12..<24]) == Array(bytes[0..<12]))
        #expect(Array(bytes[24...]) == [0, 0, 0, 0])
        #expect(SoftwareBitstreamPassthrough.pauseBursts(frames: 7, channels: 8, gapSourceSamples: 480) == nil)
    }

    @Test("a hole in the stream goes out as pause bursts, and the bursts after it stay in place")
    func holeBecomesPause() throws {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: iecFixture("tone51.ac3"))
        let index = demuxer.audioStreamIndex
        let stream = try #require(demuxer.stream(at: index))
        let tb = stream.pointee.time_base
        let producer = try SoftwareBitstreamPassthrough(stream: stream, codec: .ac3)
        // 100 ms cut out after the twelfth frame, behind the 300 ms of pause bursts a run starts with.
        let shift = Int64(0.1 * Double(tb.den) / Double(tb.num))
        var stamps: [(start: Int64, frames: Int, firstWord: UInt16)] = []
        var count = 0
        while let pkt = try demuxer.readPacket(), count < 16 {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            defer { trackedPacketFree(&p) }
            guard pkt.pointee.stream_index == index else { continue }
            if count >= 12 { pkt.pointee.pts += shift; pkt.pointee.dts += shift }
            for buffer in producer.decode(packet: pkt) {
                let block = try #require(CMSampleBufferGetDataBuffer(buffer))
                var head = [UInt8](repeating: 0, count: 6)
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 6, destination: &head)
                stamps.append((CMSampleBufferGetPresentationTimeStamp(buffer).value,
                               CMSampleBufferGetNumSamples(buffer), UInt16(head[4]) | UInt16(head[5]) << 8))
            }
            count += 1
        }
        #expect(stamps.count == 17)
        #expect(stamps.prefix(10).allSatisfy { $0.firstWord == 3 }, "the lead-in is pause bursts")
        let pause = try #require(stamps.first { $0.firstWord == 3 && $0.frames == 4800 })
        #expect(pause.start == 12 * 1536)
        #expect(pause.frames == 4800)
        for (a, b) in zip(stamps, stamps.dropFirst()) { #expect(a.start + Int64(a.frames) == b.start) }
    }

    @Test("the policy sends the DTS core and keeps TrueHD decoded unless lossless and eight channels")
    func codecChoice() {
        let core = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed)
        #expect(core.codec(for: AV_CODEC_ID_AC3, sampleRate: 48_000) == .ac3)
        #expect(core.codec(for: AV_CODEC_ID_EAC3, sampleRate: 48_000) == .eac3)
        #expect(core.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == .dts)
        #expect(core.codec(for: AV_CODEC_ID_TRUEHD, sampleRate: 48_000) == nil)
        #expect(core.codec(for: AV_CODEC_ID_AAC, sampleRate: 48_000) == nil)
        #expect(BitstreamPassthroughPolicy.off.codec(for: AV_CODEC_ID_AC3, sampleRate: 48_000) == nil)

        let lossless = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed.union(BitstreamCodec.lossless))
        #expect(lossless.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS, sampleRate: 48_000) == .dts)
        #expect(lossless.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA_X, sampleRate: 48_000) == .dtsHD)
        #expect(lossless.candidate(for: AV_CODEC_ID_TRUEHD, sampleRate: 48_000) == .trueHD)
        #expect(lossless.codec(for: AV_CODEC_ID_TRUEHD, sampleRate: 48_000) == nil, "eight channels never asked")
        let eight = SpdifMuxer.Codec.trueHD.transport(sourceSampleRate: 48_000)
        #expect(eight == BitstreamTransport(sampleRate: 192_000, channels: 8))
        var granted = lossless
        granted.checkedTransports[eight] = true
        #expect(granted.codec(for: AV_CODEC_ID_TRUEHD, sampleRate: 48_000) == .trueHD)

        let stereo192 = SpdifMuxer.Codec.eac3.transport(sourceSampleRate: 48_000)
        var refused = core
        refused.checkedTransports[stereo192] = false
        #expect(refused.codec(for: AV_CODEC_ID_EAC3, sampleRate: 48_000) == nil, "the session ran at another rate")
        #expect(refused.codec(for: AV_CODEC_ID_AC3, sampleRate: 48_000) == .ac3, "a 48 kHz transport is its own")
        let track = { (codec: String, profile: String?, dtsx: Bool) in
            TrackInfo(id: 1, name: "", codec: codec, language: nil, isDefault: true, sampleRate: 48_000,
                      profile: profile, isDTSX: dtsx)
        }
        #expect(core.codec(for: track("dts", "DTS-HD MA", false)) == .dts)
        #expect(lossless.codec(for: track("dts", "DTS-HD MA", false)) == .dtsHD)
        #expect(lossless.codec(for: track("dts", "DTS-HD MA + DTS:X", true)) == .dtsHD)
        #expect(lossless.codec(for: track("dts", nil, true)) == .dts, "isDTSX alone is not what the factory sees")
        #expect(lossless.codec(for: track("dts", "DTS", false)) == .dts)
        #expect(granted.codec(for: track("truehd", nil, false)) == .trueHD)
        #expect(core.codec(for: track("truehd", nil, false)) == nil)
        #expect(SpdifMuxer.Codec.eac3.outputSampleRate(sourceSampleRate: 48_000) == 192_000)
        #expect(SpdifMuxer.Codec.trueHD.channels == 8)
    }

    @Test("DTS-HD goes over eight channels only when asked for, and only once tvOS granted them")
    func dtsHDOverHighBitRate() {
        var hbr = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed.union(BitstreamCodec.lossless), dtsHDOverHighBitRate: true)
        #expect(hbr.candidate(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA_X, sampleRate: 48_000)
                == .dtsHDHighBitRate)
        #expect(hbr.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == .dtsHD,
                "eight channels never asked, so stereo")
        let eight = SpdifMuxer.Codec.dtsHDHighBitRate.transport(sourceSampleRate: 48_000)
        #expect(eight == BitstreamTransport(sampleRate: 192_000, channels: 8))
        hbr.checkedTransports[eight] = false
        #expect(hbr.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == .dtsHD,
                "eight channels refused, so stereo")
        #expect(hbr.mightSend(AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000))
        let stereo = SpdifMuxer.Codec.dtsHD.transport(sourceSampleRate: 48_000)
        hbr.checkedTransports[stereo] = false
        #expect(hbr.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == .dts,
                "neither 192 kHz transport taken, so the core at 48 kHz")
        #expect(hbr.mightSend(AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000))
        hbr.checkedTransports[SpdifMuxer.Codec.dts.transport(sourceSampleRate: 48_000)] = false
        #expect(hbr.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == nil,
                "no transport left")
        #expect(!hbr.mightSend(AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000))
        hbr.checkedTransports = [eight: true]
        #expect(hbr.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == .dtsHDHighBitRate)
        #expect(hbr.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS, sampleRate: 48_000) == .dts,
                "a plain DTS track has nothing for the wide transport")
        let coreOnly = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed, dtsHDOverHighBitRate: true)
        #expect(coreOnly.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == .dts)
        #expect(SpdifMuxer.Codec.dtsHDHighBitRate.channels == 8)
    }

    @Test("DTS-HD a sink capped at 48 kHz refuses goes as its core, never as a core nobody asked for")
    func dtsHDStepsDownToItsCore() {
        let stereo192 = SpdifMuxer.Codec.dtsHD.transport(sourceSampleRate: 48_000)
        var capped = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed.union(BitstreamCodec.lossless))
        capped.checkedTransports[stereo192] = false
        #expect(capped.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA_X, sampleRate: 48_000) == .dts)
        #expect(SpdifMuxer.Codec.dts.transport(sourceSampleRate: 48_000)
                == BitstreamTransport(sampleRate: 48_000, channels: 2))
        var hdOnly = BitstreamPassthroughPolicy(codecs: [.dtsHD])
        hdOnly.checkedTransports[stereo192] = false
        #expect(hdOnly.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == nil,
                "the core was not asked for, so the track decodes")
        #expect(capped.codec(for: AV_CODEC_ID_TRUEHD, sampleRate: 48_000) == nil, "TrueHD has no core to send")
    }

    @Test("with the option on, DTS:X decodes instead of going in stereo, and other DTS still goes")
    func dtsXDecodesInsteadOfStereo() {
        let all = BitstreamCodec.compressed.union(BitstreamCodec.lossless)
        let x = AV_PROFILE_DTS_HD_MA_X, imax = AV_PROFILE_DTS_HD_MA_X_IMAX
        func codec(_ policy: BitstreamPassthroughPolicy, _ profile: Int32) -> SpdifMuxer.Codec? {
            policy.codec(for: AV_CODEC_ID_DTS, profile: profile, sampleRate: 48_000)
        }
        #expect(codec(BitstreamPassthroughPolicy(codecs: all), x) == .dtsHD, "off by default")

        let stereo = BitstreamPassthroughPolicy(codecs: all, decodesDTSX: true)
        #expect(codec(stereo, x) == nil)
        #expect(codec(stereo, imax) == nil)
        #expect(!stereo.mightSend(AV_CODEC_ID_DTS, profile: x, sampleRate: 48_000))
        #expect(codec(stereo, AV_PROFILE_DTS_HD_MA) == .dtsHD)
        #expect(codec(stereo, AV_PROFILE_DTS) == .dts)

        let coreOnly = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed, decodesDTSX: true)
        #expect(codec(coreOnly, x) == nil, "not as its core either")
        #expect(codec(coreOnly, AV_PROFILE_DTS_HD_MA) == .dts)

        var wide = BitstreamPassthroughPolicy(codecs: all, dtsHDOverHighBitRate: true, decodesDTSX: true)
        let eight = SpdifMuxer.Codec.dtsHDHighBitRate.transport(sourceSampleRate: 48_000)
        #expect(wide.mightSend(AV_CODEC_ID_DTS, profile: x, sampleRate: 48_000), "eight channels not asked yet")
        wide.checkedTransports[eight] = true
        #expect(codec(wide, x) == .dtsHDHighBitRate, "eight channels carry every frame")
        wide.checkedTransports[eight] = false
        #expect(codec(wide, x) == nil, "refused, so it decodes instead of stepping down")
        #expect(!wide.mightSend(AV_CODEC_ID_DTS, profile: x, sampleRate: 48_000))
        #expect(codec(wide, AV_PROFILE_DTS_HD_MA) == .dtsHD)
    }

    @Test("a published DTS:X track gets the answer its codec parameters get", arguments: [
        AV_PROFILE_DTS_HD_MA_X, AV_PROFILE_DTS_HD_MA_X_IMAX, AV_PROFILE_DTS_HD_MA, AV_PROFILE_DTS])
    func dtsXTrackMatchesCodecParameters(profile: Int32) throws {
        let name = try #require(VideoStreamFormat.profileName(codecID: AV_CODEC_ID_DTS, profile: profile))
        let track = TrackInfo(id: 1, name: "", codec: "dca", language: nil, isDefault: true,
                              sampleRate: 48_000, profile: name)
        #expect(BitstreamPassthroughPolicy.source(of: track)?.profile == profile)
        let policy = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed.union(BitstreamCodec.lossless),
                                                decodesDTSX: true)
        #expect(policy.codec(for: track) == policy.codec(for: AV_CODEC_ID_DTS, profile: profile, sampleRate: 48_000))
    }

    @Test("the undocumented media clock property is only set when built in and asked for")
    func mediaClockIsOptIn() {
        var options = LoadOptions()
        let builtIn = AetherEngine.OptionalComponent.bitstreamMediaClock.isBuiltIn
        let env = builtIn && ProcessInfo.processInfo.environment["AETHER_BITSTREAM_REMOTEIO_MEDIA_CLOCK"] != nil
        #expect(BitstreamPassthroughPolicy.mediaClockRequested(by: options) == env)
        #expect(!BitstreamPassthroughPolicy().namesMediaClock)
        options.audioBitstreamMediaClock = true
        #expect(BitstreamPassthroughPolicy.mediaClockRequested(by: options) == builtIn)
    }

    @Test("without the media clock nothing goes over eight channels, even where tvOS grants them")
    func noEightChannelsWithoutTheMediaClock() {
        let eight = SpdifMuxer.Codec.trueHD.transport(sourceSampleRate: 48_000)
        var policy = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed.union(BitstreamCodec.lossless),
                                                dtsHDOverHighBitRate: true, allowsEightChannels: false)
        for checked in [nil, true] as [Bool?] {
            policy.checkedTransports[eight] = checked
            #expect(policy.codec(for: AV_CODEC_ID_TRUEHD, sampleRate: 48_000) == nil)
            #expect(!policy.mightSend(AV_CODEC_ID_TRUEHD, sampleRate: 48_000))
            #expect(policy.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == .dtsHD)
            #expect(policy.codec(for: AV_CODEC_ID_EAC3, sampleRate: 48_000) == .eac3)
        }
    }

    @Test("the output clock is read off the render cycles' rate")
    func outputClockVerdict() {
        #expect(HDMIClockVerdict.judge(cycles: 0, movedCycles: 0) == .unknown)
        #expect(HDMIClockVerdict.judge(cycles: HDMIClockVerdict.cyclesNeeded - 1, movedCycles: 0) == .unknown)
        #expect(HDMIClockVerdict.judge(cycles: HDMIClockVerdict.cyclesNeeded, movedCycles: 0) == .timeSync)
        #expect(HDMIClockVerdict.judge(cycles: HDMIClockVerdict.movedCyclesNeeded,
                                       movedCycles: HDMIClockVerdict.movedCyclesNeeded) == .hdmi)
        #expect(HDMIClockVerdict.judge(cycles: 1, movedCycles: 1) == .unknown)
        #expect(HDMIClockVerdict.judge(cycles: 20, movedCycles: 1) == .timeSync, "one odd cycle proves nothing")
        #expect(HDMIClockVerdict.moved(rateScalar: 1.0000023))
        #expect(!HDMIClockVerdict.moved(rateScalar: 1))
        #expect(!HDMIClockVerdict.moved(rateScalar: 0), "an unset scalar")
    }

    @Test("the load option asks for DTS-HD over eight channels")
    func dtsHDHighBitRateOption() {
        var options = LoadOptions()
        let env = ProcessInfo.processInfo.environment["AETHER_BITSTREAM_DTSHD_HBR"] != nil
        #expect(BitstreamPassthroughPolicy.dtsHDOverHighBitRateRequested(by: options) == env)
        options.audioBitstreamDTSHDHighBitRate = true
        #expect(BitstreamPassthroughPolicy.dtsHDOverHighBitRateRequested(by: options))
    }

    @Test("passthrough leaves DTS Express and source rates without a transport to the decoder")
    func decodesWhatHasNoTransport() {
        let lossless = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed.union(BitstreamCodec.lossless))
        #expect(lossless.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_EXPRESS, sampleRate: 48_000) == nil)
        #expect(lossless.codec(for: TrackInfo(id: 1, name: "", codec: "dts", language: nil, isDefault: true,
                                              sampleRate: 48_000, profile: "DTS Express")) == nil)
        #expect(lossless.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_96_24, sampleRate: 96_000) == nil)
        #expect(lossless.codec(for: AV_CODEC_ID_AC3, sampleRate: 32_000) == nil)
        #expect(lossless.codec(for: AV_CODEC_ID_AC3, sampleRate: 44_100) == .ac3)
    }

    @Test("each codec goes through on its own: TrueHD whole with DTS-HD as its core for a Sonos (AE#1327)")
    func codecsChosenOneByOne() {
        var sonos = BitstreamPassthroughPolicy(codecs: [.ac3, .eac3, .dts, .trueHD])
        sonos.checkedTransports[SpdifMuxer.Codec.trueHD.transport(sourceSampleRate: 48_000)] = true
        #expect(sonos.codec(for: AV_CODEC_ID_TRUEHD, sampleRate: 48_000) == .trueHD)
        #expect(sonos.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA_X, sampleRate: 48_000) == .dts)
        #expect(sonos.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == .dts)

        let hdOnly = BitstreamPassthroughPolicy(codecs: [.dtsHD])
        #expect(hdOnly.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA, sampleRate: 48_000) == .dtsHD)
        #expect(hdOnly.codec(for: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS, sampleRate: 48_000) == nil,
                "a plain DTS track has no DTS-HD to send and its core was not asked for")
        #expect(hdOnly.codec(for: AV_CODEC_ID_AC3, sampleRate: 48_000) == nil)

        let dolbyOnly = BitstreamPassthroughPolicy(codecs: [.ac3])
        #expect(dolbyOnly.codec(for: AV_CODEC_ID_AC3, sampleRate: 48_000) == .ac3)
        #expect(dolbyOnly.codec(for: AV_CODEC_ID_EAC3, sampleRate: 48_000) == nil)
        #expect(!BitstreamPassthroughPolicy.off.enabled)
        #expect(dolbyOnly.enabled)
    }

    @Test("the old switches map onto the codec set")
    @available(*, deprecated)
    func shorthandsMapOntoTheSet() {
        var options = LoadOptions()
        #expect(!options.audioBitstreamPassthrough)
        options.audioBitstreamPassthrough = true
        #expect(options.audioBitstreamPassthroughCodecs == BitstreamCodec.compressed)
        options.audioBitstreamPassthroughLossless = true
        #expect(options.audioBitstreamPassthroughCodecs == Set(BitstreamCodec.allCases))
        #expect(options.audioBitstreamPassthroughLossless)
        options.audioBitstreamPassthroughLossless = false
        #expect(options.audioBitstreamPassthroughCodecs == BitstreamCodec.compressed)
        var losslessAlone = LoadOptions()
        losslessAlone.audioBitstreamPassthroughLossless = true
        #expect(losslessAlone.audioBitstreamPassthroughCodecs.isEmpty, "lossless alone never sent anything")
        losslessAlone.audioBitstreamPassthrough = true
        #expect(losslessAlone.audioBitstreamPassthroughCodecs == Set(BitstreamCodec.allCases),
                "lossless set before the main switch still counts")
        var migrating = LoadOptions()
        migrating.audioBitstreamPassthroughLossless = true
        migrating.audioBitstreamPassthroughCodecs = [.ac3, .eac3, .dts, .trueHD]
        #expect(!migrating.audioBitstreamPassthroughLossless)
        migrating.audioBitstreamPassthrough = true
        #expect(migrating.audioBitstreamPassthroughCodecs == [.ac3, .eac3, .dts, .trueHD],
                "an old lossless value never widens a set the host wrote itself")
        options.audioBitstreamPassthroughCodecs = [.ac3, .eac3, .dts, .trueHD]
        #expect(!options.audioBitstreamPassthroughLossless, "DTS-HD is not in, so the old lossless switch reads off")
        options.audioBitstreamPassthrough = false
        #expect(options.audioBitstreamPassthroughCodecs.isEmpty)
    }
}
