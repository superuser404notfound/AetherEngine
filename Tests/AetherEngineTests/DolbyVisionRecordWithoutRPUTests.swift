import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// AE#1310: a Dolby Vision Profile 7 or 8 record over a stream that carries no RPU. Served as Dolby
/// Vision, AVPlayer never presents a frame (measured: 0 frames in 12 s on macOS 27, black picture on an
/// Apple TV 4K). The load peeks the stream head and presents the base layer when the RPU is missing.
@Suite("AE#1310: a Dolby Vision record over a stream with no RPU", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct DolbyVisionRecordWithoutRPUTests {

    // MARK: - Harness

    /// First `unspec62` NAL of a real Profile 8.1 remux, as in `DolbyVisionRecordAuditTests`.
    private static let realProfile81RPU = bytes(
        "7c0119080908406136506f003ff801ffc00fffd000000800000680000040000034000003" +
        "0200000301a2566000035ea2566f9fceb1c256644ca00000100000030080000003008000" +
        "000301c36224301860a5e308e0514000001a63e5affff000000300000300000300060200" +
        "f80e1530100a0000030000030000030024180fa000040fa00640a3c503f380")

    private static func bytes(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map { i in
            let s = hex.index(hex.startIndex, offsetBy: i)
            return UInt8(hex[s..<hex.index(s, offsetBy: 2)], radix: 16)!
        }
    }

    private static func packet(_ nals: [[UInt8]], stream: Int32 = 0) -> UnsafeMutablePointer<AVPacket> {
        var out: [UInt8] = []
        for nal in nals {
            let n = nal.count
            out += [UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
            out += nal
        }
        let pkt = av_packet_alloc()!
        _ = av_new_packet(pkt, Int32(out.count))
        out.withUnsafeBytes { _ = memcpy(pkt.pointee.data, $0.baseAddress, out.count) }
        pkt.pointee.stream_index = stream
        return pkt
    }

    private static func free(_ pkt: UnsafeMutablePointer<AVPacket>) {
        var p: UnsafeMutablePointer<AVPacket>? = pkt
        av_packet_free(&p)
    }

    private static let slice: [UInt8] = [0x02, 0x01, 0xAA, 0xBB]   // TRAIL_R
    private static let framing = VideoNALFraming.lengthPrefixed(size: 4)

    /// Runs a survey over packets built from `pictures` (true = with an RPU) and returns its verdict.
    private static func survey(_ pictures: [Bool], foreignBetween: Int = 0) -> Bool? {
        var survey = DolbyVisionRecordAudit.HeadRPUSurvey(videoStreamIndex: 0, framing: framing)
        for hasRPU in pictures {
            for _ in 0..<foreignBetween {
                let audio = packet([[0xFF, 0xF1]], stream: 1)
                defer { free(audio) }
                if survey.observe(audio) { return survey.rpuMissing }
            }
            let video = packet(hasRPU ? [slice, realProfile81RPU] : [slice])
            defer { free(video) }
            if survey.observe(video) { return survey.rpuMissing }
        }
        return survey.rpuMissing
    }

    // MARK: - The walk

    @Test("a packet with an RPU NAL carries one, a slice alone does not")
    func carriesRPU() {
        let with = Self.packet([Self.slice, Self.realProfile81RPU])
        let without = Self.packet([Self.slice])
        defer { Self.free(with); Self.free(without) }
        #expect(DolbyVisionRecordAudit.carriesRPU(with, framing: Self.framing))
        #expect(!DolbyVisionRecordAudit.carriesRPU(without, framing: Self.framing))
    }

    @Test("a full budget of pictures without an RPU is a verdict")
    func budgetWithoutRPU() {
        #expect(Self.survey(Array(repeating: false, count: 8)) == true)
    }

    @Test("one RPU anywhere in the budget keeps the record, as a gappy remux needs")
    func oneRPUKeepsRecord() {
        #expect(Self.survey([true]) == false)
        #expect(Self.survey([false, false, false, false, true]) == false)
        #expect(Self.survey(Array(repeating: false, count: 7) + [true]) == false)
    }

    @Test("a head that ends before the budget is no evidence")
    func shortHeadIsInconclusive() {
        #expect(Self.survey(Array(repeating: false, count: 7)) == nil)
        #expect(Self.survey([]) == nil)
    }

    @Test("TrueHD's packet rate leaves the walk its eight pictures")
    func trueHDInterleaveReachesTheBudget() {
        // About 46 TrueHD packets per picture at 23.976 fps (1100 a second, measured on a Matroska mux).
        #expect(Self.survey(Array(repeating: false, count: 8), foreignBetween: 46) == true)
        #expect(Self.survey([false, false, true], foreignBetween: 46) == false)
    }

    @Test("foreign packets still hit a fuse, so a head without video cannot make the walk endless")
    func foreignPacketsHitTheFuse() {
        #expect(Self.survey(Array(repeating: false, count: 8), foreignBetween: 600) == nil)
    }

    @Test("an RPU is found when the config record names the other framing")
    func framingMismatch() {
        let lengthPrefixed = Self.packet([Self.slice, Self.realProfile81RPU])
        defer { Self.free(lengthPrefixed) }
        #expect(DolbyVisionRecordAudit.carriesRPU(lengthPrefixed, framing: .annexB))

        let annexB: [UInt8] = [0, 0, 0, 1] + Self.slice + [0, 0, 0, 1] + Self.realProfile81RPU
        let pkt = av_packet_alloc()!
        defer { Self.free(pkt) }
        _ = av_new_packet(pkt, Int32(annexB.count))
        annexB.withUnsafeBytes { _ = memcpy(pkt.pointee.data, $0.baseAddress, annexB.count) }
        #expect(DolbyVisionRecordAudit.carriesRPU(pkt, framing: .lengthPrefixed(size: 4)))
    }

    // MARK: - The gate

    @Test("only a non-live HEVC source with a presentable base layer is checked")
    func gate() {
        func check(codec: AVCodecID = AV_CODEC_ID_HEVC, presentable: Bool = true,
                   live: Bool = false, assembles: Bool = false) -> Bool {
            DolbyVisionRecordAudit.rpuAbsenceIsWorthChecking(
                codecID: codec, baseLayerPresentable: presentable,
                isLive: live, demuxerAssemblesLayers: assembles)
        }
        #expect(check())
        #expect(!check(codec: AV_CODEC_ID_AV1))
        #expect(!check(presentable: false))   // a genuine Profile 5 has nothing else to show
        #expect(!check(live: true))
        #expect(!check(assembles: true))   // UHD Blu-ray PIDs, dual-track files
    }

    @Test("a missing RPU wins over the option, a present one leaves the option in charge")
    func sessionHandling() {
        for option in [DolbyVisionHandling.automatic, .baseLayerOnly, .baseLayerOnlyForProfile7] {
            #expect(DolbyVisionRecordAudit.sessionHandling(option: option, routedProfile: 8, rpuMissing: true)
                == .baseLayerOnly)
        }
        #expect(DolbyVisionRecordAudit.sessionHandling(option: .automatic, routedProfile: 7, rpuMissing: false)
            == .automatic)
        #expect(DolbyVisionRecordAudit.sessionHandling(
            option: .baseLayerOnlyForProfile7, routedProfile: 7, rpuMissing: false) == .baseLayerOnly)
    }

    @Test("a dual-layer handling change on a custom source without an RPU is not refused")
    func dualLayerRefusal() {
        let current = LoadOptions(dolbyVisionHandling: .baseLayerOnly, preferDualLayerDolbyVision: true)
        let proposed = LoadOptions(dolbyVisionHandling: .automatic, preferDualLayerDolbyVision: true)
        #expect(SessionOptionCorrection.dualLayerRouteRefusal(
            isCustomSource: true, current: current, proposed: proposed, dvProfile: 7, rpuMissing: true) == nil)
    }

    @Test("no handling change moves the route of a source without an RPU")
    func handlingChangeKeepsRoute() {
        let field = ["dolbyVisionHandling"]
        #expect(SessionOptionCorrection.handlingChangeKeepsRoute(
            applied: field, current: LoadOptions(dolbyVisionHandling: .automatic),
            proposed: LoadOptions(dolbyVisionHandling: .baseLayerOnly), routedProfile: 8, rpuMissing: true))
        #expect(!SessionOptionCorrection.handlingChangeKeepsRoute(
            applied: field, current: LoadOptions(dolbyVisionHandling: .automatic),
            proposed: LoadOptions(dolbyVisionHandling: .baseLayerOnly), routedProfile: 8, rpuMissing: false))
    }

    // MARK: - A load

    private func load(profile: UInt8, compat: UInt8, rpu: Bool) async throws -> AetherEngine {
        let data = try SupersededProbeGeometryTests.dolbyVisionRecordOverHDR10(
            profile: profile, blCompatID: compat, passes: 4, rpuNAL: rpu ? Self.realProfile81RPU : nil)
        let engine = try AetherEngine()
        _ = try await engine.load(
            source: .custom(DataIOReader(data: data), formatHint: "mp4"),
            options: LoadOptions(dolbyVisionHandling: .automatic, autoplay: false))
        return engine
    }

    @Test("the fixture holds more pictures than the walk's budget")
    func fixtureIsLongEnough() throws {
        let data = try SupersededProbeGeometryTests.dolbyVisionRecordOverHDR10(
            profile: 8, blCompatID: 1, passes: 4)
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "mp4")
        var video = 0
        while let pkt = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = pkt
            if pkt.pointee.stream_index == demuxer.videoStreamIndex { video += 1 }
            trackedPacketFree(&owned)
        }
        #expect(video >= DolbyVisionRecordAudit.rpuAbsenceVideoPacketBudget)
    }

    @Test("a Profile 7 or 8.1 record over a stream without an RPU plays its base layer", arguments: [
        (UInt8(8), UInt8(1)), (UInt8(7), UInt8(6)),
    ])
    func recordWithoutRPUPlaysBaseLayer(profile: UInt8, compat: UInt8) async throws {
        let engine = try await load(profile: profile, compat: compat, rpu: false)
        defer { engine.stop() }
        #expect(engine.sourceDVProfile == Int(profile))
        #expect(engine.sessionDolbyVisionHandling == .baseLayerOnly)
        #expect(engine.nativeVideoSession?.dolbyVisionHandling == .baseLayerOnly)
        #expect(engine.nativeVideoSession?.masterCarriesSupplementalCodecs == false)
        #expect(engine.dolbyVisionConversion == nil)
    }

    @Test("the same record over a stream with an RPU keeps its Dolby Vision, so the test above can fail")
    func recordWithRPUKeepsDolbyVision() async throws {
        let engine = try await load(profile: 8, compat: 1, rpu: true)
        defer { engine.stop() }
        #expect(engine.sessionDolbyVisionHandling == .automatic)
        #expect(engine.nativeVideoSession?.dolbyVisionHandling == .automatic)
        #expect(engine.nativeVideoSession?.masterCarriesSupplementalCodecs == true)
    }
}
