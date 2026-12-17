#if os(macOS)
import Testing
import Foundation
import CoreMedia
import AVFoundation
@testable import AetherEngine
import AetherLibavcodec

/// The passthrough route end to end on a Mac: demuxer, `SoftwareBitstreamPassthrough`, `AudioOutput` and the
/// sample-buffer renderer, played into a loopback device and recorded back. FFmpeg's spdif demuxer then has
/// to find the source's frames, unchanged, in the recording. This proves the engine and the renderer leave
/// the bursts intact; what tvOS does at HDMI it cannot say.
///
/// Opt-in, it needs a loopback driver and the ffmpeg CLI:
///
///     brew install --cask blackhole-2ch && brew install ffmpeg
///     AE_LOOPBACK_DEVICE=BlackHole2ch_UID AE_LOOPBACK_CAPTURE=":BlackHole 2ch" swift test --filter BitstreamLoopback
///
/// The device runs at 48 kHz (Audio MIDI Setup), and its volume stays at full scale. The process that runs
/// the tests needs microphone access (System Settings > Privacy & Security > Microphone, the terminal app):
/// without it every capture waits for a prompt that a test run never shows, so the suite stays off.
private let loopbackDevice = ProcessInfo.processInfo.environment["AE_LOOPBACK_DEVICE"]
private let loopbackCapture = ProcessInfo.processInfo.environment["AE_LOOPBACK_CAPTURE"]

private func fixture(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/user/iec61937").appendingPathComponent(name)
}

private let ffmpegPath = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

@Suite("Bitstream passthrough survives the renderer (loopback)", .serialized, .timeLimit(.minutes(3)),
       .enabled(if: loopbackDevice != nil && loopbackCapture != nil && ffmpegPath != nil
                 && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                "set AE_LOOPBACK_DEVICE and AE_LOOPBACK_CAPTURE, install ffmpeg, grant microphone access"))
@MainActor
struct BitstreamLoopbackTests {

    @Test("AC-3 frames come back out of the recording byte for byte", arguments: [false, true])
    func ac3RoundTrip(withHole: Bool) async throws {
        let source = fixture("loop51.ac3")
        if !FileManager.default.fileExists(atPath: source.path) {
            try run([ffmpegPath!, "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                     "sine=f=440:r=48000,pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0", "-t", "6",
                     "-c:a", "ac3", "-b:a", "448k", source.path])
        }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("ae-loopback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let capture = work.appendingPathComponent("capture.wav")
        let recovered = work.appendingPathComponent("recovered.ac3")

        // Every burst of the file, through the producer the session uses.
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: source)
        let index = demuxer.audioStreamIndex
        let stream = try #require(demuxer.stream(at: index))
        let tb = stream.pointee.time_base
        // With a hole: 200 ms cut out after the first second, which the producer fills with pause bursts.
        let shift = Int64(0.2 * Double(tb.den) / Double(tb.num))
        var packets = 0
        let producer = try SoftwareBitstreamPassthrough(stream: stream, codec: .ac3)
        var buffers: [CMSampleBuffer] = []
        while let pkt = try demuxer.readPacket() {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            defer { trackedPacketFree(&p) }
            guard pkt.pointee.stream_index == index else { continue }
            packets += 1
            if withHole, packets > 31 { pkt.pointee.pts += shift; pkt.pointee.dts += shift }
            buffers += producer.decode(packet: pkt)
        }
        #expect(buffers.count > 100)

        let recorder = Process()
        recorder.executableURL = URL(fileURLWithPath: ffmpegPath!)
        recorder.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "avfoundation",
                              "-i", loopbackCapture!, "-t", "9", "-c:a", "pcm_s16le", capture.path]
        try recorder.run()
        try await Task.sleep(nanoseconds: 1_500_000_000)

        let output = AudioOutput()
        output.renderer.audioOutputDeviceUniqueID = loopbackDevice
        for buffer in buffers { _ = output.enqueue(sampleBuffer: buffer) }
        output.seekClock(to: .zero, rate: 1)
        try await Task.sleep(nanoseconds: 7_000_000_000)
        output.stop()
        for _ in 0..<50 where recorder.isRunning { try await Task.sleep(nanoseconds: 100_000_000) }
        if recorder.isRunning { recorder.terminate() }
        try #require(FileManager.default.fileExists(atPath: capture.path), "the capture never started")

        let pause = Data([0x72, 0xF8, 0x1F, 0x4E, 0x03, 0x00, 0x20, 0x00])
        var raw = try Data(contentsOf: capture)
        var pauses = 0
        // FFmpeg's spdif demuxer stops at a data type it does not know, and pause (3) is one, so the
        // recording is read with its pause bursts blanked.
        while let hit = raw.range(of: pause) {
            raw.replaceSubrange(hit.lowerBound..<hit.lowerBound + 12, with: Data(count: 12))
            pauses += 1
        }
        #expect((pauses > 0) == withHole, "\(pauses) pause bursts in the recording")
        try raw.write(to: capture)
        try run([ffmpegPath!, "-hide_banner", "-loglevel", "error", "-y", "-f", "spdif", "-i", capture.path,
                 "-c", "copy", "-f", "ac3", recovered.path])
        let original = try Data(contentsOf: source)
        let back = try Data(contentsOf: recovered)
        // A few frames go missing at the edges of the recording; the rest must be the source's own bytes.
        #expect(back.count >= original.count / 2, "recovered \(back.count) of \(original.count) bytes")
        let probe = back.prefix(1792)
        let start = try #require(original.range(of: probe)?.lowerBound, "first recovered frame not in the source")
        let slice = original[start..<min(original.endIndex, start + back.count)]
        #expect(Data(slice) == back.prefix(slice.count))

    }

    private func run(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(args.joined(separator: " ")) failed")
    }
}
#endif
