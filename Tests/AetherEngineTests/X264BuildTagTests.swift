import CoreGraphics
import CoreVideo
import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// An H.264 High 4:4:4 Predictive film from x264 148 smeared on an Apple TV when the software path opened
/// it at 29 s: the decoder never saw the first picture's SEI that names the build.
@Suite("The x264 build of the first picture", .timeLimit(.minutes(3)))
struct X264BuildTagTests {

    private func build(in text: String) -> Int? {
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBytes { X264BuildTag.build(in: $0) }
    }

    @Test("the build is read from the SEI text")
    func readsTheBuild() {
        #expect(build(in: "\u{0}\u{0}\u{1}\u{6}\u{5}x264 - core 148 r2643 5c65704 - H.264/MPEG-4 AVC codec") == 148)
        #expect(build(in: "x264 - core 164 r3108") == 164)
    }

    @Test("no build without the text or without digits after it")
    func noBuildWithoutTheText() {
        #expect(build(in: "Lavc60.31.102 libx265") == nil)
        #expect(build(in: "x264 - core r2643") == nil)
        #expect(build(in: "x264 - cor") == nil)
        #expect(build(in: "") == nil)
    }

    @Test("only H.264 4:4:4 profiles ask for the build")
    func onlyTheFourFourFourProfiles() {
        #expect(X264BuildTag.matters(codecID: AV_CODEC_ID_H264, profile: 244))
        #expect(X264BuildTag.matters(codecID: AV_CODEC_ID_H264, profile: 44 | 0x800))
        #expect(!X264BuildTag.matters(codecID: AV_CODEC_ID_H264, profile: 100))
        #expect(!X264BuildTag.matters(codecID: AV_CODEC_ID_H264, profile: 122))
        #expect(!X264BuildTag.matters(codecID: AV_CODEC_ID_H264, profile: -99))
        #expect(!X264BuildTag.matters(codecID: AV_CODEC_ID_HEVC, profile: 244))
    }

    @Test("the decoder option goes to H.264 only, and only with a build")
    func theDecoderOption() {
        #expect(X264BuildTag.decoderOption(codecID: AV_CODEC_ID_H264, build: 148) == "148")
        #expect(X264BuildTag.decoderOption(codecID: AV_CODEC_ID_H264, build: nil) == nil)
        #expect(X264BuildTag.decoderOption(codecID: AV_CODEC_ID_H264, build: -1) == nil)
        #expect(X264BuildTag.decoderOption(codecID: AV_CODEC_ID_HEVC, build: 148) == nil)
    }

    @Test("libavcodec's H.264 decoder takes the option")
    func libavcodecTakesTheOption() throws {
        let codec = try #require(avcodec_find_decoder(AV_CODEC_ID_H264))
        var context = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&context) }
        var options: OpaquePointer?
        av_dict_set(&options, X264BuildTag.decoderOptionName, "148", 0)
        defer { av_dict_free(&options) }
        #expect(avcodec_open2(context, codec, &options) >= 0)
        #expect(av_dict_count(options) == 0, "an option the decoder does not know is handed back unused")
    }

    private struct Read: Equatable {
        let streamIndex: Int32
        let pts: Int64
        let dts: Int64
        let size: Int32
    }

    private func openTinyStream(profile: Int32?) throws -> Demuxer {
        let demuxer = Demuxer()
        try demuxer.open(reader: TinyTransportStreamFixture.LiveReader(), formatHint: "mpegts")
        if let profile {
            _ = demuxer.withStream(at: demuxer.videoStreamIndex) { $0.pointee.codecpar?.pointee.profile = profile }
        }
        return demuxer
    }

    private func reads(_ demuxer: Demuxer, _ count: Int) throws -> [Read] {
        var out: [Read] = []
        while out.count < count, let read = try demuxer.readPacket() {
            out.append(Read(streamIndex: read.pointee.stream_index, pts: read.pointee.pts,
                            dts: read.pointee.dts, size: read.pointee.size))
            var packet: UnsafeMutablePointer<AVPacket>? = read
            trackedPacketFree(&packet)
        }
        return out
    }

    @Test("the look at a 4:4:4 stream finds the build and the reader still gets every packet, in order")
    func theLookConsumesNothing() throws {
        let plain = try openTinyStream(profile: nil)
        defer { plain.close() }
        let expected = try reads(plain, 12)
        #expect(expected.count == 12)

        let demuxer = try openTinyStream(profile: 244)
        defer { demuxer.close() }
        let build = try #require(demuxer.x264BuildOfFirstPicture(streamIndex: demuxer.videoStreamIndex))
        #expect(build > 0)
        #expect(demuxer.x264BuildOfFirstPicture(streamIndex: demuxer.videoStreamIndex) == build)
        #expect(try reads(demuxer, 12) == expected, "the look changed what the decoder reads")
    }

    @Test("a stream outside the 4:4:4 profiles is not looked at")
    func otherProfilesAreNotLookedAt() throws {
        let demuxer = try openTinyStream(profile: nil)
        defer { demuxer.close() }
        #expect(demuxer.x264BuildOfFirstPicture(streamIndex: demuxer.videoStreamIndex) == nil)
        #expect(demuxer.x264BuildOfFirstPicture(streamIndex: -1) == nil)
        #expect(demuxer.x264BuildOfFirstPicture(streamIndex: 99) == nil)
    }

    // MARK: - What the build changes

    /// Called on the decoding thread, which is the test's own (`decodesSingleThreaded`).
    private final class Pictures: @unchecked Sendable { var bytes: [Data] = [] }

    /// The pictures from the second keyframe on, decoded by a decoder that never sees the first.
    private func picturesFromTheSecondKeyframe(assuming build: Int?) throws -> [Data] {
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: try Self.clip(build: 148)), formatHint: "matroska")
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        let pictures = Pictures()
        let decoder = SoftwareVideoDecoder()
        decoder.decodesSingleThreaded = true
        decoder.assumedX264Build = build
        try decoder.open(stream: stream) { pixelBuffer, _, _ in
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            var data = Data()
            for plane in 0..<CVPixelBufferGetPlaneCount(pixelBuffer) {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) else { continue }
                // The visible bytes only: 8-bit luma one byte a sample, interleaved chroma two.
                let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, plane) * (plane == 0 ? 1 : 2)
                for row in 0..<CVPixelBufferGetHeightOfPlane(pixelBuffer, plane) {
                    data.append(Data(bytes: base + row * CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane), count: width))
                }
            }
            pictures.bytes.append(data)
        }
        defer { decoder.close() }
        var keyframes = 0
        while let packet = try demuxer.readPacket() {
            if packet.pointee.flags & AV_PKT_FLAG_KEY != 0 { keyframes += 1 }
            if keyframes >= 2 { decoder.decode(packet: packet) }
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&owned)
        }
        decoder.drainForEndOfStream()
        return pictures.bytes
    }

    @Test("a decoder opened past the first picture decodes by the build it was given")
    func theBuildReachesTheDecode() throws {
        let unknown = try picturesFromTheSecondKeyframe(assuming: nil)
        #expect(unknown.count == 2)
        #expect(try picturesFromTheSecondKeyframe(assuming: 165) == unknown, "from build 151 on it is the standard")
        #expect(try picturesFromTheSecondKeyframe(assuming: 148) != unknown)
    }

    @Test("a still past the first picture is decoded by the build that picture names")
    func theBuildReachesAStill() throws {
        func still(build: Int) throws -> Data {
            let context = FrameDecodeContext(reader: DataIOReader(data: try Self.clip(build: build)),
                                             formatHint: "matroska", allowsHardwareDecode: false)
            defer { context.close() }
            try context.ensureOpen()
            let image = try #require(context.decodeFrame(at: 0.09, mode: .snapshot, targetWidth: 48, maxSize: nil,
                                                         isCancelled: { false }))
            return try #require(image.dataProvider?.data) as Data
        }
        let old = try still(build: 148)
        #expect(try still(build: 148) == old)
        #expect(try still(build: 165) != old, "the two clips differ only in the build the first picture names")
    }

    @Test("a scrub still out of the session's packets is decoded by the build the player assumes")
    func theBuildReachesAScrubStill() throws {
        func still(assuming build: Int?) throws -> Data {
            let demuxer = Demuxer()
            try demuxer.open(reader: DataIOReader(data: try Self.clip(build: 148)), formatHint: "matroska")
            defer { demuxer.close() }
            let index = demuxer.videoStreamIndex
            let stream = try #require(demuxer.stream(at: index))
            let timeBase = stream.pointee.time_base
            let extractor = try SoftwareStillExtractor(
                stream: stream, videoStreamIndex: index,
                timeBaseSeconds: Double(timeBase.num) / Double(timeBase.den),
                deinterlace: DeinterlaceConfig(mode: .software), x264Build: build)
            defer { extractor.close() }
            var run: [SoftwareStoredPacket] = []
            var keyframes = 0
            while let packet = try demuxer.readPacket() {
                if packet.pointee.flags & AV_PKT_FLAG_KEY != 0 { keyframes += 1 }
                if keyframes >= 2 { run.append(try SoftwareStoredPacket(copying: packet)) }
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                trackedPacketFree(&owned)
            }
            let image = try #require(extractor.still(from: run, targetPts: 0.12, maxWidth: 48))
            return try #require(image.dataProvider?.data) as Data
        }
        let unknown = try still(assuming: nil)
        #expect(try still(assuming: 165) == unknown, "from build 151 on it is the standard")
        #expect(try still(assuming: 148) != unknown)
    }

    /// The clip with the first picture naming `build`. The coded pictures are the same for every build.
    private static func clip(build: Int) throws -> Data {
        var data = try #require(Data(base64Encoded: labelled148, options: .ignoreUnknownCharacters))
        let range = try #require(data.range(of: Data("x264 - core 148".utf8)))
        data.replaceSubrange(range, with: Data("x264 - core \(build)".utf8))
        return data
    }

    /// Four 48x48 High 4:4:4 Predictive pictures, a keyframe every two, from x264 165 with its build number
    /// rewritten to 148. It is not an old encode: decoded as 148 it is wrong, which shows that the build
    /// reached the decoder. Made with:
    ///
    ///     ffmpeg -f lavfi -i "testsrc2=s=48x48:r=25,noise=alls=6" -frames:v 4 -pix_fmt yuv444p -c:v libx264 \
    ///       -profile:v high444 -preset medium -crf 36 -bitexact \
    ///       -x264-params "8x8dct=1:keyint=2:min-keyint=2:scenecut=0:bframes=0:cabac=1" clip.mkv
    private static let labelled148 = """
    GkXfo6NChoEBQveBAULygQRC84EIQoKIbWF0cm9za2FCh4EEQoWBAhhTgGcBAAAAAAAG2hFNm3TAv4Toz5IgTbuLU6uEFUmpZlOsgaFNu4tTq4QWVK5r
    U6yBzE27jFOrhBJUw2dTrIIBak27jFOrhBxTu2tTrIIGrOwBAAAAAAAAUwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFUmpZqa/hNtymzsq17GDD0JATYCETGF2ZldBhExhdmZEiYhAZAAAAAAAABZUrmtA
    mL+E3JzNQK4BAAAAAAAAideBAXPFiAAAAAAAAAABnIEAIrWcg3VuZIiBAIaPVl9NUEVHNC9JU08vQVZDg4EBI+ODhAJiWgDgkLCBMLqBMJqBAlWwhFW5
    gQFV7oEA7AEAAAAAAAACAABjoq4B9AAK/+EAGGf0AAqRlkN7ARAAAAMAEAAAAwMg8SJkgAEAB2jrwKREhED/+PgAElTDZ9e/hCEEEa5zc85jwItjxYgA
    AAAAAAAAAWfImUWjh0VOQ09ERVJEh4xMYXZjIGxpYngyNjRnyKFFo4hEVVJBVElPTkSHkzAwOjAwOjAwLjE2MDAwMDAwMAAfQ7Z1ROC/hHZB8YXngQCj
    Q4CBAACAAAACawYF//9n3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE0OCByMzIyMiBiMzU2MDVhIC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAt
    IENvcHlsZWZ0IDIwMDMtMjAyNSAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9j
    az0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2
    IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD00IHRo
    cmVhZHM9MSBsb29rYWhlYWRfdGhyZWFkcz0xIHNsaWNlZF90aHJlYWRzPTAgbnI9MCBkZWNpbWF0ZT0xIGludGVybGFjZWQ9MCBibHVyYXlfY29tcGF0
    PTAgY29uc3RyYWluZWRfaW50cmE9MCBiZnJhbWVzPTAgd2VpZ2h0cD0yIGtleWludD0yIGtleWludF9taW49MiBzY2VuZWN1dD0wIGludHJhX3JlZnJl
    c2g9MCByY19sb29rYWhlYWQ9MiByYz1jcmYgbWJ0cmVlPTEgY3JmPTM2LjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3Jh
    dGlvPTEuNDAgYXE9MToxLjAwAIAAAAEJZYiECX+L9cFSvgnjMkfg6sLtRoRstOKJu08HBYOVfO4hKK/o2l5vgdUk+CnkADTAp42zl5jmhYZTsy3yEiRP
    0Q1/cTBxXrLF34EKBRmmLzF31lZbAlnhAD8dKp3VNiqXplAKzXHPPD4JBM2hqy2xTolCelrjNaTJVUnDPaCr/c3J7TZMX2oE3MQZF5e8YPIuJh2Qbqak
    2z7opMMDZPQeKM6Vrw6LWajS8vociwlP9Nw7ugpDdQqfjhKZ8umS/qcqCRb/lsPBk+UbnX3EGhMHfgc+HT/FCPLlefs7L7PH+ebnnQud4PotHXp/o/Gu
    macs4sV3HAC7OLPXKLQBlJb6GOcftRc9AsGowaOPgQAoAAAAAAdBmjsQp4SAo0EegQBQgAAAARZliIICH4n10W4CmH5eX7Y4R6kNFe3NsuHuxftAPd2p
    hJ1wqccfkkh+TW8dUcNG5rzc1NHrqWq80TaJrGc0524mFVjrRrwj8fozgEF95TySt3MUwZmfsKqSAIGnhzonbGRqQgTFxwvF27R7nGHAnVgQZBQzs7Y5
    zZPc/ZyDYSi4A6GDV/6gRtZSe0x74kBDu8X5pyj08LSuyENaIzc3mJ/tGDCHHzErzc8PeQMrdI6oVBXwcnyQ/X6v0yBRgE55f2xS8vc5ra/6mxxjrwyk
    sld5gCa3Q1DdE9IvHjnG/PJqh+BMWjBdV4QfjAdXz987xFAZBasHHYa14L3hUZgavDqRzPWK/V9/7zGF+EIF3mDhNRdwmVf7gaOggQB4AAAAABhBmjsQ
    x/KW9Ge7FS/EmNWOXYQM0y4UioAcU7trqb+EnJE3abuPs4EAt4r3gQHxggHG8IEJu5CzgVC3i/eBAfGCAcbwggOd
    """
}
