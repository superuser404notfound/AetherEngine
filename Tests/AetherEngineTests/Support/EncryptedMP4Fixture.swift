import Foundation
import Testing
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// AE#1180: a CENC (`cenc`, AES-CTR) encrypted MP4, built in memory from a synthetic fixture by the
/// bundled mp4 muxer, the way
/// `ffmpeg -c copy -encryption_scheme cenc-aes-ctr -encryption_key K -encryption_kid KID` builds one.
/// Every clip gets a fresh random key and key ID, so no test can pass on a key it was not given.
struct EncryptedMP4Fixture {
    /// `videoAndAudio` (`TwoAudioTrackFixture`, 64x36 H.264 and AAC) encrypts both sample entry kinds,
    /// `encv` and `enca`. VideoToolbox refuses a picture that small, so a test of the native route takes
    /// `nativeVideo` (`ScrubLadderFixture`, 128x72 H.264).
    ///
    /// A fragmented clip takes `nativeVideo` too. FFmpeg's mp4 muxer (n8.1.3, and 9.0.1) resets the
    /// sample encryption info at a fragment boundary only for the track that started the fragment
    /// (`ff_mov_cenc_flush` in `mov_write_single_packet`), so every other track's `senc` keeps the IVs of
    /// all earlier fragments and its later samples cannot be decrypted by anyone. The file is wrong,
    /// not the reader.
    enum Source {
        case videoAndAudio, nativeVideo

        var data: Data { self == .videoAndAudio ? TwoAudioTrackFixture.data : ScrubLadderFixture.data }
        var formatHint: String { self == .videoAndAudio ? "matroska" : "mp4" }
    }

    let data: Data
    /// The same remux without encryption, so its packets are the decrypted ones byte for byte.
    let clear: Data
    let key: Data
    let keyID: Data

    static func make(fragmented: Bool, from source: Source = .videoAndAudio) throws -> EncryptedMP4Fixture {
        let key = randomBytes(), keyID = randomBytes()
        let layout = ["movflags": fragmented ? "+frag_keyframe+empty_moov" : ""]
        let data = try remux(source, options: layout.merging([
            "encryption_scheme": "cenc-aes-ctr",
            "encryption_key": hex(key),
            "encryption_kid": hex(keyID),
        ]) { $1 })
        return EncryptedMP4Fixture(data: data, clear: try remux(source, options: layout), key: key, keyID: keyID)
    }

    static func payloads(of demuxer: Demuxer) throws -> [Int32: [Data]] {
        var result: [Int32: [Data]] = [:]
        while let packet = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&owned) }
            let bytes = packet.pointee.data.map { Data(bytes: $0, count: Int(packet.pointee.size)) } ?? Data()
            result[packet.pointee.stream_index, default: []].append(bytes)
        }
        return result
    }

    func writeToTemporaryFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cenc-\(UUID().uuidString).mp4")
        try data.write(to: url)
        return url
    }

    static func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    private static func randomBytes() -> Data { Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }) }

    private static func remux(_ source: Source, options: [String: String]) throws -> Data {
        let input = Demuxer()
        defer { input.close() }
        try input.open(reader: DataIOReader(data: source.data), formatHint: source.formatHint)

        var output: UnsafeMutablePointer<AVFormatContext>?
        try #require(avformat_alloc_output_context2(&output, nil, "mp4", nil) >= 0)
        let context = try #require(output)
        defer { avformat_free_context(context) }
        var io: UnsafeMutablePointer<AVIOContext>?
        try #require(avio_open_dyn_buf(&io) >= 0)
        let buffer = try #require(io)
        context.pointee.pb = buffer
        var bytes: UnsafeMutablePointer<UInt8>?
        var bufferClosed = false
        defer {
            if !bufferClosed { _ = avio_close_dyn_buf(buffer, &bytes) }
            av_free(bytes)
        }

        var index: Int32 = 0
        while let source = input.stream(at: index) {
            index += 1
            let target = try #require(avformat_new_stream(context, nil))
            try #require(avcodec_parameters_copy(target.pointee.codecpar, source.pointee.codecpar) >= 0)
            target.pointee.codecpar.pointee.codec_tag = 0
            target.pointee.time_base = source.pointee.time_base
        }
        var dictionary: OpaquePointer?
        defer { av_dict_free(&dictionary) }
        for (name, value) in options where !value.isEmpty { av_dict_set(&dictionary, name, value, 0) }
        try #require(avformat_write_header(context, &dictionary) >= 0)
        while let packet = try input.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&owned) }
            let index = Int(packet.pointee.stream_index)
            let source = try #require(input.stream(at: Int32(index)))
            let target = try #require(context.pointee.streams[index])
            av_packet_rescale_ts(packet, source.pointee.time_base, target.pointee.time_base)
            packet.pointee.pos = -1
            try #require(av_interleaved_write_frame(context, packet) >= 0)
        }
        try #require(av_write_trailer(context) >= 0)
        let count = avio_close_dyn_buf(buffer, &bytes)
        bufferClosed = true
        context.pointee.pb = nil
        try #require(count > 0)
        return Data(bytes: try #require(bytes), count: Int(count))
    }
}
