import Foundation
import CoreMedia
import AVFoundation
import AudioToolbox
import CoreAudio
import os

/// AE#1302: the frames `RemoteIOBurstOutput` plays, kept by their frame on the renderer axis, and the
/// read position that stays contiguous unless the clock moved away from it. Not thread-safe; the output
/// guards it with its lock. Platform independent so the macOS suite tests it.
struct BurstRing: ~Copyable {
    let bytesPerFrame: Int
    let capacityFrames: Int64
    private let storage: UnsafeMutableRawPointer
    private let idle: UnsafeMutableRawPointer
    let idleFrames: Int
    private(set) var validFrom: Int64 = 0
    private(set) var validTo: Int64 = 0
    private(set) var hasData = false
    private(set) var nextFrame: Int64?
    private var idleOffset = 0
    private(set) var resyncs = 0
    private(set) var framesFromRing: Int64 = 0
    private(set) var framesMissing: Int64 = 0
    /// Frames played idle after a resync instead of the rest of the burst the clock landed in.
    private(set) var framesAligned: Int64 = 0
    /// After a resync, the read plays idle up to here: the first burst preamble at or after the frame due.
    private var alignedUntil: Int64?
    /// How far past the frame due a resync looks for the next preamble. Longer than any burst period the
    /// muxer writes (a DTS-HD type IV burst at 192 kHz is 8192 frames).
    static let alignSearchFrames: Int64 = 16_384
    /// Frames the clock may drift from the read position before the read follows it.
    let toleranceFrames: Int64
    /// The longest gap between two writes that is filled with idle frames instead of starting over.
    private var idleFillLimit: Int64 { Int64(idleFrames) }

    init(channels: Int, capacityFrames: Int64, idlePattern: [UInt8], toleranceFrames: Int64) {
        bytesPerFrame = 2 * channels
        self.capacityFrames = capacityFrames
        self.toleranceFrames = toleranceFrames
        storage = UnsafeMutableRawPointer.allocate(byteCount: Int(capacityFrames) * bytesPerFrame, alignment: 16)
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: Int(capacityFrames) * bytesPerFrame)
        idleFrames = max(1, idlePattern.count / bytesPerFrame)
        idle = UnsafeMutableRawPointer.allocate(byteCount: idleFrames * bytesPerFrame, alignment: 16)
        idle.initializeMemory(as: UInt8.self, repeating: 0, count: idleFrames * bytesPerFrame)
        idlePattern.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { idle.copyMemory(from: base, byteCount: min(bytes.count, idleFrames * bytesPerFrame)) }
        }
    }

    deinit {
        storage.deallocate()
        idle.deallocate()
    }

    /// Contiguous frames append; a gap is filled with idle frames; an overlap overwrites (a queue the
    /// renderer got again after a pause); a jump further than the ring holds starts over.
    mutating func write(_ source: UnsafeRawPointer, at start: Int64, frames: Int64) {
        guard frames > 0 else { return }
        var source = source
        var start = start
        var frames = frames
        let end = start + frames
        // A gap of more than a second starts over rather than filling it, which would hold the render
        // thread out of the lock for the whole copy.
        if !hasData || start > validTo + idleFillLimit || end <= validTo - capacityFrames {
            hasData = true
            validFrom = start
            validTo = start
        } else if start > validTo {
            fillIdle(from: validTo, to: start)
        } else if start < validTo - capacityFrames {
            // Only the part still inside the window lands, or it would overwrite newer frames.
            let skip = validTo - capacityFrames - start
            source += Int(skip) * bytesPerFrame
            start += skip
            frames -= skip
        }
        copy(from: source, at: start, frames: frames)
        validTo = max(validTo, end)
        validFrom = max(min(validFrom, start), validTo - capacityFrames)
    }

    /// Forgets the read position, so the next read follows the clock exactly. For a cycle that played idle
    /// because the clock stopped or the output was silenced: the stream is broken there anyway, and a
    /// read that went on from the old position would stay up to the tolerance off.
    mutating func forgetPosition() {
        nextFrame = nil
        alignedUntil = nil
    }

    mutating func clear() {
        hasData = false
        validFrom = 0
        validTo = 0
        nextFrame = nil
        alignedUntil = nil
    }

    /// `frames` frames for the cycle the clock puts at `due`. Reads on from the last cycle while the clock
    /// agrees within the tolerance, and jumps to `due` otherwise (the start, a seek, a resume).
    mutating func read(due: Int64, frames: Int, into buffer: UnsafeMutableRawPointer) {
        if nextFrame == nil || abs(due - nextFrame!) > toleranceFrames {
            nextFrame = due
            resyncs += 1
            // A read that starts inside a burst hands the receiver half a burst. Idle up to the next
            // preamble instead, on the same timing (mikhoeg-stack measured far fewer broken frames per seek).
            alignedUntil = nextPreamble(from: due)
        }
        var at = nextFrame!
        var written = 0
        while written < frames {
            let destination = buffer + written * bytesPerFrame
            if let until = alignedUntil, at < until {
                let run = Int(min(Int64(frames - written), until - at))
                writeIdle(frames: run, into: destination)
                written += run
                at += Int64(run)
                framesAligned += Int64(run)
            } else if hasData, at >= validFrom, at < validTo {
                let slot = (at % capacityFrames + capacityFrames) % capacityFrames
                let run = Int(min(Int64(frames - written), validTo - at, capacityFrames - slot))
                destination.copyMemory(from: storage + Int(slot) * bytesPerFrame, byteCount: run * bytesPerFrame)
                written += run
                at += Int64(run)
                framesFromRing += Int64(run)
            } else {
                let run = hasData && at < validFrom ? Int(min(Int64(frames - written), validFrom - at)) : frames - written
                writeIdle(frames: run, into: destination)
                written += run
                at += Int64(run)
                framesMissing += Int64(run)
            }
        }
        nextFrame = at
    }

    /// Idle frames, the read position untouched: a stopped clock, a mute.
    mutating func writeIdle(frames: Int, into buffer: UnsafeMutableRawPointer) {
        var written = 0
        while written < frames {
            let run = min(frames - written, idleFrames - idleOffset)
            (buffer + written * bytesPerFrame).copyMemory(from: idle + idleOffset * bytesPerFrame,
                                                          byteCount: run * bytesPerFrame)
            written += run
            idleOffset = (idleOffset + run) % idleFrames
        }
    }

    /// The first frame at or after `from` that opens an IEC 61937 burst (Pa 0xF872, Pb 0x4E1F in the first
    /// two channels), or nil when `from` is not stored or none follows within the search window.
    private func nextPreamble(from: Int64) -> Int64? {
        guard hasData, from >= validFrom, from < validTo else { return nil }
        let end = min(validTo, from + Self.alignSearchFrames)
        var at = from
        while at < end {
            let slot = (at % capacityFrames + capacityFrames) % capacityFrames
            let frame = storage + Int(slot) * bytesPerFrame
            if frame.load(as: UInt16.self) == 0xF872, frame.load(fromByteOffset: 2, as: UInt16.self) == 0x4E1F {
                return at
            }
            at += 1
        }
        return nil
    }

    private func copy(from source: UnsafeRawPointer, at start: Int64, frames: Int64) {
        var done: Int64 = 0
        while done < frames {
            let slot = ((start + done) % capacityFrames + capacityFrames) % capacityFrames
            let run = min(frames - done, capacityFrames - slot)
            (storage + Int(slot) * bytesPerFrame).copyMemory(from: source + Int(done) * bytesPerFrame,
                                                             byteCount: Int(run) * bytesPerFrame)
            done += run
        }
    }

    private func fillIdle(from: Int64, to: Int64) {
        var at = max(from, to - capacityFrames)
        while at < to {
            let run = min(to - at, Int64(idleFrames))
            copy(from: UnsafeRawPointer(idle), at: at, frames: run)
            at += run
        }
    }
}

/// What Remote IO checks in the session while bursts play (`RemoteIOBurstOutput.sessionChange`). Plain
/// values, so it is testable where there is no audio session.
enum BitstreamSessionWatch {
    /// Off HDMI the route change owns the session, and its own rebuild does not count as a failure.
    static func change(expectedRate: Double, rate: Double, expectsDefaultMode: Bool, mode: String,
                       defaultMode: String, routeIsHDMI: Bool = true) -> String? {
        guard routeIsHDMI else { return nil }
        if rate > 0, Int(rate.rounded()) != Int(expectedRate.rounded()) {
            return "the session's sample rate went from \(Int(expectedRate)) to \(Int(rate)) Hz"
        }
        if expectsDefaultMode, mode != defaultMode {
            return "the session's mode went from \(defaultMode) to \(mode)"
        }
        return nil
    }
}

#if os(iOS) || os(tvOS)

/// AE#1302: in movie playback mode audiomxd adds the Enhance Dialogue processor to the mix once Remote IO
/// connects, and the processed bursts reach the receiver as static, then silence (mickey2266, HW-Q990F). So
/// the session is in `.default` while any Remote IO burst output lives. Counted per process, not per output:
/// an old output stops asynchronously, and its late restore would otherwise put movie playback back under
/// the next title's Remote IO.
enum DefaultModeHold {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var holders = 0
    nonisolated(unsafe) private static var replaced: AVAudioSession.Mode?

    /// Whether the session is in `.default` afterwards. Where tvOS refuses the switch, the bursts play in
    /// the old mode as before, and the session watch must not read that as a host's change.
    @discardableResult
    static func acquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        holders += 1
        let session = AVAudioSession.sharedInstance()
        guard holders == 1 else { return session.mode == .default }
        let previous = session.mode
        guard previous != .default else { return true }
        do {
            try session.setMode(.default)
            replaced = previous
            EngineLog.emit("[RemoteIOBurst] session mode \(previous.rawValue) -> default while Remote IO plays", category: .swPlayback)
            return true
        } catch {
            EngineLog.emit("[RemoteIOBurst] session mode stays \(previous.rawValue): \(error)", category: .swPlayback)
            return false
        }
    }

    /// The last holder puts the replaced mode back, unless someone else changed it meanwhile.
    static func release() {
        lock.lock()
        defer { lock.unlock() }
        holders = max(0, holders - 1)
        guard holders == 0, let mode = replaced else { return }
        replaced = nil
        let session = AVAudioSession.sharedInstance()
        guard session.mode == .default else { return }
        do {
            try session.setMode(mode)
            EngineLog.emit("[RemoteIOBurst] session mode back to \(mode.rawValue)", category: .swPlayback)
        } catch {
            EngineLog.emit("[RemoteIOBurst] session mode not restored to \(mode.rawValue): \(error)", category: .swPlayback)
        }
    }
}

/// AE#1302: IEC 61937 bursts written straight to Remote IO, beside the muted audio renderer.
///
/// `AVSampleBufferAudioRenderer` plays through an audio queue in `mediaplaybackd`, and tvOS runs that
/// queue through a time-stretcher even at speed 1. Two channels survive it bit for bit, eight do not: a
/// Samsung HW-Q990F showed TrueHD in MAT frames as "Multichannel PCM", while a player writing the same
/// bytes through Remote IO got Dolby Atmos. Remote IO has no time-stretcher.
///
/// The renderer stays in the session, muted, and keeps being the master clock: video, seek, pause and the
/// end all still run off its synchronizer. This output keeps a copy of every buffer the renderer gets, by
/// its frame on the renderer axis (`BurstRing`), and at each render cycle plays the frames the
/// synchronizer says are due. Both write to the same HDMI device, so both run on one hardware clock and
/// do not drift apart. It only follows the clock after a jump (a seek, a pause), so the burst stream
/// stays contiguous.
final class RemoteIOBurstOutput: @unchecked Sendable {

    let channels: Int
    let sampleRate: Double
    private let bytesPerFrame: Int
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let timebase: CMTimebase
    private let hostTicksPerSecond: Double
    private let latencySeconds: Double
    private var unit: AudioUnit?
    /// Whether this output holds a share of `DefaultModeHold`, given back once at the stop.
    private var holdsDefaultMode = false
    /// Set once before the clock timer starts and never after, so the timer reads it without a lock
    /// (`holdsDefaultMode` is written by `stop()` on another thread).
    private var expectsDefaultMode = false
    #if BitstreamMediaClock
    /// The UID handed to property 2024. Kept for the output's life, since Remote IO gets only the reference.
    private var mediaClockUID: CFString?
    #endif

    // Guarded by `lock`. The render callback holds it for one cycle; a writer for one copy.
    private var ring: BurstRing
    private var anchorHostSeconds = 0.0
    private var anchorMediaSeconds = 0.0
    private var clockRate = 0.0
    private var clockKnown = false
    private var silenced = false
    private var stats = Stats()
    /// nil where the media clock property names the clock, and off tvOS.
    private var clockGuard: BurstClockGuard?
    private var clockGuardReported = false

    /// AE#1302 diagnostics: what the render cycles did, for the line the clock timer writes.
    private struct Stats {
        var cycles = 0
        var idleNoClock = 0
        var idleRate = 0
        var idleSilenced = 0
        var idleNoData = 0
        var idleWrongClock = 0
        var lastDue: Int64?
    }

    /// Called once, off any lock, when Remote IO stops for good under the session (an interruption, a
    /// media services reset, the wrong output clock). The owner then stays silent until the engine rebuilds.
    /// The argument says what took it.
    func setOnLost(_ handler: @escaping @Sendable (BurstOutputFailure.Kind) -> Void) {
        os_unfair_lock_lock(lock)
        onLost = handler
        os_unfair_lock_unlock(lock)
    }
    private var onLost: (@Sendable (BurstOutputFailure.Kind) -> Void)?
    private var observers: [NSObjectProtocol] = []

    // The clock timer's own.
    private var clockTimer: DispatchSourceTimer?
    private var reportedResyncs = 0
    private var ticks = 0
    /// Under `lock`: the session watch reports once, and runs one check at a time.
    private var sessionChangeReported = false
    private var sessionCheckBusy = false
    /// The session getters can wait on the audio server, so the watch asks them here and never on the
    /// clock timer, whose anchor must keep moving.
    private let sessionWatchQueue = DispatchQueue(label: "AetherEngine.RemoteIOBurst.sessionWatch", qos: .utility)

    /// How far the clock may sit from the frame due next before the output follows it. Past a seek or a
    /// pause the gap is the jump itself; while playing it stays near zero, both sides on one clock.
    static let resyncTolerance = 0.04
    /// Seconds kept behind the newest frame written. The demux loop runs up to 8 s ahead of the clock.
    static let bufferSeconds = 10.0

    /// Moves the bursts against the picture, for a lip-sync check on a receiver (AETHER_BITSTREAM_REMOTEIO_OFFSET_MS,
    /// plus plays them later). Subtracted from the output latency: a cycle that reads earlier media plays it later.
    static var extraOffsetSeconds: Double {
        (ProcessInfo.processInfo.environment["AETHER_BITSTREAM_REMOTEIO_OFFSET_MS"].flatMap(Double.init) ?? 0) / 1000
    }

    /// Whether bursts in this format go out here instead of through the renderer: every transport. Stereo
    /// bursts through the renderer made a Sonos Beam play seconds of white noise at the start of a run, after
    /// a pause and after a seek, with AC-3 and DTS alike, and a Samsung HW-Q990F did the same with DD+; through
    /// here both stayed clean (AE#1302). AETHER_BITSTREAM_RENDERER puts stereo back on the renderer for a
    /// comparison; the eight-channel transport always goes here.
    static func takes(channels: Int) -> Bool {
        channels == 8 || !stereoOnRenderer
    }

    static var stereoOnRenderer: Bool {
        ProcessInfo.processInfo.environment["AETHER_BITSTREAM_RENDERER"] != nil
    }

    /// Whether the renderer is left out of the bursts once Remote IO plays them
    /// (`AudioOutput.burstsBypassRendererLocked`). AETHER_BITSTREAM_REMOTEIO_RENDERER_COPY=1 gives it the
    /// muted copy again, for comparing the two on a receiver.
    static var rendererGetsNothing: Bool {
        ProcessInfo.processInfo.environment["AETHER_BITSTREAM_REMOTEIO_RENDERER_COPY"] == nil
    }

    /// AE#1302 diagnostic: the renderer gets zeros instead of the bursts (AETHER_BITSTREAM_REMOTEIO_SILENT_RENDERER),
    /// together with AETHER_BITSTREAM_REMOTEIO_RENDERER_COPY.
    static var rendererGetsSilence: Bool {
        ProcessInfo.processInfo.environment["AETHER_BITSTREAM_REMOTEIO_SILENT_RENDERER"] != nil
    }

    #if BitstreamMediaClock
    /// Remote IO's undocumented media clock device property (not in the public headers through the 27.3
    /// SDK). Takes the UID of an output as a CFString; audiomxd then times the mix by that device's clock
    /// instead of Apple's time-sync clock. mickey2266 saw it set in the tvOS system log of a cold start of
    /// Zappy, then found the value by trying what Remote IO accepts. With it, TrueHD and DTS-HD locked on
    /// the first play on a Samsung HW-Q990F. Only set when the host asked (`LoadOptions.audioBitstreamMediaClock`):
    /// the App Store allows public APIs only, so it is only compiled with the `BitstreamMediaClock` trait.
    static let mediaClockDeviceProperty: AudioUnitPropertyID = 2024
    #endif

    /// AE#1302 comparison switch: AETHER_BITSTREAM_REMOTEIO_KEEP_MODE leaves the session in its movie
    /// playback mode.
    static var switchesToDefaultMode: Bool {
        ProcessInfo.processInfo.environment["AETHER_BITSTREAM_REMOTEIO_KEEP_MODE"] == nil
    }

    /// Builds and starts Remote IO. Slow (an IPC round trip and a ring of several megabytes), so never
    /// under a lock a transport command waits on. `outputLatency` comes from the caller for the same
    /// reason: the session getter can wait on the audio server.
    init?(channels: Int, sampleRate: Double, timebase: CMTimebase, outputLatency: Double,
          namesMediaClock: Bool) {
        self.channels = channels
        self.sampleRate = sampleRate
        self.bytesPerFrame = 2 * channels
        self.timebase = timebase
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        hostTicksPerSecond = 1e9 * Double(info.denom) / Double(info.numer)
        // A second of zeros for whenever nothing is due (a pause, a seek, up to the next preamble). With
        // pause bursts there, a Samsung HW-Q990F clicked on every DD+ seek and a Denon AVR-X1800H once
        // stayed on "PCM ZERO" after a resume; both testers' own players idle on zeros (AE#1302).
        // AETHER_BITSTREAM_IDLE=pause brings the pause bursts back for a receiver test.
        let idleCount = Int(sampleRate)
        let idlePauseBursts = ProcessInfo.processInfo.environment["AETHER_BITSTREAM_IDLE"]?.lowercased() == "pause"
        let pattern = (idlePauseBursts ? SoftwareBitstreamPassthrough.pauseBursts(
            frames: idleCount, channels: channels, gapSourceSamples: idleCount) : nil)
            ?? [UInt8](repeating: 0, count: idleCount * 2 * channels)
        ring = BurstRing(channels: channels, capacityFrames: Int64(Self.bufferSeconds * sampleRate),
                         idlePattern: pattern, toleranceFrames: Int64(Self.resyncTolerance * sampleRate))
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        latencySeconds = outputLatency - Self.extraOffsetSeconds
        #if os(tvOS)
        clockGuard = namesMediaClock ? nil : BurstClockGuard()
        #endif
        if Self.switchesToDefaultMode {
            expectsDefaultMode = DefaultModeHold.acquire()
            holdsDefaultMode = true
        }
        guard start(namesMediaClock: namesMediaClock) else {
            releaseDefaultMode()
            return nil
        }
        startClockTimer()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(center.addObserver(forName: name, object: session, queue: nil) { [weak self] note in
                if name == AVAudioSession.interruptionNotification,
                   let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                   AVAudioSession.InterruptionType(rawValue: raw) != .began { return }
                self?.lost(reason: name.rawValue)
            })
        }
    }

    /// How often the clock timer (every 10 ms) looks at the session: twice a second.
    static let sessionCheckTicks = 50

    /// What moved in the session since Remote IO started, or nil. Bursts only survive at the rate they were
    /// built for, and movie playback's dialogue processor turns them into noise. A host's Now Playing code
    /// that reset the mode and asked for 48 kHz on every play and seek did exactly that (AE#1302).
    private func sessionChange() -> String? {
        let session = AVAudioSession.sharedInstance()
        return BitstreamSessionWatch.change(expectedRate: sampleRate, rate: session.sampleRate,
                                            expectsDefaultMode: expectsDefaultMode,
                                            mode: session.mode.rawValue,
                                            defaultMode: AVAudioSession.Mode.default.rawValue,
                                            routeIsHDMI: BitstreamOutput.routeIsHDMI)
    }

    private func checkSession() {
        let change = sessionChange()
        os_unfair_lock_lock(lock)
        sessionCheckBusy = false
        let report = change != nil && !sessionChangeReported
        if report { sessionChangeReported = true }
        os_unfair_lock_unlock(lock)
        guard report, let change else { return }
        lost(reason: "session changed",
             explanation: "[Passthrough] \(change) while bursts play: something outside the engine changed the "
                + "audio session. A host must leave its category, mode and preferred sample rate alone "
                + "during a bitstream title (AE#1302)")
    }

    private func lost(reason: String, explanation: String? = nil) {
        os_unfair_lock_lock(lock)
        let handler = onLost
        onLost = nil
        os_unfair_lock_unlock(lock)
        guard let handler else { return }
        if let explanation { EngineLog.emit(explanation, category: .swPlayback) }
        EngineLog.emit("[RemoteIOBurst] lost (\(reason)); silent until the engine rebuilds", category: .swPlayback)
        let kind: BurstOutputFailure.Kind = reason == AVAudioSession.interruptionNotification.rawValue ? .interrupted
            : reason == AVAudioSession.mediaServicesWereResetNotification.rawValue ? .servicesReset : .lost
        DispatchQueue.global(qos: .userInitiated).async { handler(kind) }
    }

    deinit {
        stop()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    // MARK: - Writer side

    /// A buffer the renderer got, on the renderer axis.
    func store(_ buffer: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return }
        let frames = CMSampleBufferGetNumSamples(buffer)
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        let length = CMBlockBufferGetDataLength(block)
        guard frames > 0, pts.isNumeric, length >= frames * bytesPerFrame else { return }
        var source = block
        if !CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: length) {
            var contiguous: CMBlockBuffer?
            guard CMBlockBufferCreateContiguous(allocator: nil, sourceBuffer: block, blockAllocator: nil,
                                                customBlockSource: nil, offsetToData: 0, dataLength: length,
                                                flags: 0, blockBufferOut: &contiguous) == noErr,
                  let contiguous else { return }
            source = contiguous
        }
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(source, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil,
                                          dataPointerOut: &pointer) == noErr, let pointer else { return }
        let start = Int64((pts.seconds * sampleRate).rounded())
        // The start of a run goes out as zeros here (`AudioOutput.burstLeadInKey`).
        if AudioOutput.burstSilenceForcedZeros != false,
           CMGetAttachment(buffer, key: AudioOutput.burstLeadInKey, attachmentModeOut: nil) != nil {
            let zeros = [UInt8](repeating: 0, count: frames * bytesPerFrame)
            os_unfair_lock_lock(lock)
            zeros.withUnsafeBytes { ring.write($0.baseAddress!, at: start, frames: Int64(frames)) }
            os_unfair_lock_unlock(lock)
            return
        }
        os_unfair_lock_lock(lock)
        ring.write(UnsafeRawPointer(pointer), at: start, frames: Int64(frames))
        os_unfair_lock_unlock(lock)
    }

    /// Drops everything stored: a seek. The next render cycle reads the clock afresh.
    func flush() {
        os_unfair_lock_lock(lock)
        ring.clear()
        os_unfair_lock_unlock(lock)
    }

    /// Plays idle frames instead of what is due: a mute, or a speed other than 1 until the rebuild.
    func setSilenced(_ value: Bool) {
        os_unfair_lock_lock(lock)
        silenced = value
        os_unfair_lock_unlock(lock)
    }

    // MARK: - Clock

    /// The synchronizer's mapping to host time, read off the render thread every 10 ms. The render cycle
    /// extends it to its own host time.
    private func startClockTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.readClock() }
        timer.resume()
        clockTimer = timer
    }

    private func readClock() {
        var rate = 0.0
        var media = CMTime.invalid
        var host = CMTime.invalid
        let status = CMSyncGetRelativeRateAndAnchorTime(timebase, relativeTo: CMClockGetHostTimeClock(),
                                                        relativeRateOut: &rate, anchorTimeOut: &media,
                                                        relativeToAnchorTimeOut: &host)
        os_unfair_lock_lock(lock)
        if status == noErr, media.isNumeric, host.isNumeric {
            anchorMediaSeconds = media.seconds
            anchorHostSeconds = host.seconds
            clockRate = rate
            clockKnown = true
        }
        let snapshot = snapshotLocked()
        let wrongClock = clockGuard?.state == .failed && !clockGuardReported
        if wrongClock { clockGuardReported = true }
        let hadOpened = clockGuard?.opened ?? false
        os_unfair_lock_unlock(lock)
        if wrongClock {
            lost(reason: "wrong output clock",
                 explanation: "[Passthrough] the output "
                    + (hadOpened ? "left the HDMI clock while bursts played" : "never ran on the HDMI clock")
                    + ": silent instead of noise (AE#1302)")
        }
        ticks += 1
        if ticks % Self.sessionCheckTicks == 0 {
            os_unfair_lock_lock(lock)
            let check = !sessionChangeReported && !sessionCheckBusy
            if check { sessionCheckBusy = true }
            os_unfair_lock_unlock(lock)
            if check { sessionWatchQueue.async { [weak self] in self?.checkSession() } }
        }
        // Every second for the first 15, every 30 after, and on every resync.
        let due = ticks % 100 == 0 && (ticks <= 1500 || ticks % 3000 == 0)
        if due || snapshot.resyncs != reportedResyncs {
            reportedResyncs = snapshot.resyncs
            EngineLog.emit("[RemoteIOBurst] " + statsLine(snapshot), category: .swPlayback)
        }
    }

    /// The counters, copied under `lock`; the line is built after it, off the lock the render thread takes.
    private struct Snapshot {
        var stats: Stats
        var played: Int64, missing: Int64, aligned: Int64
        var resyncs: Int
        var range: (from: Int64, to: Int64)?
        var clockRate: Double
    }

    private func snapshotLocked() -> Snapshot {
        Snapshot(stats: stats, played: ring.framesFromRing, missing: ring.framesMissing, aligned: ring.framesAligned,
                 resyncs: ring.resyncs, range: ring.hasData ? (ring.validFrom, ring.validTo) : nil, clockRate: clockRate)
    }

    /// Frames as seconds on the renderer axis, so they compare with the clock lines.
    private func statsLine(_ s: Snapshot) -> String {
        func seconds(_ frame: Int64) -> String { String(format: "%.3f", Double(frame) / sampleRate) }
        let ringRange = s.range.map { "[\(seconds($0.from)), \(seconds($0.to)))" } ?? "empty"
        return "cycles=\(s.stats.cycles) played=\(s.played) missing=\(s.missing) aligned=\(s.aligned) "
            + "resyncs=\(s.resyncs) | idle cycles: noClock=\(s.stats.idleNoClock) rate=\(s.stats.idleRate) "
            + "silenced=\(s.stats.idleSilenced) noData=\(s.stats.idleNoData) wrongClock=\(s.stats.idleWrongClock) | "
            + "due=\(s.stats.lastDue.map(seconds) ?? "-") ring=\(ringRange) clockRate=\(String(format: "%.4f", s.clockRate))"
    }

    // MARK: - Render

    private func render(frames: Int, hostTime: UInt64, rateScalar: Double?, into buffer: UnsafeMutableRawPointer) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        // The relative rate carries the audio device's drift against host time, so 1 is never exact.
        stats.cycles += 1
        if clockGuard?.cycle(rateScalar: rateScalar, seconds: Double(frames) / sampleRate) == false {
            stats.idleWrongClock += 1
            ring.writeIdle(frames: frames, into: buffer)
            ring.forgetPosition()
            return
        }
        guard clockKnown, abs(clockRate - 1) < 0.01, !silenced, ring.hasData else {
            if !clockKnown { stats.idleNoClock += 1 }
            else if abs(clockRate - 1) >= 0.01 { stats.idleRate += 1 }
            else if silenced { stats.idleSilenced += 1 }
            else { stats.idleNoData += 1 }
            ring.writeIdle(frames: frames, into: buffer)
            ring.forgetPosition()
            return
        }
        let hostSeconds = Double(hostTime) / hostTicksPerSecond + latencySeconds
        let media = anchorMediaSeconds + (hostSeconds - anchorHostSeconds) * clockRate
        let due = Int64((media * sampleRate).rounded())
        stats.lastDue = due
        ring.read(due: due, frames: frames, into: buffer)
    }

    // MARK: - Remote IO

    private func start(namesMediaClock: Bool) -> Bool {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_RemoteIO,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { return false }
        var made: AudioUnit?
        guard AudioComponentInstanceNew(component, &made) == noErr, let unit = made else { return false }
        // Int16 interleaved and no channel layout: nothing for CoreAudio to reorder or convert.
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(bytesPerFrame), mFramesPerPacket: 1, mBytesPerFrame: UInt32(bytesPerFrame),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
        var callback = AURenderCallbackStruct(inputProc: { refCon, _, timeStamp, _, frames, ioData in
            let output = Unmanaged<RemoteIOBurstOutput>.fromOpaque(refCon).takeUnretainedValue()
            guard let ioData, let data = UnsafeMutableAudioBufferListPointer(ioData).first?.mData else { return noErr }
            let stamp = timeStamp.pointee
            output.render(frames: Int(frames), hostTime: stamp.mHostTime,
                          rateScalar: stamp.mFlags.contains(.rateScalarValid) ? stamp.mRateScalar : nil, into: data)
            return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, size)
        if status == noErr {
            status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                          &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        }
        if status == noErr { status = AudioUnitInitialize(unit) }
        var hardware = AudioStreamBasicDescription()
        var hardwareSize = size
        AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &hardware, &hardwareSize)
        if status == noErr { status = AudioOutputUnitStart(unit) }
        #if BitstreamMediaClock
        if status == noErr, namesMediaClock {
            // Start, stop about 60 ms in, name the clock, start again. Zappy's cold start shows this order in the
            // tvOS system log. A Denon AVR-X1700H took DTS-HD at 192 kHz that way and played white noise with the clock
            // set on the running unit (AE#1302, JordanDelorme). Runs on a background queue, never the main one.
            usleep(60_000)
            AudioOutputUnitStop(unit)
            if !setMediaClock(unit) {
                // Then nothing got it the HDMI clock, so it plays only if that runs anyway.
                #if os(tvOS)
                os_unfair_lock_lock(lock)
                clockGuard = BurstClockGuard()
                os_unfair_lock_unlock(lock)
                #endif
            }
            status = AudioOutputUnitStart(unit)
        }
        #endif
        // The hardware side is the proof: any other channel count or rate means CoreAudio converts, and a
        // converted burst is noise at the receiver.
        let matches = Int(hardware.mChannelsPerFrame) == channels && hardware.mSampleRate == sampleRate
        EngineLog.emit("[RemoteIOBurst] AE#1302 \(status == noErr ? "started" : "FAILED (\(status))"): "
                       + "\(channels) ch \(Int(sampleRate)) Hz Int16 in, hardware \(hardware.mChannelsPerFrame) ch "
                       + "\(Int(hardware.mSampleRate)) Hz\(matches ? "" : " (MISMATCH, no bursts)"), "
                       + "latency \(String(format: "%.0f", latencySeconds * 1000)) ms", category: .swPlayback)
        guard status == noErr, matches else {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            return false
        }
        self.unit = unit
        return true
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        os_unfair_lock_lock(lock)
        onLost = nil
        os_unfair_lock_unlock(lock)
        clockTimer?.cancel()
        clockTimer = nil
        guard let unit else { return }
        self.unit = nil
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        releaseDefaultMode()
        os_unfair_lock_lock(lock)
        let snapshot = snapshotLocked()
        os_unfair_lock_unlock(lock)
        EngineLog.emit("[RemoteIOBurst] stopped, " + statsLine(snapshot), category: .swPlayback)
    }

    // MARK: - Session mode and media clock

    private func releaseDefaultMode() {
        guard holdsDefaultMode else { return }
        holdsDefaultMode = false
        DefaultModeHold.release()
    }

    #if BitstreamMediaClock
    /// Names the HDMI output as Remote IO's media clock device (property 2024). Undocumented, so a refusal
    /// is logged and returned: the bursts then stay silent unless the HDMI clock runs (`BurstClockGuard`).
    private func setMediaClock(_ unit: AudioUnit) -> Bool {
        guard let uid = AVAudioSession.sharedInstance().currentRoute.outputs.first?.uid else {
            EngineLog.emit("[RemoteIOBurst] media clock not set: no output in the route", category: .swPlayback)
            return false
        }
        // The property value is the CFStringRef itself, 8 bytes. `mediaClockUID` holds the reference.
        let value = uid as CFString
        mediaClockUID = value
        var reference = Unmanaged.passUnretained(value).toOpaque()
        let status = AudioUnitSetProperty(unit, Self.mediaClockDeviceProperty, kAudioUnitScope_Input, 0,
                                          &reference, UInt32(MemoryLayout<UnsafeMutableRawPointer>.size))
        EngineLog.emit("[RemoteIOBurst] media clock device "
                       + (status == noErr ? "set to the route's output" : "refused (\(status)), staying on the time-sync clock"),
                       category: .swPlayback)
        return status == noErr
    }
    #endif
}

#endif
