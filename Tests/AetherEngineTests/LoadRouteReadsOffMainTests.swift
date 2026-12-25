import AetherLibavcodec
import Foundation
import Testing
@testable import AetherEngine

/// AE#1287, third round: a load asked the audio server for its route on the main actor, for the form of
/// the rendered bed and for passthrough's "is this HDMI".
@MainActor
@Suite("AE#1287: a load reads the route off the main actor", .serialized, .timeLimit(.minutes(3)))
struct Issue1287LoadRouteReadsTests {

    @Test("the bed format is read off the main actor, and AirPlay gets APAC")
    func resolveReadsOffMain() async {
        for route in [SpatialBedFormat.lpcm, .apac] {
            let reads = ReadProbe()
            let answer = await SpatialBedFormat.resolve(read: {
                reads.record()
                return route
            }) { $0 }
            #expect(answer == route)
            #expect(reads.onMain == [false])
        }
    }

    @Test("a decision the format does not change asks nobody")
    func resolveSkipsTheReadWhenItDecidesNothing() async {
        let reads = ReadProbe()
        let answer = await SpatialBedFormat.resolve(read: {
            reads.record()
            return .apac
        }) { _ in SoftwareAtmosRoute.pcm }
        #expect(answer == .pcm)
        #expect(reads.onMain.isEmpty)
    }

    @Test("a refresh that is awaited returns with the route after the change")
    func refreshedReturnsTheNewRoute() async {
        let ports = Ports(["HDMIOutput"])
        let cache = AudioRouteDescription.RouteCache(readPorts: { ports.value }, readLatency: { nil },
                                                     observesRouteChanges: false)
        await cache.refreshed()
        #expect(cache.outputPortTypes == ["HDMIOutput"])
        ports.value = ["BluetoothA2DPOutput"]
        await cache.refreshed()
        #expect(cache.outputPortTypes == ["BluetoothA2DPOutput"])
    }

    @Test("passthrough asks for HDMI off the main actor and decodes on another route")
    func factoryReadsHDMIOffMain() async throws {
        let demuxer = try openEAC3()
        defer { demuxer.close() }
        let reads = ReadProbe()
        var factory = makeFactory(isStopped: { false })
        factory.bitstreamPassthrough = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed)
        factory.readRouteIsHDMI = {
            reads.record()
            return false
        }
        let made = try await factory.make(demuxer: demuxer, streamIndex: demuxer.audioStreamIndex, isLive: false)
        defer { made.producer.close() }
        #expect(made.route == .pcm)
        #expect(reads.onMain == [false])
    }

    @Test("a stop during the HDMI read ends the build before it touches the stream again")
    func stopDuringHDMIRead() async throws {
        let demuxer = try openEAC3()
        let stopped = Flag()
        var factory = makeFactory(isStopped: { stopped.value })
        factory.bitstreamPassthrough = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed)
        factory.readRouteIsHDMI = {
            // What a stop() does: raise the flag, then free the streams.
            stopped.value = true
            demuxer.close()
            return true
        }
        await #expect(throws: CancellationError.self) {
            _ = try await factory.make(demuxer: demuxer, streamIndex: demuxer.audioStreamIndex, isLive: false)
        }
    }

    @Test("withdrawing a staged item during the read ends its build, with the host still playing")
    func withdrawalDuringRead() async throws {
        let demuxer = try openEAC3()
        defer { demuxer.close() }
        var factory = makeFactory(isStopped: { false })
        factory.bitstreamPassthrough = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed)
        factory.readRouteIsHDMI = {
            demuxer.markClosed()
            return true
        }
        await #expect(throws: CancellationError.self) {
            _ = try await factory.make(demuxer: demuxer, streamIndex: demuxer.audioStreamIndex, isLive: false)
        }
    }

    @Test("a load's read does not wait behind a log line's")
    func loadReadPassesLogReads() async {
        let release = DispatchSemaphore(value: 0)
        let logDone = Flag()
        AudioRouteDescription.log(category: .engine, read: {
            _ = release.wait(timeout: .now() + 5)
            logDone.value = true
            return nil
        }) { $0 }
        let answer = await AudioRouteDescription.readOffMain { true }
        #expect(answer)
        #expect(!logDone.value)
        release.signal()
    }

    #if TrueHDObjectAudio
    @Test("a stop during the bed format read ends the build before it touches the stream again")
    func stopDuringFormatRead() async throws {
        guard ObjectAudioRendering.isAvailable else { return }
        let demuxer = try openEAC3()
        // Enough for the route decision, which reads the parameters only.
        let par = try #require(demuxer.stream(at: demuxer.audioStreamIndex)?.pointee.codecpar)
        par.pointee.codec_id = AV_CODEC_ID_TRUEHD
        par.pointee.profile = AV_PROFILE_TRUEHD_ATMOS
        par.pointee.sample_rate = 48_000
        let stopped = Flag()
        let reads = ReadProbe()
        var factory = makeFactory(isStopped: { stopped.value })
        factory.objectAudioRendering = .render(.l714)
        factory.readRouteFormat = {
            reads.record()
            stopped.value = true
            demuxer.close()
            return .apac
        }
        await #expect(throws: CancellationError.self) {
            _ = try await factory.make(demuxer: demuxer, streamIndex: demuxer.audioStreamIndex, isLive: false)
        }
        #expect(reads.onMain == [false])
    }
    #endif

    private func openEAC3() throws -> Demuxer {
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: ProbeTestFixtures.eac3()), formatHint: "mp4")
        return demuxer
    }

    private func makeFactory(isStopped: @escaping @MainActor () -> Bool) -> SoftwareAudioProducerFactory {
        SoftwareAudioProducerFactory(
            objectAudioRendering: .off, rendersDTSXObjectAudio: true, audioShaping: AudioShaping(),
            audioBridgeMode: .surroundCompat, dualLayerRoute: false, logPrefix: "[test]",
            isStopped: isStopped, atmosPrimerWait: {})
    }
}

private final class ReadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var threads: [Bool] = []
    var onMain: [Bool] { lock.withLock { threads } }
    func record() { lock.withLock { threads.append(Thread.isMainThread) } }
}

private final class Ports: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [String]
    init(_ ports: [String]) { self.ports = ports }
    var value: [String] {
        get { lock.withLock { ports } }
        set { lock.withLock { ports = newValue } }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var value: Bool {
        get { lock.withLock { raised } }
        set { lock.withLock { raised = newValue } }
    }
}
