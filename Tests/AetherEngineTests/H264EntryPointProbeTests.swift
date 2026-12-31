import Foundation
import Testing
@testable import AetherEngine

/// The A10X shows H.264 only from an IDR on, so a file with other keyframes takes the software path there.
///
/// Both clips are 72 gray pictures at 64x64 from one x264 line (`keyint=12:bframes=3`), with and without
/// `open-gop=1`.
@Suite("H.264 files whose keyframes are not all IDRs", .timeLimit(.minutes(3)))
struct H264EntryPointProbeTests {

    @Test("the second keyframe of an open-GOP file settles it")
    func openGOP() throws {
        let demuxer = try Self.open(Self.openGOPBase64)
        defer { demuxer.close() }
        #expect(H264EntryPointProbe.run(demuxer: demuxer, streamIndex: demuxer.videoStreamIndex)
            == .openEntry(atKeyframe: 2))
    }

    @Test("a closed-GOP file has only IDRs, and a sample that ends early says so")
    func closedGOP() throws {
        let demuxer = try Self.open(Self.closedGOPBase64)
        defer { demuxer.close() }
        #expect(H264EntryPointProbe.run(demuxer: demuxer, streamIndex: demuxer.videoStreamIndex)
            == .idrOnly(keyframes: 4))
        let short = try Self.open(Self.closedGOPBase64)
        defer { short.close() }
        #expect(H264EntryPointProbe.run(demuxer: short, streamIndex: short.videoStreamIndex, byteBudget: 1)
            == .inconclusive(keyframes: 1))
    }

    @Test("the first slice decides, in both framings")
    func firstSlice() {
        func ask(_ bytes: [UInt8], _ framing: VideoNALFraming) -> Bool? {
            bytes.withUnsafeBufferPointer { H264EntryPointProbe.opensWithIDR($0, framing: framing) }
        }
        #expect(ask([0, 0, 0, 1, 9, 0x10, 0, 0, 1, 0x65, 0x88, 0, 0, 1, 0x41, 0x9a], .annexB) == true)
        #expect(ask([0, 0, 1, 6, 1, 0x80, 0, 0, 1, 0x41, 0x9a], .annexB) == false)
        #expect(ask([0, 0, 1, 6, 1, 0x80], .annexB) == nil)
        #expect(ask([0, 0, 0, 2, 6, 0x80, 0, 0, 0, 2, 0x65, 0x88], .lengthPrefixed(size: 4)) == true)
        #expect(ask([0, 2, 0x41, 0x9a, 0, 2, 0x65, 0x88], .lengthPrefixed(size: 2)) == false)
        // A length past the end of the packet is damage, not an answer.
        #expect(ask([0, 0, 0, 9, 0x65, 0x88], .lengthPrefixed(size: 4)) == nil)
        #expect(ask([], .lengthPrefixed(size: 4)) == nil)
    }

    @Test("only the Apple TV 4K (1st generation) needs an IDR")
    func models() {
        #expect(VideoRoutingPolicy.nativeNeedsIDREntry(hardwareModel: "AppleTV6,2"))
        for model in ["AppleTV5,3", "AppleTV11,1", "AppleTV14,1", "AppleTV18,1", "iPad7,3", "arm64", "Mac15,3"] {
            #expect(!VideoRoutingPolicy.nativeNeedsIDREntry(hardwareModel: model))
        }
    }

    @Test("only what the A10X is known to decode on the CPU moves there")
    func cpuLimit() {
        #expect(VideoRoutingPolicy.cpuKeepsUpWithOpenEntryH264(width: 1920, height: 1080, frameRate: 23.976))
        #expect(VideoRoutingPolicy.cpuKeepsUpWithOpenEntryH264(width: 1920, height: 1088, frameRate: nil))
        #expect(!VideoRoutingPolicy.cpuKeepsUpWithOpenEntryH264(width: 1920, height: 1080, frameRate: 50))
        #expect(!VideoRoutingPolicy.cpuKeepsUpWithOpenEntryH264(width: 3840, height: 2160, frameRate: 24))
    }

    @Test("the hwaccel is not used where the same decoder is the reason for the software path")
    func staysOnTheCPU() {
        #expect(!AetherEngine.softwarePathPrefersVideoToolbox(
            option: true, softwareOnlyForUpscale: true, softwareOnlyForVideoProcessing: false,
            softwareOnlyForEightBitPQ: false, hardwareNeedsIDREntry: true))
        #expect(AetherEngine.softwarePathPrefersVideoToolbox(
            option: true, softwareOnlyForUpscale: false, softwareOnlyForVideoProcessing: false,
            softwareOnlyForEightBitPQ: false, hardwareNeedsIDREntry: false))
    }

    @Test("a load routes by the file and the device, and starts at the head after the sample",
          arguments: [(open: true, needsIDR: true), (open: true, needsIDR: false), (open: false, needsIDR: true)])
    @MainActor
    func loadRoutes(open: Bool, needsIDR: Bool) async throws {
        let bytes = try #require(Data(
            base64Encoded: open ? Self.openGOPBase64 : Self.closedGOPBase64, options: .ignoreUnknownCharacters))
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("entry-points-\(UUID().uuidString).mkv")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        engine.nativeNeedsIDREntryForTesting = needsIDR
        var options = LoadOptions()
        options.autoplay = false
        _ = try await engine.load(url: file, options: options)
        #expect(engine.playbackBackend == (open && needsIDR ? .software : .native))
        #expect(engine.sourceSoftwareForOpenEntryPoints == (open && needsIDR))
        #expect(engine.currentTime < 0.1)
        try await engine.reloadAtCurrentPosition()
        #expect(engine.playbackBackend == (open && needsIDR ? .software : .native))
    }

    private static func open(_ base64: String) throws -> Demuxer {
        let demuxer = Demuxer()
        let data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "matroska")
        return demuxer
    }

    private static let openGOPBase64 = """
        GkXfo6NChoEBQveBAULygQRC84EIQoKIbWF0cm9za2FCh4EEQoWBAhhTgGcBAAAAAAALcBFNm3TAv4TebWCtTbuLU6uEFUmpZlOsgaFNu4tTq4
        QWVK5rU6yB8U27jFOrhBJUw2dTrIIBjU27jFOrhBxTu2tTrIIK9ewBAAAAAAAAUwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFUmpZsu/hOMwjQwq17GDD0JATYCNTGF2ZjYzLjE2LjEwMF
        dBjUxhdmY2My4xNi4xMDBzpJBGwzE1YmECsU2pA25HHdQGRImIQKdwAAAAAAAWVK5rQJa/hBiPV9SuAQAAAAAAAIfXgQFzxYgHbK9e/41d9JyB
        ACK1nIN1bmSIgQCGj1ZfTVBFRzQvSVNPL0FWQ4OBASPjg4QCe8hq4JCwgUC6gUCagQJVsIRVuYEBVe6BAOwBAAAAAAAAAgAAY6KsAWQACv/hAB
        hnZAAKrNlEJsBEAAADAAQAAAMAwDxIllgBAAVo6uPywP34+AASVMNnQIO/hO4IIKlzc6BjwIBnyJpFo4dFTkNPREVSRIeNTGF2ZjYzLjE2LjEw
        MHNz12PAi2PFiAdsr17/jV30Z8iiRaOHRU5DT0RFUkSHlUxhdmM2My4yNC4xMDAgbGlieDI2NGfIoUWjiERVUkFUSU9ORIeTMDA6MDA6MDMuMD
        AwMDAwMDAwAB9DtnVI2b+EP8VEUueBAKNC1oEAAIAAAAKqBgX//6bcRem95tlIt5Ys2CDZI+7veDI2NCAtIGNvcmUgMTY1IHIzMjIyIGIzNTYw
        NWEgLSBILjI2NC9NUEVHLTQgQVZDIGNvZGVjIC0gQ29weWxlZnQgMjAwMy0yMDI1IC0gaHR0cDovL3d3dy52aWRlb2xhbi5vcmcveDI2NC5odG
        1sIC0gb3B0aW9uczogY2FiYWM9MSByZWY9MiBkZWJsb2NrPTE6MDowIGFuYWx5c2U9MHgzOjB4MTEzIG1lPWhleCBzdWJtZT0yIHBzeT0xIHBz
        eV9yZD0xLjAwOjAuMDAgbWl4ZWRfcmVmPTAgbWVfcmFuZ2U9MTYgY2hyb21hX21lPTEgdHJlbGxpcz0wIDh4OGRjdD0xIGNxbT0wIGRlYWR6b2
        5lPTIxLDExIGZhc3RfcHNraXA9MSBjaHJvbWFfcXBfb2Zmc2V0PTAgdGhyZWFkcz0yIGxvb2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVh
        ZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9jb21wYXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9MyBiX3
        B5cmFtaWQ9MiBiX2FkYXB0PTEgYl9iaWFzPTAgZGlyZWN0PTEgd2VpZ2h0Yj0xIG9wZW5fZ29wPTEgd2VpZ2h0cD0xIGtleWludD0xMiBrZXlp
        bnRfbWluPTcgc2NlbmVjdXQ9MCBpbnRyYV9yZWZyZXNoPTAgcmNfbG9va2FoZWFkPTEwIHJjPWNyZiBtYnRyZWU9MSBjcmY9MjMuMCBxY29tcD
        0wLjYwIHFwbWluPTAgcXBtYXg9NjkgcXBzdGVwPTQgaXBfcmF0aW89MS40MCBhcT0xOjEuMDAAgAAAACBliIQAO//6f4fuv//77rRzFuSHWZtS
        LZ90mY89wuumf6OSgQCnAAAAAApBmiRsQ3/+p4+Io5CBAFMAAAAACEGeQniF/wm5o5CBACoAAAAACAGeYXRCvww4o5CBAH0AAAAACAGeY0Qr/w
        w5o5SBAU0AAAAADEGaaDSkwQ3//qePiaOSgQD6AAAAAApBnoZFESwv/wm5o5CBANAAAAAACAGepXRCvww5o5CBASQAAAAACAGep0Qr/ww4o7KB
        AfSAAAAABQYGAcSAAAAAIUGIqwBD//p/v/X/+P+94c8xbpNqNxFxbYx2W6KqbAozmKOSgQGhAAAAAApBnspFFSwv/wm5o5CBAXcAAAAACAGe6X
        RCvww4o5CBAcoAAAAACAGe60Qr/ww4o5WBApsAAAAADUGa8HomURcN//6nj4mjkIECRwAAAAAIQZ8OeIX/CbmjkIECHgAAAAAIAZ8tdEK/DDmj
        kIECcQAAAAAIAZ8vRCv/DDijlIEDQQAAAAAMQZs0NKTBDf/+p4+Io5KBAu4AAAAACkGfUkUVLC//CbmjkIECxAAAAAAIAZ9xdEK/DDijkIEDGA
        AAAAAIAZ9zRCv/DDijsoED6IAAAAAFBgYBxIAAAAAhQYjeAEP/+n+/9f/4/73hzzFuk2o3EXFtjHZboqpsCjOZo5KBA5UAAAAACkGflkUVLC//
        CbijkIEDawAAAAAIAZ+1dEK/DDmjkIEDvgAAAAAIAZ+3RCv/DDmjlYEEjwAAAAANQZu8eiZRFw3//qePiKOQgQQ7AAAAAAhBn9p4hf8JuaOQgQ
        QSAAAAAAgBn/l0Qr8MOKOQgQRlAAAAAAgBn/tEK/8MOaOUgQU1AAAAAAxBm+A0pMEN//6nj4mjkoEE4gAAAAAKQZ4eRRUsL/8JuKOQgQS4AAAA
        AAgBnj10Qr8MOKOQgQUMAAAAAAgBnj9EK/8MOaOygQXcgAAAAAUGBgHEgAAAACFBiIkAQ//6f7/1//j/veHPMW6TajcRcW2MdluiqmwKM5ijko
        EFiQAAAAAKQZ5CRRUsL/8JuaOQgQVfAAAAAAgBnmF0Qr8MOKOQgQWyAAAAAAgBnmNEK/8MOaOVgQaDAAAAAA1Bmmh6JlEXDf/+p4+Jo5CBBi8A
        AAAACEGehniF/wm5o5CBBgYAAAAACAGepXRCvww5o5CBBlkAAAAACAGep0Qr/ww4o5SBBykAAAAADEGarDSkwQ3//qePiKOSgQbWAAAAAApBns
        pFFSwv/wm5o5CBBqwAAAAACAGe6XRCvww4o5CBBwAAAAAACAGe60Qr/ww4o7KBB9CAAAAABQYGAcSAAAAAIUGIvABD//p/v/X/+P+94c8xbpNq
        NxFxbYx2W6KqbAozmaOSgQd9AAAAAApBnw5FFSwv/wm5o5CBB1MAAAAACAGfLXRCvww5o5CBB6YAAAAACAGfL0Qr/ww4o5WBCHcAAAAADUGbNH
        omURcN//6nj4ijkIEIIwAAAAAIQZ9SeIX/CbmjkIEH+gAAAAAIAZ9xdEK/DDijkIEITQAAAAAIAZ9zRCv/DDijlIEJHQAAAAAMQZt4NKTBDf/+
        p4+Jo5KBCMoAAAAACkGflkUVLC//CbijkIEIoAAAAAAIAZ+1dEK/DDmjkIEI9AAAAAAIAZ+3RCv/DDmjsoEJxIAAAAAFBgYBxIAAAAAhQYjvAE
        P/+n+/9f/4/73hzzFuk2o3EXFtjHZboqpsCjOYo5KBCXEAAAAACkGf2kUVLC//CbmjkIEJRwAAAAAIAZ/5dEK/DDijkIEJmgAAAAAIAZ/7RCv/
        DDmjlYEKawAAAAANQZvgeiZRFw3//qePiaOQgQoXAAAAAAhBnh54hf8JuKOQgQnuAAAAAAgBnj10Qr8MOKOQgQpBAAAAAAgBnj9EK/8MOaOUgQ
        sRAAAAAAxBmiQ0pMEM//6eLfCjkoEKvgAAAAAKQZ5CRRUsL/8JuaOQgQqUAAAAAAgBnmF0Qr8MOKOQgQroAAAAAAgBnmNEK/8MOaOUgQuOAAAA
        AAxBmmc0pMEK//44jcGjkoELOwAAAAAKQZ6FRRUsK/8MOaOQgQtlAAAAAAgBnqZEK/8MORxTu2v2v4ThCIWku4+zgQC3iveBAfGCAhbwgQm7kb
        OCAfS3i/eBAfGCAhbwggN6u5GzggPot4v3gQHxggIW8IIEgbuRs4IF3LeL94EB8YICFvCCBYi7kbOCB9C3i/eBAfGCAhbwggaPu5GzggnEt4v3
        gQHxggIW8IIHlg==
        """

    private static let closedGOPBase64 = """
        GkXfo6NChoEBQveBAULygQRC84EIQoKIbWF0cm9za2FCh4EEQoWBAhhTgGcBAAAAAAALSxFNm3TAv4SZuWTmTbuLU6uEFUmpZlOsgaFNu4tTq4
        QWVK5rU6yB8U27jFOrhBJUw2dTrIIBjU27jFOrhBxTu2tTrIIK0OwBAAAAAAAAUwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFUmpZsu/hO32JbUq17GDD0JATYCNTGF2ZjYzLjE2LjEwMF
        dBjUxhdmY2My4xNi4xMDBzpJBp9inN2l1us4p9G/JCgNmYRImIQKdwAAAAAAAWVK5rQJa/hLHnwgGuAQAAAAAAAIfXgQFzxYhTN3xhOe9F0pyB
        ACK1nIN1bmSIgQCGj1ZfTVBFRzQvSVNPL0FWQ4OBASPjg4QCe8hq4JCwgUC6gUCagQJVsIRVuYEBVe6BAOwBAAAAAAAAAgAAY6KsAWQACv/hAB
        hnZAAKrNlEJsBEAAADAAQAAAMAwDxIllgBAAVo6uPywP34+AASVMNnQIO/hBIKLntzc6BjwIBnyJpFo4dFTkNPREVSRIeNTGF2ZjYzLjE2LjEw
        MHNz12PAi2PFiFM3fGE570XSZ8iiRaOHRU5DT0RFUkSHlUxhdmM2My4yNC4xMDAgbGlieDI2NGfIoUWjiERVUkFUSU9ORIeTMDA6MDA6MDMuMD
        AwMDAwMDAwAB9DtnVItL+Ex8MjDueBAKNC1oEAAIAAAAKqBgX//6bcRem95tlIt5Ys2CDZI+7veDI2NCAtIGNvcmUgMTY1IHIzMjIyIGIzNTYw
        NWEgLSBILjI2NC9NUEVHLTQgQVZDIGNvZGVjIC0gQ29weWxlZnQgMjAwMy0yMDI1IC0gaHR0cDovL3d3dy52aWRlb2xhbi5vcmcveDI2NC5odG
        1sIC0gb3B0aW9uczogY2FiYWM9MSByZWY9MiBkZWJsb2NrPTE6MDowIGFuYWx5c2U9MHgzOjB4MTEzIG1lPWhleCBzdWJtZT0yIHBzeT0xIHBz
        eV9yZD0xLjAwOjAuMDAgbWl4ZWRfcmVmPTAgbWVfcmFuZ2U9MTYgY2hyb21hX21lPTEgdHJlbGxpcz0wIDh4OGRjdD0xIGNxbT0wIGRlYWR6b2
        5lPTIxLDExIGZhc3RfcHNraXA9MSBjaHJvbWFfcXBfb2Zmc2V0PTAgdGhyZWFkcz0yIGxvb2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVh
        ZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9jb21wYXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9MyBiX3
        B5cmFtaWQ9MiBiX2FkYXB0PTEgYl9iaWFzPTAgZGlyZWN0PTEgd2VpZ2h0Yj0xIG9wZW5fZ29wPTAgd2VpZ2h0cD0xIGtleWludD0xMiBrZXlp
        bnRfbWluPTcgc2NlbmVjdXQ9MCBpbnRyYV9yZWZyZXNoPTAgcmNfbG9va2FoZWFkPTEwIHJjPWNyZiBtYnRyZWU9MSBjcmY9MjMuMCBxY29tcD
        0wLjYwIHFwbWluPTAgcXBtYXg9NjkgcXBzdGVwPTQgaXBfcmF0aW89MS40MCBhcT0xOjEuMDAAgAAAACBliIQAO//6f4fuv//77rRzFuSHWZtS
        LZ90mY89wuumf6OSgQCnAAAAAApBmiRsQ3/+p4+Io5CBAFMAAAAACEGeQniF/wm5o5CBACoAAAAACAGeYXRCvww4o5CBAH0AAAAACAGeY0Qr/w
        w5o5SBAU0AAAAADEGaaDSkwQ3//qePiaOSgQD6AAAAAApBnoZFESwv/wm5o5CBANAAAAAACAGepXRCvww5o5CBASQAAAAACAGep0Qr/ww4o5SB
        AcoAAAAADEGaqzSkwQr//jiNwKOSgQF3AAAAAApBnslFFSwr/ww5o5CBAaEAAAAACAGe6kQr/ww4o6mBAfSAAAAAIWWIggAEP/p/v/X/+P+94c
        8xbpNqNxFxbYx2W6KqbAozmKOSgQKbAAAAAApBmiRsQ3/+p4+Jo5CBAkcAAAAACEGeQniF/wm5o5CBAh4AAAAACAGeYXRCvww5o5CBAnEAAAAA
        CAGeY0Qr/ww4o5SBA0EAAAAADEGaaDSkwQ3//qePiKOSgQLuAAAAAApBnoZFESwv/wm5o5CBAsQAAAAACAGepXRCvww4o5CBAxgAAAAACAGep0
        Qr/ww4o5SBA74AAAAADEGaqzSkwQr//jiNwaOSgQNrAAAAAApBnslFFSwr/ww4o5CBA5UAAAAACAGe6kQr/ww5o6mBA+iAAAAAIWWIhAAQ//p/
        v/X/+P+94c8xbpNqNxFxbYx2W6KqbAozmaOSgQSPAAAAAApBmiRsQ3/+p4+Io5CBBDsAAAAACEGeQniF/wm5o5CBBBIAAAAACAGeYXRCvww4o5
        CBBGUAAAAACAGeY0Qr/ww5o5SBBTUAAAAADEGaaDSkwQ3//qePiaOSgQTiAAAAAApBnoZFESwv/wm4o5CBBLgAAAAACAGepXRCvww4o5CBBQwA
        AAAACAGep0Qr/ww5o5SBBbIAAAAADEGaqzSkwQr//jiNwKOSgQVfAAAAAApBnslFFSwr/ww5o5CBBYkAAAAACAGe6kQr/ww4o6qBBdyAAAAAIm
        WIggAEf/p/2/xv/iE3vGnmktQXWDdjF3rclh1Z0SSMkcGjkoEGgwAAAAAKQZokbEN//qePiaOQgQYvAAAAAAhBnkJ4hf8JuaOQgQYGAAAAAAgB
        nmF0Qr8MOaOQgQZZAAAAAAgBnmNEK/8MOKOUgQcpAAAAAAxBmmg0pMEN//6nj4ijkoEG1gAAAAAKQZ6GRREsL/8JuaOQgQasAAAAAAgBnqV0Qr
        8MOKOQgQcAAAAAAAgBnqdEK/8MOKOUgQemAAAAAAxBmqs0pMEK//44jcGjkoEHUwAAAAAKQZ7JRRUsK/8MOaOQgQd9AAAAAAgBnupEK/8MOaOq
        gQfQgAAAACJliIQAEf/6f9v8b/4hN7xp5pLUF1g3Yxd63JYdWdEkjJHAo5KBCHcAAAAACkGaJGxDf/6nj4ijkIEIIwAAAAAIQZ5CeIX/CbmjkI
        EH+gAAAAAIAZ5hdEK/DDijkIEITQAAAAAIAZ5jRCv/DDijlIEJHQAAAAAMQZpoNKTBDf/+p4+Jo5KBCMoAAAAACkGehkURLC//CbijkIEIoAAA
        AAAIAZ6ldEK/DDmjkIEI9AAAAAAIAZ6nRCv/DDmjlIEJmgAAAAAMQZqrNKTBCv/+OI3Ao5KBCUcAAAAACkGeyUUVLCv/DDmjkIEJcQAAAAAIAZ
        7qRCv/DDijqoEJxIAAAAAiZYiCAAR/+n/b/G/+ITe8aeaS1BdYN2MXetyWHVnRJIyRwaOSgQprAAAAAApBmiRsQ3/+p4+Jo5CBChcAAAAACEGe
        QniF/wm4o5CBCe4AAAAACAGeYXRCvww4o5CBCkEAAAAACAGeY0Qr/ww5o5SBCxEAAAAADEGaaDSkwQz//p4t8KOSgQq+AAAAAApBnoZFESwv/w
        m5o5CBCpQAAAAACAGepXRCvww4o5CBCugAAAAACAGep0Qr/ww5o5SBC44AAAAADEGaqzSkwQr//jiNwaOSgQs7AAAAAApBnslFFSwr/ww5o5CB
        C2UAAAAACAGe6kQr/ww5HFO7a/a/hF9K9/27j7OBALeK94EB8YICFvCBCbuRs4IB9LeL94EB8YICFvCCA7a7kbOCA+i3i/eBAfGCAhbwggS1u5
        GzggXct4v3gQHxggIW8IIFtLuRs4IH0LeL94EB8YICFvCCBrS7kbOCCcS3i/eBAfGCAhbwgge0
        """
}
