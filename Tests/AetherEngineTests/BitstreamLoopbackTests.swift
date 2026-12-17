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

    enum Variant: String, CaseIterable, Sendable { case plain, hole, pauseResume, flushThenPause, seek }

    @Test("AC-3 frames come back out of the recording byte for byte", arguments: Variant.allCases)
    func ac3RoundTrip(variant: Variant) async throws {
        let withHole = variant == .hole
        // Noise, so no two frames are alike and each recovered frame names its place in the source.
        let source = fixture("loopnoise51.ac3")
        if !FileManager.default.fileExists(atPath: source.path) {
            try run([ffmpegPath!, "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                     "anoisesrc=r=48000:a=0.3:seed=7,pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0", "-t", "6",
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
        // A seek to 4 s: what a fresh run from there produces (the producer after a flush).
        let seekProducer = try SoftwareBitstreamPassthrough(stream: stream, codec: .ac3)
        var seekBuffers: [CMSampleBuffer] = []
        while let pkt = try demuxer.readPacket() {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            defer { trackedPacketFree(&p) }
            guard pkt.pointee.stream_index == index else { continue }
            packets += 1
            if withHole, packets > 31 { pkt.pointee.pts += shift; pkt.pointee.dts += shift }
            buffers += producer.decode(packet: pkt)
            if variant == .seek, Double(pkt.pointee.pts) * Double(tb.num) / Double(tb.den) >= 4 {
                seekBuffers += seekProducer.decode(packet: pkt)
            }
        }
        #expect(buffers.count > 100)

        let recorder = Process()
        recorder.executableURL = URL(fileURLWithPath: ffmpegPath!)
        recorder.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "avfoundation",
                              "-i", loopbackCapture!, "-t", "9", "-c:a", "pcm_s16le", capture.path]
        try recorder.run()
        try await Task.sleep(nanoseconds: 1_500_000_000)

        EngineLog.handler = { line in if line.contains("AudioOutput") { print("ENGINE " + line) } }
        defer { EngineLog.handler = nil }
        let output = AudioOutput()
        output.renderer.audioOutputDeviceUniqueID = loopbackDevice
        output.keepsBurstsAcrossPause = ProcessInfo.processInfo.environment["AE_LOOPBACK_PLAIN_PAUSE"] == nil
        if ProcessInfo.processInfo.environment["AE_LOOPBACK_PITCH"] == "varispeed" {
            output.renderer.audioTimePitchAlgorithm = .varispeed
        }
        for buffer in buffers { _ = output.enqueue(sampleBuffer: buffer) }
        output.seekClock(to: .zero, rate: 1)
        if variant == .pauseResume {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            output.pause()
            try await Task.sleep(nanoseconds: 1_000_000_000)
            output.setRate(1)
            try await Task.sleep(nanoseconds: 5_000_000_000)
        } else if variant == .seek {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            output.flush()
            for buffer in seekBuffers { _ = output.enqueue(sampleBuffer: buffer) }
            output.seekClock(to: CMTime(value: 4, timescale: 1), rate: 1)
            try await Task.sleep(nanoseconds: 5_000_000_000)
        } else if variant == .flushThenPause {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            output.flush()
            try await Task.sleep(nanoseconds: 500_000_000)
            output.pause()
            try await Task.sleep(nanoseconds: 5_500_000_000)
        } else {
            try await Task.sleep(nanoseconds: 7_000_000_000)
        }
        output.stop()
        for _ in 0..<50 where recorder.isRunning { try await Task.sleep(nanoseconds: 100_000_000) }
        if recorder.isRunning { recorder.terminate() }
        try #require(FileManager.default.fileExists(atPath: capture.path), "the capture never started")

        if let keep = ProcessInfo.processInfo.environment["AE_LOOPBACK_KEEP"] {
            try? FileManager.default.removeItem(atPath: "\(keep)/capture-\(variant).wav")
            try FileManager.default.copyItem(at: capture, to: URL(fileURLWithPath: "\(keep)/capture-\(variant).wav"))
        }
        let pause = Data([0x72, 0xF8, 0x1F, 0x4E, 0x03, 0x00, 0x20, 0x00])
        var raw = try Data(contentsOf: capture)
        var pauses = 0
        // FFmpeg's spdif demuxer stops at a data type it does not know, and pause (3) is one, so the
        // recording is read with its pause bursts blanked.
        while let hit = raw.range(of: pause) {
            raw.replaceSubrange(hit.lowerBound..<hit.lowerBound + 12, with: Data(count: 12))
            pauses += 1
        }
        // Every run starts with pause bursts (the producer's lead-in); a hole adds more.
        #expect(pauses > 0, "no pause bursts in the recording")
        try raw.write(to: capture)
        try run([ffmpegPath!, "-hide_banner", "-loglevel", "error", "-y", "-f", "spdif", "-i", capture.path,
                 "-c", "copy", "-f", "ac3", recovered.path])
        let original = try Data(contentsOf: source)
        let back = try Data(contentsOf: recovered)
        // A few frames go missing at the edges of the recording; the rest must be the source's own bytes.
        #expect(back.count >= original.count / (variant == .flushThenPause ? 4 : 2),
                "recovered \(back.count) of \(original.count) bytes")
        // Every recovered frame is one of the source's, in order. A pause drops a few, nothing else may.
        let frameSize = 1792
        var sourceFrames: [Data: Int] = [:]
        for i in stride(from: 0, to: original.count - frameSize + 1, by: frameSize) {
            sourceFrames[original.subdata(in: i..<i + frameSize)] = i / frameSize
        }
        var lastIndex = -1
        var missing = 0
        for i in stride(from: 0, to: back.count - frameSize + 1, by: frameSize) {
            guard let index = sourceFrames[back.subdata(in: i..<i + frameSize)] else {
                // A plain flush (a seek) cuts the burst that plays with a ~1 ms ramp. Not solved yet.
                withKnownIssue(isIntermittent: true) {
                    Issue.record("recovered frame at byte \(i) is not a source frame")
                } when: { variant == .flushThenPause || variant == .seek }
                return
            }
            #expect(index > lastIndex, "frame \(index) after \(lastIndex)")
            if lastIndex >= 0 { missing += index - lastIndex - 1 }
            lastIndex = index
        }
        #expect(missing <= (variant == .pauseResume ? 12 : variant == .seek ? 80 : 0), "\(missing) frames missing in the middle")
        let pcm = raw.range(of: Data("data".utf8)).map { raw.subdata(in: $0.upperBound + 4..<raw.count) } ?? raw
        // After a pause the fade-in lands on the pause bursts queued for it, which leaves faded samples
        // that are no burst; the data bursts behind them are checked frame by frame above.
        if variant != .pauseResume {
            #expect(Self.strayNonZeroSamples(in: pcm) == 0, "samples outside any burst: something faded a burst")
        }

    }

    /// Non-zero 16-bit samples that belong to no IEC 61937 burst (preamble, Pc, Pd and the payload Pd
    /// announces). A burst the renderer ramped loses its sync words and shows up here.
    static func strayNonZeroSamples(in data: Data) -> Int {
        let bytes = [UInt8](data)
        var covered = [Bool](repeating: false, count: bytes.count)
        var i = 0
        while i + 8 <= bytes.count {
            if bytes[i] == 0x72, bytes[i + 1] == 0xF8, bytes[i + 2] == 0x1F, bytes[i + 3] == 0x4E {
                let bits = Int(bytes[i + 6]) | Int(bytes[i + 7]) << 8
                let end = min(bytes.count, i + 8 + (bits + 15) / 16 * 2)
                for j in i..<end { covered[j] = true }
                i = end
            } else {
                i += 2
            }
        }
        var stray = 0
        for j in stride(from: 0, to: bytes.count - 1, by: 2) where !covered[j] && (bytes[j] != 0 || bytes[j + 1] != 0) {
            stray += 1
        }
        return stray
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
