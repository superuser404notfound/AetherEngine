import AetherLibavcodec
import Combine
import Foundation
import Testing
@testable import AetherEngine

@Suite("In-band stereo layout", .timeLimit(.minutes(3)))
struct FramePackingSEITests {
    // x264 frame-packing=3 and =4. Includes the emulation prevention byte.
    private let sbs: [UInt8] = [6, 45, 7, 0x81, 0x81, 0, 0, 3, 0, 1, 0x20, 0x80]
    private let tb: [UInt8] = [6, 45, 7, 0x82, 1, 0, 0, 3, 0, 1, 0x20, 0x80]
    // HEVC prefix SEI, type 4, interpretation 2 (right first), persistent.
    private let hevc: [UInt8] = [0x4e, 1, 45, 6, 0x82, 2, 0, 0, 3, 0, 2, 0x80]
    private let start: [UInt8] = [0, 0, 1]

    @Test("Only an undeclared H.264 or HEVC video on demand gets a sample")
    func eligibility() {
        #expect(AetherEngine.framePackingCodec(AV_CODEC_ID_H264, declared: nil, isLive: false, audioOnly: false) == .h264)
        #expect(AetherEngine.framePackingCodec(AV_CODEC_ID_HEVC, declared: nil, isLive: false, audioOnly: false) == .hevc)
        #expect(AetherEngine.framePackingCodec(AV_CODEC_ID_AV1, declared: nil, isLive: false, audioOnly: false) == nil)
        #expect(AetherEngine.framePackingCodec(AV_CODEC_ID_H264, declared: .mono, isLive: false, audioOnly: false) == nil)
        #expect(AetherEngine.framePackingCodec(AV_CODEC_ID_HEVC, declared: .multiview, isLive: false, audioOnly: false) == nil)
        #expect(AetherEngine.framePackingCodec(AV_CODEC_ID_H264, declared: nil, isLive: true, audioOnly: false) == nil)
        #expect(AetherEngine.framePackingCodec(AV_CODEC_ID_HEVC, declared: nil, isLive: false, audioOnly: true) == nil)
    }

    @Test("Both framings, both codecs and both eye orders")
    func packedViews() {
        #expect(FramePackingSEI.layout(in: start + sbs, codec: .h264, framing: .annexB)
                == .sideBySide(rightViewFirst: false))
        #expect(FramePackingSEI.layout(in: [0, 0, 0, 12] + tb, codec: .h264, framing: .lengthPrefixed(size: 4))
                == .overUnder(rightViewFirst: false))
        #expect(FramePackingSEI.layout(in: start + hevc, codec: .hevc, framing: .annexB)
                == .overUnder(rightViewFirst: true))
        #expect(FramePackingSEI.layout(in: [0, 12] + hevc, codec: .hevc, framing: .lengthPrefixed(size: 2))
                == .overUnder(rightViewFirst: true))
    }

    @Test("A suffix SEI, an invalid header and a nonpersistent HEVC message do not count")
    func hevcNeedsPrefix() {
        for (offset, value) in [(0, 0x50), (0, 0xce), (1, 0), (1, 9), (10, 0), (10, 3)] {
            var nal = hevc
            nal[offset] = UInt8(value)
            #expect(FramePackingSEI.layout(in: start + nal, codec: .hevc, framing: .annexB) == nil)
            #expect(FramePackingSEI.layout(in: [0, 12] + nal, codec: .hevc, framing: .lengthPrefixed(size: 2)) == nil)
        }
        let slice = start + [0x26, 1, 0x80]
        #expect(FramePackingSEI.layout(in: slice + start + hevc, codec: .hevc, framing: .annexB) == nil)
    }

    @Test("Unsupported views, broken alignment and truncated messages are not evidence")
    func invalidPacking() {
        for (offset, value) in [(0, 0x86), (3, 0xc1), (3, 0x80), (4, 0x80), (5, 0x80), (9, 2), (10, 0), (2, 25)] {
            var nal = sbs
            nal[offset] = UInt8(value)
            #expect(FramePackingSEI.layout(in: start + nal, codec: .h264, framing: .annexB) == nil)
        }
        for count in 0..<sbs.count {
            #expect(FramePackingSEI.layout(in: start + sbs.prefix(count), codec: .h264, framing: .annexB) == nil)
        }
    }

    @Test("Conflicting layouts or a cancellation in the same picture leave the layout open")
    func conflictingEvidence() {
        let cancel: [UInt8] = [6, 45, 1, 0xd0, 0x80]
        for second in [cancel, tb] {
            let packet = start + sbs + start + second
            #expect(FramePackingSEI.layout(in: packet, codec: .h264, framing: .annexB) == nil)
        }
        let sameNAL = start + sbs.dropLast() + cancel.dropFirst()
        #expect(FramePackingSEI.layout(in: sameNAL, codec: .h264, framing: .annexB) == nil)
        let truncated = start + sbs.dropLast() + [45, 7, 0x80]
        #expect(FramePackingSEI.layout(in: truncated, codec: .h264, framing: .annexB) == nil)
    }

    /// Fit one frame packing message into the x264 user data SEI of the first IDR. Shorten the
    /// unregistered data by exactly that much so all TS packet boundaries and timestamps stay put.
    private func packedStream() throws -> Data {
        var data = TinyTransportStreamFixture.data
        let header = try #require(data.range(of: Data([0, 0, 1, 6, 5, 255, 255, 77])))
        let message = sbs.dropFirst().dropLast()
        let index = header.lowerBound + 4
        data.replaceSubrange(index..<(header.upperBound + message.count),
                             with: message + [5, 255, 255, 77 - UInt8(message.count)])
        return data
    }

    @Test("The sampled key packet is still delivered, including after a peek", .offCooperativePool,
          arguments: [false, true])
    func deliversEveryPacket(peek: Bool) throws {
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: try packedStream()), formatHint: "mpegts")
        defer { demuxer.close() }
        let samples = ProbeTestBox<[[UInt8]]>([])
        demuxer.sampleFramePacking(at: demuxer.videoStreamIndex) { bytes in
            samples.update { $0.append(bytes) }
        }
        if peek { try demuxer.peekPackets(maxPackets: 1) { _ in true } }
        var packets = [[UInt8]]()
        while let read = try demuxer.readPacket() {
            var packet: UnsafeMutablePointer<AVPacket>? = read
            defer { trackedPacketFree(&packet) }
            packets.append(Array(UnsafeBufferPointer(start: read.pointee.data, count: Int(read.pointee.size))))
        }
        #expect(packets.count == 16)
        let first = try #require(packets.first)
        #expect(samples.value == [first])
        #expect(FramePackingSEI.layout(in: first, codec: .h264, framing: .annexB)
                == .sideBySide(rightViewFirst: false))
    }

    @Test("A pending layout waits for the picture, never replaces a declaration, and dies with the session")
    @MainActor
    func publicationOrder() throws {
        let engine = AetherEngine()
        defer { engine.stop() }
        let layout = VideoStereoLayout.sideBySide(rightViewFirst: false)
        engine.acceptFramePacking(layout)
        #expect(engine.sourceVideoStereoLayout == nil)
        engine.hasFirstFrameReadyForDisplay = true
        #expect(engine.sourceVideoStereoLayout == layout)
        engine.stop()
        engine.acceptFramePacking(layout)
        engine.stop()
        engine.hasFirstFrameReadyForDisplay = true
        #expect(engine.sourceVideoStereoLayout == nil)
        engine.acceptFramePacking(layout)
        #expect(engine.sourceVideoStereoLayout == layout)
        engine.stop()
        engine.acceptFramePacking(layout)
        engine.sourceVideoStereoLayout = .mono
        engine.hasFirstFrameReadyForDisplay = true
        engine.acceptFramePacking(layout)
        #expect(engine.sourceVideoStereoLayout == .mono)
    }

    @Test("On a custom disc the first picture publishes packing, a reload keeps it and another title replaces it")
    @MainActor
    func discTitleSwitch() async throws {
        let playlist = { (id: String) in BluRayFolderTests.mpls([(id: id, inT: 63000, outT: 423000)]) }
        let folder = BluRayFolderTests.MemoryFolder([
            ("BDMV/index.bdmv", Data([0x49, 0x4e, 0x44, 0x58])),
            ("BDMV/PLAYLIST/00800.mpls", playlist("00001")),
            ("BDMV/PLAYLIST/00801.mpls", playlist("00002")),
            ("BDMV/STREAM/00001.m2ts", try packedStream()),
            ("BDMV/STREAM/00002.m2ts", TinyTransportStreamFixture.data)
        ], preferredPlaylist: "00800.mpls")
        let engine = AetherEngine()
        defer { engine.stop() }
        // Paused: the message sits on the clip's key picture. Playing, a busy machine is past it by the time of a
        // reload, which then has nothing left to sample.
        var options = LoadOptions(autoplay: false)
        options.preferredDecodePath = .software
        options.stereoPresentation = .mono
        let layout = VideoStereoLayout.sideBySide(rightViewFirst: false)
        let subscription = engine.$sourceVideoStereoLayout.compactMap { $0 }.sink { value in
            #expect(engine.hasFirstFrameReadyForDisplay)
            #expect(value == layout)
        }
        defer { subscription.cancel() }
        _ = try await engine.load(source: .custom(folder), options: options)
        try await waitFor { engine.sourceVideoStereoLayout == layout }
        try await engine.reloadAtCurrentPosition()
        #expect(engine.sourceVideoStereoLayout == layout)
        // A rebuild before the first picture: nothing published yet, only the parsed layout waits.
        engine.sourceVideoStereoLayout = nil
        engine.hasFirstFrameReadyForDisplay = false
        engine.acceptFramePacking(layout)
        try await engine.reloadAtCurrentPosition()
        try await waitFor { engine.sourceVideoStereoLayout == layout }
        // And one before the outgoing session read any picture packet: the rebuild samples again.
        engine.sourceVideoStereoLayout = nil
        engine.pendingFramePacking = nil
        try await engine.reloadAtCurrentPosition()
        try await waitFor { engine.sourceVideoStereoLayout == layout }
        engine.selectTitle(playlist: "00801")
        try await waitFor { engine.selectedDiscTitle?.playlist == "00801.mpls" }
        #expect(engine.sourceVideoStereoLayout == nil)
        engine.selectTitle(playlist: "00800")
        try await waitFor { engine.selectedDiscTitle?.playlist == "00800.mpls" && engine.sourceVideoStereoLayout == layout }
        engine.stop()
        #expect(engine.sourceVideoStereoLayout == nil)
    }
}
