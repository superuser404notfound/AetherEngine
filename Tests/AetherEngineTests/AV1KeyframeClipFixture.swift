import Foundation
@testable import AetherEngine

/// AV1 in Matroska with thirty keyframes one second apart, each in its own Cluster, and the Cues behind them, as a
/// muxer writes them: libavformat opens it without reading the Cues and reads them in its first seek.
///
/// Built from `AV1FilmGrainClipFixture`: its EBML header, its Tracks and thirty copies of its keyframe.
enum AV1KeyframeClipFixture {
    static let keyframeCount = 30

    static func data() throws -> Data {
        let clip = try AV1FilmGrainClipFixture.data()
        // The SeekHead names the Tracks ID too, in front of the element itself. The first SimpleBlock (track 1,
        // relative time 0, keyframe) follows the Cluster's Timestamp of 0.
        guard let tracksID = clip.range(of: Data([0x16, 0x54, 0xAE, 0x6B]), options: .backwards),
              let timestamp = clip.range(of: Data([0xE7, 0x81, 0x00, 0xA3])),
              let header = element(at: 0, idLength: 4, of: clip),
              let tracks = element(at: tracksID.lowerBound, idLength: 4, of: clip),
              let block = element(at: timestamp.upperBound - 1, idLength: 1, of: clip) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        // TimestampScale of 1 ms and the Duration.
        let info = master([0x15, 0x49, 0xA9, 0x66],
                          uint([0x2A, 0xD7, 0xB1], 1_000_000)
                          + master([0x44, 0x89], bytes(Double(keyframeCount * 1000).bitPattern)))
        let clusters = (0..<keyframeCount).map { second in
            master([0x1F, 0x43, 0xB6, 0x75], uint([0xE7], UInt64(second * 1000)) + block)
        }

        // Every number is written with eight bytes, so the SeekHead's size does not depend on its values.
        func seekHead(info: Int, tracks: Int, cues: Int) -> [UInt8] {
            func seek(_ id: [UInt8], _ position: Int) -> [UInt8] {
                master([0x4D, 0xBB], master([0x53, 0xAB], id) + uint([0x53, 0xAC], UInt64(position)))
            }
            return master([0x11, 0x4D, 0x9B, 0x74],
                          seek([0x15, 0x49, 0xA9, 0x66], info) + seek([0x16, 0x54, 0xAE, 0x6B], tracks)
                          + seek([0x1C, 0x53, 0xBB, 0x6B], cues))
        }
        let infoAt = seekHead(info: 0, tracks: 0, cues: 0).count
        let tracksAt = infoAt + info.count
        var position = tracksAt + tracks.count
        var cuePoints: [UInt8] = []
        for (second, cluster) in clusters.enumerated() {
            let track = uint([0xF7], 1) + uint([0xF1], UInt64(position))
            cuePoints += master([0xBB], uint([0xB3], UInt64(second * 1000)) + master([0xB7], track))
            position += cluster.count
        }
        var segment = seekHead(info: infoAt, tracks: tracksAt, cues: position)
        segment += info
        segment += tracks
        for cluster in clusters { segment += cluster }
        segment += master([0x1C, 0x53, 0xBB, 0x6B], cuePoints)
        return Data(header + master([0x18, 0x53, 0x80, 0x67], segment))
    }

    private static func bytes(_ value: UInt64) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }

    /// An element with its size in eight bytes.
    private static func master(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] {
        id + bytes(UInt64(body.count) | 1 << 56) + body
    }

    private static func uint(_ id: [UInt8], _ value: UInt64) -> [UInt8] {
        master(id, bytes(value))
    }

    /// The element of `clip` whose ID begins at `start`, whole: ID, size and body.
    private static func element(at start: Int, idLength: Int, of clip: Data) -> [UInt8]? {
        let sizeAt = start + idLength
        guard sizeAt < clip.endIndex, clip[sizeAt] != 0 else { return nil }
        let sizeLength = clip[sizeAt].leadingZeroBitCount + 1
        guard sizeAt + sizeLength <= clip.endIndex else { return nil }
        var size = Int(clip[sizeAt]) & (0xFF >> sizeLength)
        for byte in clip[(sizeAt + 1)..<(sizeAt + sizeLength)] { size = size << 8 | Int(byte) }
        let end = sizeAt + sizeLength + size
        guard end <= clip.endIndex else { return nil }
        return Array(clip[start..<end])
    }
}
