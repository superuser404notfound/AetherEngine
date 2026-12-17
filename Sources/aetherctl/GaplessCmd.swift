import Foundation
import AetherEngine
import AVFoundation
import Combine
import CoreAudio

// MARK: - gapless (AE#1288), measure the join between a track and its preloaded successor.

/// Plays the last seconds of `url1` with `url2` preloaded and records what the process actually sends
/// to the speakers across the join. The capture is a CoreAudio process tap on this process, so the
/// same measurement covers both audio hosts. The AVPlayer host renders inside AVFoundation, where the
/// engine's own audio tap never sees it.
///
/// The pairs from `Scripts/gapless-fixtures.sh` are one continuous 441 Hz sine cut in two. A clean
/// join therefore shows no silent run, no dip in level, no jump in the sine's phase and no sample
/// step larger than the sine's own.
func runGapless(url1: URL, url2: URL, path: DecodePath, captureSeconds: Double, lead: Double,
                outPath: String?) -> Int32 {
    print(EngineLog.redacted("aetherctl gapless: \(url1.absoluteString) -> \(url2.absoluteString) "
        + "path=\(path.rawValue) lead=\(lead)s capture=\(captureSeconds)s"))
    EngineLog.handler = { print($0) }
    let box = UncheckedBox<Int32?>(nil)
    Task { @MainActor in
        box.value = await gaplessMeasurement(url1: url1, url2: url2, path: path,
                                             captureSeconds: captureSeconds, lead: lead, outPath: outPath)
        CFRunLoopStop(CFRunLoopGetMain())
    }
    CFRunLoopRun()
    return box.value ?? 1
}

@MainActor
private func gaplessMeasurement(url1: URL, url2: URL, path: DecodePath, captureSeconds: Double,
                                lead: Double, outPath: String?) async -> Int32 {
    let engine: AetherEngine
    do {
        engine = try AetherEngine()
    } catch {
        print("ERROR: engine init failed: \(error.localizedDescription)")
        return 1
    }
    var options = LoadOptions(audioOnly: true)
    options.preferredDecodePath = path
    options.autoplay = false
    do {
        try await engine.load(url: url1, options: options)
    } catch {
        print("ERROR: load failed: \(error.localizedDescription)")
        return 1
    }
    let host1 = hostName(engine)
    // The AVPlayer host learns the duration after load returns.
    for _ in 0..<100 where engine.duration <= 0 {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    let duration1 = engine.duration
    print(String(format: "loaded host=%@ decoder=%@ duration=%.3fs", host1,
                 engine.activeAudioDecoder ?? "?", duration1))

    var advancedAt: Date?
    var advancedToken: String?
    var lastJoin: PreloadJoin?
    var cancellables = Set<AnyCancellable>()
    engine.didAdvanceToPreloaded.sink { token in
        advancedAt = Date()
        advancedToken = token
    }.store(in: &cancellables)
    engine.$preloadedNext.sink { state in
        if case .ready(_, let join) = state { lastJoin = join }
    }.store(in: &cancellables)

    guard engine.preloadNext(PreloadItem(url: url2, token: "track-2")) else {
        print("ERROR: preloadNext refused (state=\(engine.preloadedNext))")
        return 1
    }
    for _ in 0..<100 {
        if case .preparing = engine.preloadedNext {
            try? await Task.sleep(nanoseconds: 50_000_000)
        } else { break }
    }
    print("preload state=\(engine.preloadedNext)")

    // A lead at least as long as the item plays it from the start, with no seek at all.
    if lead < duration1 {
        await engine.seek(to: duration1 - lead, exact: true)
    }
    engine.play()
    // The process has no audio object until it first plays, so the tap starts a moment after play.
    try? await Task.sleep(nanoseconds: 250_000_000)

    let capture: ProcessTapCapture
    do {
        capture = try ProcessTapCapture(maxSeconds: captureSeconds + 2)
        try capture.start()
    } catch {
        print("ERROR: process tap: \(error)")
        engine.stop()
        return 1
    }
    let captureStart = Date()
    try? await Task.sleep(nanoseconds: UInt64(captureSeconds * 1_000_000_000))
    capture.stop()
    let host2 = hostName(engine)
    let endState = engine.state
    engine.stop()

    let samples = capture.channel0()
    let rate = capture.sampleRate
    if let outPath { writeMonoWAV(samples: samples, sampleRate: Int(rate), to: outPath) }

    let join: String
    if advancedToken == "track-2" {
        join = lastJoin == .gapless ? "gapless" : "fallback"
    } else {
        join = "none"
    }
    let eventMs = advancedAt.map { Int($0.timeIntervalSince(captureStart) * 1000) }
    let analysis = JoinAnalysis(samples: samples, sampleRate: rate, toneHz: 441,
                                skipHeadSeconds: 0.1, skipTailSeconds: 0.1)
    print(String(format: "capture rate=%.0f frames=%d tap_gaps=%d state_after=%@ host_after=%@",
                 rate, samples.count, capture.timelineGaps, "\(endState)", host2))
    print(analysis.detail)
    print("join=\(join) host=\(host1) silent_samples=\(analysis.silentSamples) "
          + "boundary_ms=\(eventMs.map(String.init) ?? "none") "
          + String(format: "dip_ms=%.1f phase_jump_samples=%.2f step_ratio=%.2f worst_at_ms=%d verdict=%@",
                   analysis.dipMs, analysis.phaseJumpSourceSamples, analysis.stepRatio,
                   analysis.worstAtMs, analysis.verdict))
    return join == "none" ? 2 : 0
}

/// Runs the same analysis on a WAV file, for a reference join made offline (two decoded halves
/// concatenated), so a format's own seam can be told apart from what the engine adds.
func runGaplessAnalyze(path: String) -> Int32 {
    do {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            print("ERROR: cannot allocate \(file.length) frames")
            return 1
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else {
            print("ERROR: \(path) did not read as float PCM")
            return 1
        }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        let analysis = JoinAnalysis(samples: samples, sampleRate: format.sampleRate, toneHz: 441,
                                    skipHeadSeconds: 0.1, skipTailSeconds: 0.1)
        print(analysis.detail)
        print(String(format: "reference rate=%.0f frames=%d silent_samples=%d dip_ms=%.1f "
                     + "phase_jump_samples=%.2f step_ratio=%.2f worst_at_ms=%d verdict=%@",
                     format.sampleRate, samples.count, analysis.silentSamples, analysis.dipMs,
                     analysis.phaseJumpSourceSamples, analysis.stepRatio, analysis.worstAtMs, analysis.verdict))
        return 0
    } catch {
        print("ERROR: \(error.localizedDescription)")
        return 1
    }
}

@MainActor
private func hostName(_ engine: AetherEngine) -> String {
    engine.activeAudioDecoder == "AVPlayer" ? "avplayer" : "ffmpeg"
}

/// Reads the rendered PCM of this process through a private CoreAudio process tap, muted at the
/// speakers while it runs.
private final class ProcessTapCapture: @unchecked Sendable {
    enum Failure: Error { case status(String, OSStatus) }

    private var tapID = AudioObjectID(0)
    private var aggregateID = AudioObjectID(0)
    private var procID: AudioDeviceIOProcID?
    private let buffer: UnsafeMutablePointer<Float>
    private let capacity: Int
    private var count = 0
    private var channels = 2
    private var nextSampleTime: Float64 = -1
    private(set) var timelineGaps = 0
    private(set) var sampleRate: Double = 48_000

    init(maxSeconds: Double) throws {
        capacity = Int(maxSeconds * 192_000)
        buffer = .allocate(capacity: capacity)
        let process = try Self.ownProcessObject()
        let description = CATapDescription(stereoMixdownOfProcesses: [process])
        description.uuid = UUID()
        description.muteBehavior = .mutedWhenTapped
        description.isPrivate = true
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw Failure.status("create tap", status) }

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        guard status == noErr else { throw Failure.status("tap format", status) }
        sampleRate = format.mSampleRate
        channels = Int(max(1, format.mChannelsPerFrame))

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "aetherctl-gapless",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { throw Failure.status("create aggregate", status) }
    }

    deinit {
        if aggregateID != 0 { AudioHardwareDestroyAggregateDevice(aggregateID) }
        if tapID != 0 { AudioHardwareDestroyProcessTap(tapID) }
        buffer.deallocate()
    }

    func start() throws {
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { [self] _, input, inputTime, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let first = list.first, let data = first.mData else { return }
            let interleaved = Int(first.mNumberChannels)
            let frames = Int(first.mDataByteSize) / 4 / max(1, interleaved)
            // A callback the tap skipped would read as a phase jump in the audio, so count it apart.
            let time = inputTime.pointee.mSampleTime
            if nextSampleTime >= 0, abs(time - nextSampleTime) > 0.5 { timelineGaps += 1 }
            nextSampleTime = time + Float64(frames)
            let pcm = data.assumingMemoryBound(to: Float.self)
            let room = min(frames, capacity - count)
            for i in 0..<max(0, room) { buffer[count + i] = pcm[i * max(1, interleaved)] }
            count += max(0, room)
        }
        guard status == noErr else { throw Failure.status("ioproc", status) }
        let started = AudioDeviceStart(aggregateID, procID)
        guard started == noErr else { throw Failure.status("start", started) }
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(aggregateID, procID)
        AudioDeviceDestroyIOProcID(aggregateID, procID)
        self.procID = nil
    }

    func channel0() -> [Float] { Array(UnsafeBufferPointer(start: buffer, count: count)) }

    private static func ownProcessObject() throws -> AudioObjectID {
        var pid = getpid()
        var object = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        guard status == noErr, object != 0 else { throw Failure.status("process object", status) }
        return object
    }
}

/// What a join did to a steady sine. Every number is read from the rendered PCM alone.
struct JoinAnalysis {
    /// Samples inside runs of at least four near-zero samples. A sine at this level never stays
    /// near zero for more than one sample, so only real silence counts.
    var silentSamples = 0
    /// How long the level dropped below half the steady amplitude (a fade, or decoded padding that
    /// is not quite zero).
    var dipMs = 0.0
    /// The largest jump of the sine's phase between neighbouring windows, in samples of the 44.1 kHz
    /// source. Lost or doubled samples show here, modulo one period (100 samples).
    var phaseJumpSourceSamples = 0.0
    /// The largest sample-to-sample step against the steady sine's own largest step. A click is well
    /// above 1.
    var stepRatio = 0.0
    var worstAtMs = 0
    var detail = ""

    var verdict: String {
        if silentSamples > 0 || dipMs > 0 { return "gap" }
        if abs(phaseJumpSourceSamples) > 1 || stepRatio > 1.5 { return "click" }
        return "clean"
    }

    init(samples: [Float], sampleRate: Double, toneHz: Double, skipHeadSeconds: Double, skipTailSeconds: Double) {
        let head = Int(skipHeadSeconds * sampleRate)
        let tail = samples.count - Int(skipTailSeconds * sampleRate)
        guard tail - head > Int(sampleRate * 0.5) else {
            detail = "analysis: capture too short (\(samples.count) frames)"
            return
        }
        let x = Array(samples[head..<tail])

        // The steady amplitude is the median of the per-period peaks.
        let period = max(2, Int((sampleRate / toneHz).rounded(.up)))
        var peaks: [Float] = []
        var i = 0
        while i + period <= x.count {
            var p: Float = 0
            for j in i..<(i + period) { p = max(p, abs(x[j])) }
            peaks.append(p)
            i += period
        }
        let amplitude = peaks.sorted()[peaks.count / 2]
        guard amplitude > 1e-4 else {
            detail = "analysis: the capture is silent (peak median \(amplitude))"
            silentSamples = x.count
            return
        }

        let quiet = amplitude * 0.01
        var run = 0
        var firstSilent: Int?
        for (n, v) in x.enumerated() {
            if abs(v) < quiet {
                run += 1
            } else {
                if run >= 4 { silentSamples += run; firstSilent = firstSilent ?? (n - run) }
                run = 0
            }
        }
        if run >= 4 { silentSamples += run; firstSilent = firstSilent ?? (x.count - run) }

        // A dip is a one-period peak below half the steady amplitude.
        var dipSamples = 0
        var firstDip: Int?
        for (k, p) in peaks.enumerated() where p < amplitude * 0.5 {
            dipSamples += period
            firstDip = firstDip ?? k * period
        }
        dipMs = Double(dipSamples) / sampleRate * 1000

        // A click shows as a step larger than the steady sine's largest one.
        let expectedStep = Double(amplitude) * 2 * sin(Double.pi * toneHz / sampleRate)
        var maxStep: Float = 0
        var stepAt = 0
        for n in 1..<x.count {
            let s = abs(x[n] - x[n - 1])
            if s > maxStep { maxStep = s; stepAt = n }
        }
        stepRatio = Double(maxStep) / expectedStep

        // Phase: Hann-windowed demodulation per 20 ms window, then the jump between neighbours
        // against the advance a steady tone makes over one window.
        let window = Int(sampleRate * 0.02)
        var phases: [Double] = []
        var w = 0
        while w + window <= x.count {
            var re = 0.0, im = 0.0
            for j in 0..<window {
                let hann = 0.5 - 0.5 * cos(2 * Double.pi * Double(j) / Double(window - 1))
                let t = Double(w + j) / sampleRate
                let v = Double(x[w + j]) * hann
                re += v * cos(2 * Double.pi * toneHz * t)
                im -= v * sin(2 * Double.pi * toneHz * t)
            }
            phases.append(atan2(im, re))
            w += window
        }
        var worstPhase = 0.0
        var phaseAt = 0
        for k in 1..<max(1, phases.count) {
            var d = phases[k] - phases[k - 1]
            while d > Double.pi { d -= 2 * Double.pi }
            while d < -Double.pi { d += 2 * Double.pi }
            if abs(d) > abs(worstPhase) { worstPhase = d; phaseAt = k * window }
        }
        // One period of the source tone is 44100 / 441 = 100 source samples.
        phaseJumpSourceSamples = worstPhase / (2 * Double.pi) * (44_100 / toneHz)

        let worst: Int
        if let s = firstSilent { worst = s } else if let d = firstDip { worst = d }
        else if abs(phaseJumpSourceSamples) > 1 { worst = phaseAt } else { worst = stepAt }
        worstAtMs = Int(Double(worst + head) / sampleRate * 1000)
        detail = String(format: "analysis: amplitude=%.4f expected_step=%.5f max_step=%.5f@%dms "
                        + "phase_jump=%.3frad@%dms silent=%d dip=%.1fms",
                        amplitude, expectedStep, maxStep, Int(Double(stepAt + head) / sampleRate * 1000),
                        worstPhase, Int(Double(phaseAt + head) / sampleRate * 1000), silentSamples, dipMs)
    }
}

private func writeMonoWAV(samples: [Float], sampleRate: Int, to path: String) {
    var data = Data()
    func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    let bytes = UInt32(samples.count * 4)
    data.append(contentsOf: Array("RIFF".utf8)); le(UInt32(36) + bytes)
    data.append(contentsOf: Array("WAVEfmt ".utf8)); le(UInt32(16)); le(UInt16(3)); le(UInt16(1))
    le(UInt32(sampleRate)); le(UInt32(sampleRate * 4)); le(UInt16(4)); le(UInt16(32))
    data.append(contentsOf: Array("data".utf8)); le(bytes)
    samples.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
    FileManager.default.createFile(atPath: path, contents: data)
}
