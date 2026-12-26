import AetherLibavcodec
import AetherLibavutil
import Foundation
import Testing
@testable import AetherEngine

/// AE#1320: a Matroska file without Cues used to be read from its head up to every seek target.
@Suite(.timeLimit(.minutes(3)))
struct MatroskaSeekWithoutCuesTests {

    // MARK: the search

    /// Clusters of uneven size, one every `step` ticks.
    private static func clusters(_ sizes: [Int], step: Int) -> (bytes: [UInt8], positions: [Int64]) {
        var bytes = [UInt8](repeating: 0, count: 100)
        var positions: [Int64] = []
        for (i, size) in sizes.enumerated() {
            positions.append(Int64(bytes.count))
            bytes += UncuedMatroska.cluster(ticks: i * step, blocks: [UncuedMatroska.block(track: 1, rel: 0, key: true, size: size)])
        }
        return (bytes, positions)
    }

    private static func reader(_ bytes: [UInt8]) -> (Int64, Int) -> [UInt8]? {
        { offset, count in Array(bytes[min(Int(offset), bytes.count)..<min(Int(offset) + count, bytes.count)]) }
    }

    @Test("every target lands within the window, also where the bit rate jumps")
    func locatesOnUnevenBitRate() {
        let sizes = (0..<200).map { $0 < 150 ? 2_000 : 60_000 }
        let (bytes, positions) = Self.clusters(sizes, step: 5_000)
        let start = MatroskaClusterLocator.Cluster(position: positions[0], ticks: 0)
        for target in stride(from: Int64(12_345), to: 1_000_000, by: 61_003) {
            let result = MatroskaClusterLocator.locate(
                target: target, window: 8_000, start: start, size: Int64(bytes.count), endTicks: 1_000_000,
                read: Self.reader(bytes))
            #expect(result.cluster.ticks <= target && target - result.cluster.ticks <= 8_000, "target \(target): \(result)")
            #expect(positions.contains(result.cluster.position))
        }
    }

    @Test("a Cluster ID inside a frame is not a cluster")
    func ignoresClusterIDInPayload() {
        var payload = [UInt8](repeating: 0x55, count: 400)
        payload.replaceSubrange(100..<106, with: [0x1F, 0x43, 0xB6, 0x75, 0x84, 0xE7])
        payload.replaceSubrange(200..<204, with: [0x1F, 0x43, 0xB6, 0x75])
        for i in payload.indices { #expect(MatroskaClusterLocator.clusterTicks(payload, at: i) == nil) }
    }

    @Test("a read that fails keeps the best cluster so far")
    func failedReadKeepsStart() {
        let start = MatroskaClusterLocator.Cluster(position: 100, ticks: 0)
        let result = MatroskaClusterLocator.locate(
            target: 500_000, window: 8_000, start: start, size: 1 << 30, endTicks: 1_000_000) { _, _ in nil }
        #expect(result == .init(cluster: start, probes: 1, bytesRead: 0))
    }

    // MARK: the demuxer

    private final class CountingReader: IOReader, @unchecked Sendable {
        private let inner: DataIOReader
        private let lock = NSLock()
        private var count = 0
        private var position: Int64 = 0
        private var furthest: Int64 = 0
        /// Called once, by the first read that goes over bytes past this offset a second time.
        var onReread: (offset: Int64, action: () -> Void)?
        var bytesRead: Int { lock.withLock { count } }
        init(_ data: Data) { inner = DataIOReader(data: data) }
        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            if let hook = onReread, position >= hook.offset, position < furthest {
                onReread = nil
                hook.action()
            }
            let n = inner.read(buffer, size: size)
            if n > 0 {
                lock.withLock { count += Int(n) }
                position += Int64(n)
                furthest = max(furthest, position)
            }
            return n
        }
        func seek(offset: Int64, whence: Int32) -> Int64 {
            let landed = inner.seek(offset: offset, whence: whence)
            if whence == SEEK_SET, landed >= 0 { position = landed }
            return landed
        }
        func close() { inner.close() }
    }

    private static func open(_ data: Data) throws -> (Demuxer, CountingReader) {
        let reader = CountingReader(data)
        let demuxer = Demuxer()
        demuxer.matroskaKeyframeReadSeconds = 120
        try demuxer.open(reader: reader, formatHint: "matroska")
        return (demuxer, reader)
    }

    private static func nextVideo(_ demuxer: Demuxer) throws -> (seconds: Double, key: Bool)? {
        while let read = try demuxer.readPacket() {
            var packet: UnsafeMutablePointer<AVPacket>? = read
            defer { trackedPacketFree(&packet) }
            guard read.pointee.stream_index == 0 else { continue }
            return (Double(read.pointee.pts) / 1000, read.pointee.flags & AV_PKT_FLAG_KEY != 0)
        }
        return nil
    }

    @Test("the producer's seek lands just before each target without reading up to it")
    func producerSeekReadsLittle() throws {
        let file = UncuedMatroska.file()
        let (demuxer, reader) = try Self.open(file)
        defer { demuxer.close() }
        // Forward, back into the gap the first jump left, forward again, and near the head.
        for target in [420.0, 200, 203, 207, 560, 30] {
            let before = reader.bytesRead
            #expect(demuxer.seek(to: Int64(target * 1000), streamIndex: 0))
            let first = try #require(try Self.nextVideo(demuxer))
            #expect(first.seconds <= target && first.seconds >= target - 8, "\(target): \(first)")
            #expect(reader.bytesRead - before < file.count / 5, "\(target) read \(reader.bytesRead - before) of \(file.count)")
        }
    }

    @Test("a seek for a decoder lands on the last keyframe before the target")
    func decoderSeekLandsOnKeyframe() throws {
        let (demuxer, _) = try Self.open(UncuedMatroska.file())
        defer { demuxer.close() }
        for (target, keyframe) in [(427.0, 420.0), (209, 200), (560, 560), (35, 30)] {
            #expect(demuxer.seekBounded(to: target, timeout: 60))
            let first = try #require(try Self.nextVideo(demuxer))
            #expect(first.key && first.seconds == keyframe, "\(target): \(first)")
        }
    }

    @Test("a seek for a decoder reaches a keyframe far behind the target")
    func decoderSeekFindsDistantKeyframe() throws {
        let (demuxer, _) = try Self.open(UncuedMatroska.file(gop: 40))
        defer { demuxer.close() }
        #expect(demuxer.seek(to: 435))
        let first = try #require(try Self.nextVideo(demuxer))
        #expect(first.key && first.seconds == 400, "\(first)")
    }

    @Test("a GOP longer than the search looks back lands on the last known keyframe")
    func veryLongGOP() throws {
        let (demuxer, _) = try Self.open(UncuedMatroska.file(gop: 250))
        defer { demuxer.close() }
        #expect(demuxer.seekBounded(to: 200, timeout: 60))
        let first = try #require(try Self.nextVideo(demuxer))
        #expect(first.key && first.seconds == 0, "\(first)")
    }

    @Test("a cluster a seek landed on is no keyframe for a later seek")
    func clusterLandingIsNoKeyframe() throws {
        let (demuxer, _) = try Self.open(UncuedMatroska.file(gop: 15))
        defer { demuxer.close() }
        while let video = try Self.nextVideo(demuxer), video.seconds < 33 {}
        #expect(demuxer.seek(to: 400_000, streamIndex: 0))
        #expect(demuxer.matroskaIndexedThrough == 30)
        // Past the reach, so this one searches from the cluster at 25 s, which holds no keyframe.
        #expect(demuxer.seekBounded(to: 32, timeout: 60))
        #expect(try Self.nextVideo(demuxer)?.seconds == 30)
        #expect(demuxer.seekBounded(to: 29, timeout: 60))
        let first = try #require(try Self.nextVideo(demuxer))
        #expect(first.key && first.seconds == 15, "\(first)")
        #expect(demuxer.indexedKeyframes(streamIndex: 0) == [0, 15_000, 30_000])
    }

    @Test("Cues that stop early are used as far as they reach")
    func partialCues() throws {
        let (demuxer, _) = try Self.open(UncuedMatroska.file(cues: true, cuesUntil: 100))
        defer { demuxer.close() }
        for (target, keyframe) in [(427.0, 420.0), (57, 50), (300, 300), (99, 90)] {
            #expect(demuxer.seekBounded(to: target, timeout: 60))
            #expect(try Self.nextVideo(demuxer)?.seconds == keyframe, "\(target)")
        }
    }

    @Test("a keyframe read that runs out of time lands further back instead")
    func keyframeReadOutOfTime() throws {
        let (demuxer, _) = try Self.open(UncuedMatroska.file())
        defer { demuxer.close() }
        demuxer.matroskaKeyframeReadSeconds = 0
        #expect(demuxer.seekBounded(to: 427, timeout: 60))
        let first = try #require(try Self.nextVideo(demuxer))
        #expect(first.key && first.seconds <= 410 && first.seconds >= 390, "\(first)")
    }

    @Test("a deadline that fires while looking for the keyframe keeps the cluster already found")
    func deadlineDuringKeyframeRead() throws {
        let file = UncuedMatroska.file(gop: 40)
        let (demuxer, reader) = try Self.open(file)
        defer { demuxer.close() }
        // The search reads the bytes before the target once, the look for a keyframe reads them again.
        var fired = false
        reader.onReread = (Int64(file.count / 600 * 400), {
            fired = true
            demuxer.beginReadDeadline(secondsFromNow: 0)
        })
        #expect(demuxer.seek(to: 435))
        #expect(fired)
        demuxer.endReadDeadline()
        let first = try #require(try Self.nextVideo(demuxer))
        #expect(first.seconds >= 430, "\(first)")
    }

    @Test("a seek leaves the caller's read deadline armed")
    func callerDeadlineSurvives() throws {
        let (demuxer, _) = try Self.open(UncuedMatroska.file())
        defer { demuxer.close() }
        demuxer.beginReadDeadline(secondsFromNow: 0)
        demuxer.seek(to: 427)
        // Past what the AVIO buffer still holds, every read has to run into the deadline.
        var read = 0
        while read < 2_000, let packet = try? demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&owned)
            read += 1
        }
        #expect(read < 2_000)
        demuxer.endReadDeadline()
        #expect(demuxer.seekBounded(to: 427, timeout: 60))
        #expect(try Self.nextVideo(demuxer)?.seconds == 420)
    }

    @Test("AE#1441: a search cut off early lands on the best cluster it found")
    func fewProbesKeepTheBestCluster() {
        let (bytes, positions) = Self.clusters((0..<200).map { $0 < 150 ? 2_000 : 60_000 }, step: 5_000)
        let start = MatroskaClusterLocator.Cluster(position: positions[0], ticks: 0)
        let result = MatroskaClusterLocator.locate(
            target: 900_000, window: 8_000, start: start, size: Int64(bytes.count), endTicks: 1_000_000,
            maxProbes: 3, read: Self.reader(bytes))
        #expect(result.probes <= 3)
        #expect(result.cluster.ticks <= 900_000 && result.cluster.ticks > 0)
        #expect(positions.contains(result.cluster.position))
    }

    /// The reporter's two files: 40 min in 5 s clusters, at 2 then 8 Mbit/s and at 2, 5 and 10 Mbit/s in turn.
    @Test("AE#1441: the few probes are enough where the bit rate changes", arguments: [
        ([2, 8], 1200, 1900), ([2, 8], 1200, 2200), ([2, 5, 10], 120, 1500), ([2, 5, 10], 120, 2100),
    ])
    func fewProbesOnUnevenBitRate(_ rates: [Int], _ sectionSeconds: Int, _ target: Int) {
        var clusters: [MatroskaClusterLocator.Cluster] = []
        var size: Int64 = 4096
        for second in stride(from: 0, to: 2400, by: 5) {
            clusters.append(.init(position: size, ticks: Int64(second * 1000)))
            size += Int64(rates[(second / sectionSeconds) % rates.count] * 1_000_000 / 8 * 5)
        }
        let result = MatroskaClusterLocator.locate(
            target: Int64(target * 1000), window: 8_000, start: clusters[0], size: size, endTicks: 2_400_000,
            maxProbes: MatroskaClusterLocator.maxProbesOnSparingOrigin
        ) { offset, count in
            var chunk = [UInt8](repeating: 0, count: Int(min(Int64(count), size - offset)))
            for cluster in clusters {
                let ticks = (0..<4).reversed().map { UInt8((cluster.ticks >> ($0 * 8)) & 0xFF) }
                for (i, byte) in ([0x1F, 0x43, 0xB6, 0x75, 0xFF, 0xE7, 0x84] + ticks + [0xA3]).enumerated() {
                    let at = cluster.position + Int64(i) - offset
                    if at >= 0, at < Int64(chunk.count) { chunk[Int(at)] = byte }
                }
            }
            return chunk
        }
        #expect(clusters.contains(result.cluster))
        #expect((0...8_000).contains(Int64(target * 1000) - result.cluster.ticks), "\(result)")
    }

    enum Sparing: CaseIterable { case heldConnection, oneRequest }

    @Test("AE#1441: a seek on an origin that wants few requests sends a handful of them", arguments: Sparing.allCases)
    func fewRequestsOnSparingOrigin(_ kind: Sparing) throws {
        let origin = try #require(KeepAliveRangeOrigin(data: UncuedMatroska.file(), contentType: "video/x-matroska"))
        defer { origin.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/film.mkv"))
        if kind == .oneRequest { OriginRequestBudget.shared.setHostLimit(1, for: url) }
        defer { OriginRequestBudget.shared.setHostLimit(nil, for: url) }
        let demuxer = Demuxer()
        demuxer.matroskaKeyframeReadSeconds = 120
        try demuxer.open(url: url, profile: .playback.withHeldSourceConnection(kind == .heldConnection))
        defer { demuxer.close() }
        for target in [420.0, 200, 560] {
            let before = origin.servedRanges.count
            #expect(demuxer.seek(to: Int64(target * 1000), streamIndex: 0))
            let first = try #require(try Self.nextVideo(demuxer))
            #expect(first.seconds <= target && first.seconds > 0, "\(target): \(first)")
            // The probes and the read from the landing.
            #expect(origin.servedRanges.count - before <= MatroskaClusterLocator.maxProbesOnSparingOrigin + 1, "\(target): \(origin.servedRanges.count - before) requests")
        }
        #expect(demuxer.seekBounded(to: 427, timeout: 60))
        let first = try #require(try Self.nextVideo(demuxer))
        #expect(first.key && first.seconds == 420, "\(first)")
    }

    @Test("a file with Cues keeps libavformat's own seek")
    func cuesStayInCharge() throws {
        let (demuxer, _) = try Self.open(UncuedMatroska.file(cues: true))
        defer { demuxer.close() }
        #expect(demuxer.seek(to: 420_000, streamIndex: 0))
        #expect(try Self.nextVideo(demuxer)?.seconds == 420)
        #expect(!demuxer.matroskaIndexHasHoles)
    }
}

/// A 600 s Matroska file in memory: one VP8 track at 5 fps in 5 s clusters, frames of filler bytes.
private enum UncuedMatroska {
    static let gopSeconds = 10.0

    private static func size(_ n: Int) -> [UInt8] {
        [0x01] + stride(from: 48, through: 0, by: -8).map { UInt8((n >> $0) & 0xFF) }
    }
    private static func element(_ id: [UInt8], _ payload: [UInt8]) -> [UInt8] { id + size(payload.count) + payload }
    private static func uint(_ v: Int) -> [UInt8] { (0..<8).map { UInt8((v >> (56 - 8 * $0)) & 0xFF) } }
    private static func float(_ v: Double) -> [UInt8] { uint(Int(v.bitPattern)) }

    static func block(track: UInt8, rel: Int, key: Bool, size: Int) -> [UInt8] {
        element([0xA3], [0x80 | track, UInt8(rel >> 8), UInt8(rel & 0xFF), key ? 0x80 : 0]
            // The lowest bit of a VP8 frame says "not a key frame".
            + [key ? 0x54 : 0x55] + [UInt8](repeating: 0x55, count: size - 1))
    }
    static func cluster(ticks: Int, blocks: [[UInt8]]) -> [UInt8] {
        element([0x1F, 0x43, 0xB6, 0x75], element([0xE7], uint(ticks)) + blocks.flatMap { $0 })
    }

    static func file(gop: Int = Int(gopSeconds), cues: Bool = false, cuesUntil: Int = 600) -> Data {
        let seconds = 600
        let header = element([0x1A, 0x45, 0xDF, 0xA3],
                             element([0x42, 0x82], Array("matroska".utf8)) + element([0x42, 0x87], [4]) + element([0x42, 0x85], [2]))
        let info = element([0x15, 0x49, 0xA9, 0x66],
                           element([0x2A, 0xD7, 0xB1], uint(1_000_000)) + element([0x44, 0x89], float(Double(seconds) * 1000)))
        let video = element([0xE0], element([0xB0], uint(320)) + element([0xBA], uint(180)))
        let tracks = element([0x16, 0x54, 0xAE, 0x6B], element([0xAE],
            element([0xD7], [1]) + element([0x73, 0xC5], [1]) + element([0x83], [1]) + element([0x9C], [0])
                + element([0x86], Array("V_VP8".utf8)) + element([0x23, 0xE3, 0x83], uint(200_000_000)) + video))
        // SeekHead with one fixed-size entry, so the offset of the Cues can be filled in up front.
        func seekHead(_ cuesAt: Int) -> [UInt8] {
            element([0x11, 0x4D, 0x9B, 0x74], element([0x4D, 0xBB],
                element([0x53, 0xAB], [0x1C, 0x53, 0xBB, 0x6B]) + element([0x53, 0xAC], uint(cuesAt))))
        }
        var clusters: [UInt8] = []
        var points: [UInt8] = []
        let headBytes = (cues ? seekHead(0).count : 0) + info.count + tracks.count
        for start in stride(from: 0, to: seconds, by: 5) {
            if start % gop == 0, start < cuesUntil {
                points += element([0xBB], element([0xB3], uint(start * 1000)) + element([0xB7],
                    element([0xF7], [1]) + element([0xF1], uint(headBytes + clusters.count))))
            }
            clusters += cluster(ticks: start * 1000, blocks: (0..<25).map { frame in
                block(track: 1, rel: frame * 200, key: start % gop == 0 && frame == 0, size: 4_000)
            })
        }
        let body = (cues ? seekHead(headBytes + clusters.count) : []) + info + tracks + clusters
            + (cues ? element([0x1C, 0x53, 0xBB, 0x6B], points) : [])
        return Data(header + element([0x18, 0x53, 0x80, 0x67], body))
    }
}
