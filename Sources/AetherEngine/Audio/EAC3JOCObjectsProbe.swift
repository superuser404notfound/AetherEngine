import Foundation
import AudioToolbox

/// Some E-AC-3 JOC (Dolby Atmos) tracks decode to digital silence in Apple's object decoder while
/// their 5.1 core is fine. AVPlayer picks that decoder from the `dec3` box: with its JOC extension it
/// opens the `ec+3` form and plays the silence, without it the plain `ec-3` form and plays the core.
///
/// Measured on a Discord report (Dune: Part Two, 768 kbit/s DD+ JOC, macOS 27 and iOS 27.3). The
/// engine's own HLS output played silent in AVPlayer and in Safari, an `ec+3` AudioConverter returned
/// exact zeros on every channel in every output layout, and the `ec-3` decode of the same frames peaked
/// at -18 dBFS. Another JOC title through the same path played. The same segments behind an init whose
/// `dec3` lost its two extension bytes played with sound, from the start and after a discontinuity.
///
/// So the stream-copy session decodes its first frames both ways here, and when the core is audible
/// while the objects are exact zeros, the init goes out without the JOC extension. The track then
/// plays as 5.1 without Atmos, which beats silence. A healthy track decides on its first audible
/// object sample and keeps its `dec3` untouched.
final class EAC3JOCObjectsProbe: @unchecked Sendable {

    /// Stereo can miss centre dialogue, and 5.1 still drops some objects.
    /// At 7.1, every audible section of Dolby's JOC signal kept its objects.
    /// Both tvOS 26.6.1 and macOS 27.0.1 folded the heights into 7.1.
    static let decodedChannelCount = 8

    /// The probe's decision, also the form the session's init is served in.
    enum Decision: Equatable, Sendable {
        case pending
        /// The objects produced sound: the init keeps its JOC extension.
        case objectsAudible
        /// The core was audible and the objects stayed exact zeros: the init loses its JOC extension.
        case objectsSilent
        /// No answer inside the probe's budget (silent programme, no `ec+3` decoder, decode errors).
        /// The init keeps its JOC extension, which is what every session did before.
        case undecided(String)
    }

    /// The counting rule, apart from any decoder so it can be tested on numbers.
    struct Verdict: Equatable {
        /// A core frame whose peak reaches this counts as audible (-60 dBFS).
        static let audibleFloor: Float = 0.001
        /// Audible core frames needed before silent objects count: about 1.5 s.
        static let requiredAudibleFrames = 48
        /// Frames looked at in all before giving up: 20 s.
        static let frameBudget = 625

        private(set) var decision: Decision = .pending
        private(set) var framesSeen = 0
        private(set) var audibleCoreFrames = 0

        mutating func note(corePeak: Float, objectsPeak: Float) {
            guard decision == .pending else { return }
            framesSeen += 1
            if objectsPeak != 0 {
                decision = .objectsAudible
                return
            }
            if corePeak >= Self.audibleFloor { audibleCoreFrames += 1 }
            if audibleCoreFrames >= Self.requiredAudibleFrames {
                decision = .objectsSilent
            } else if framesSeen >= Self.frameBudget {
                decision = .undecided("core audible in \(audibleCoreFrames) of \(framesSeen) frames")
            }
        }

        mutating func giveUp(_ reason: String) {
            guard decision == .pending else { return }
            decision = .undecided(reason)
        }
    }

    /// How long a request for the init waits for the decision. Only a track that has not decided by
    /// then pays it; the session then starts with the JOC extension as before.
    static let initWaitSeconds: Double = 1.5
    /// The wait once a probe in this process had frames and still could not open the `ec+3` decoder.
    /// Short rather than zero: a slow decoder registration must not switch the check off for good.
    static let initWaitSecondsWithoutDecoder: Double = 0.3
    /// Decode errors skipped before the probe gives up. A damaged frame without the corrupt flag
    /// must not end the check.
    static let decodeErrorBudget = 8

    /// Set when a probe had frames to decode and its `ec+3` decoder never opened by the time the init
    /// went out; cleared by any probe that opens one.
    private static let decoderMissingLock = NSLock()
    nonisolated(unsafe) private static var _decoderMissing = false
    static var decoderMissing: Bool {
        get { decoderMissingLock.withLock { _decoderMissing } }
        set { decoderMissingLock.withLock { _decoderMissing = newValue } }
    }

    private let queue = DispatchQueue(label: "aether.joc-objects-probe", qos: .userInitiated)
    private let condition = NSCondition()
    // Guarded by `condition`.
    private var verdict = Verdict()
    private var servedForm: Decision?
    private var loggedLateVerdict = false
    // Queue-confined.
    private var backlog: [[UInt8]] = []
    private var decoders: Decoders?
    private var openFailures = 0
    private var lastOpenError: OSStatus = noErr
    private var decodeErrors = 0

    init() {
        // macOS has the `ec+3` form only once the process registered the Atmos decoder. The session's
        // own AVPlayer registers it too, but only once it exists, which can be after the first frames.
        // `ensurePrimed` releases its player after the registration window and runs once per process.
        Task { @MainActor in await AtmosDecoderPrimer.shared.ensurePrimed() }
    }

    var decision: Decision { condition.withLock { verdict.decision } }

    /// Called once, on the serving thread, when the init goes out without the JOC extension.
    var onServesCoreOnly: (@Sendable () -> Void)?

    /// Whether the init went out without the JOC extension, so the track plays as its core.
    var servesCoreOnly: Bool { condition.withLock { servedForm == .objectsSilent } }

    /// Pump thread: a stream-copied frame was muxed. Copies nothing more than the producer already did.
    func feed(_ frame: [UInt8]) {
        guard isPending else { return }
        queue.async { [self] in
            guard isPending else { release(); return }
            if backlog.count < Verdict.frameBudget { backlog.append(frame) }
            drain()
        }
    }

    /// The init as it should be served. Waits for the decision once, then latches the form, so every
    /// later request (a refetch, a versioned init) agrees with the first.
    func servedInit(_ data: Data) -> Data {
        let form = resolveServedForm()
        guard form == .objectsSilent else { return data }
        guard let stripped = EAC3SampleEntry.removingJOCExtension(from: data) else {
            EngineLog.emit("[JOCProbe] WARNING: no dec3 JOC extension found to remove in the init (\(data.count) B)",
                           category: .session)
            return data
        }
        return stripped
    }

    private var isPending: Bool { condition.withLock { verdict.decision == .pending } }

    /// The decision once there is one, or `.pending` after `timeout`. Serves nothing and latches nothing.
    func awaitDecision(timeout: Double) -> Decision {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while verdict.decision == .pending, Date() < deadline {
            condition.unlock()
            // Frames that arrived before the decoder existed sit in the backlog; nudge the queue so
            // they decode while we wait.
            queue.async { [self] in drain() }
            condition.lock()
            _ = condition.wait(until: min(deadline, Date().addingTimeInterval(0.1)))
        }
        return verdict.decision
    }

    /// Tests: decode whatever waits in the backlog, without blocking.
    func nudgeForTesting() { queue.async { [self] in drain() } }

    /// Tests: one frame's peaks, without a decoder.
    func noteForTesting(corePeak: Float, objectsPeak: Float) {
        finish { $0.note(corePeak: corePeak, objectsPeak: objectsPeak) }
    }

    private func resolveServedForm() -> Decision {
        if let served = condition.withLock({ servedForm }) { return served }
        let wait = Self.decoderMissing ? Self.initWaitSecondsWithoutDecoder : Self.initWaitSeconds
        let decided = awaitDecision(timeout: wait)
        condition.lock()
        if let servedForm { condition.unlock(); return servedForm }
        let form: Decision = decided == .pending ? .undecided("still pending") : decided
        servedForm = form
        let seen = verdict.framesSeen
        let audible = verdict.audibleCoreFrames
        condition.unlock()
        if decided == .pending {
            queue.async { [self] in
                // Frames came and the decoder still would not open: stop trying for this session,
                // and keep later sessions from paying the full wait for it.
                guard decoders == nil else { return }
                if openFailures > 0 {
                    Self.decoderMissing = true
                    EngineLog.emit("[JOCProbe] the ec+3 decoder did not open (\(openFailures) tries, last status "
                                   + "\(lastOpenError)); later sessions in this process wait "
                                   + "\(Self.initWaitSecondsWithoutDecoder) s for it", category: .session)
                }
                finish { $0.giveUp("no ec+3 decoder by the time the init went out") }
                release()
            }
        }
        if form == .objectsSilent { onServesCoreOnly?() }
        switch form {
        case .objectsSilent:
            EngineLog.emit("[JOCProbe] E-AC-3 JOC objects decode to digital silence while the core is audible "
                           + "(\(audible) of \(seen) frames); serving the init without the JOC extension, "
                           + "the track plays as its 5.1 core without Atmos", category: .session)
        case .objectsAudible:
            EngineLog.emit("[JOCProbe] E-AC-3 JOC objects audible after \(seen) frames; init keeps its JOC extension",
                           category: .session)
        case .undecided(let why):
            EngineLog.emit("[JOCProbe] no decision before the init was served (\(why), \(seen) frames probed); "
                           + "init keeps its JOC extension", category: .session)
        case .pending:
            break
        }
        return form
    }

    /// Queue-confined. Drops the decoders and the backlog once nothing more will be decoded.
    private func release() {
        decoders = nil
        backlog.removeAll()
    }

    /// Queue-confined.
    private func drain() {
        guard isPending else { release(); return }
        guard !backlog.isEmpty else { return }
        if decoders == nil {
            do {
                decoders = try Decoders()
                Self.decoderMissing = false
            } catch let error as Decoders.OpenError {
                openFailures += 1
                lastOpenError = error.status
                return
            } catch {
                return
            }
        }
        guard let decoders else { return }
        let frames = backlog
        backlog.removeAll()
        for frame in frames {
            guard let peaks = decoders.decode(frame) else {
                decodeErrors += 1
                if decodeErrors >= Self.decodeErrorBudget {
                    finish { $0.giveUp("\(decodeErrors) frames failed to decode") }
                    break
                }
                continue
            }
            var done = false
            finish { v in
                v.note(corePeak: peaks.core, objectsPeak: peaks.objects)
                done = v.decision != .pending
            }
            if done { break }
        }
        if !isPending { release() }
    }

    private func finish(_ update: (inout Verdict) -> Void) {
        condition.lock()
        update(&verdict)
        let decided = verdict.decision
        let late = servedForm != nil && servedForm != .objectsSilent && decided == .objectsSilent && !loggedLateVerdict
        if late { loggedLateVerdict = true }
        condition.broadcast()
        condition.unlock()
        if late {
            EngineLog.emit("[JOCProbe] WARNING: the JOC objects decode silent, but the init already went out with "
                           + "the JOC extension; this session may stay silent", category: .session)
        }
    }

    /// Tests: core and object peaks across frames, or nil if the decoders cannot open.
    static func peaksForTesting(_ frames: [[UInt8]]) -> (core: Float, objects: Float)? {
        guard let decoders = try? Decoders() else { return nil }
        return frames.compactMap(decoders.decode).reduce((core: 0, objects: 0)) {
            (max($0.core, $1.core), max($0.objects, $1.objects))
        }
    }

    /// The two system decoders, both to interleaved 7.1 float. The object form needs no cookie
    /// (measured: same output with and without the `dec3` bytes).
    private final class Decoders {
        struct OpenError: Error { let status: OSStatus }

        static let objectFormatID = AudioFormatID(0x6563_2B33)  // 'ec+3'
        private static let needMoreInput: OSStatus = 0x6E6D_6F72  // 'nmor'

        private let core: AudioConverterRef
        private let objects: AudioConverterRef
        private var output = [Float](repeating: 0, count: 4096 * decodedChannelCount)
        private let pending = Pending()

        init() throws {
            core = try Self.make(formatID: kAudioFormatEnhancedAC3, channels: 6)
            do {
                objects = try Self.make(formatID: Self.objectFormatID, channels: 16)
            } catch {
                AudioConverterDispose(core)
                throw error
            }
        }

        deinit {
            AudioConverterDispose(core)
            AudioConverterDispose(objects)
        }

        func decode(_ frame: [UInt8]) -> (core: Float, objects: Float)? {
            guard let c = peak(core, frame), let o = peak(objects, frame) else { return nil }
            return (c, o)
        }

        private static func make(formatID: AudioFormatID, channels: UInt32) throws -> AudioConverterRef {
            var input = AudioStreamBasicDescription(
                mSampleRate: 48_000, mFormatID: formatID, mFormatFlags: 0, mBytesPerPacket: 0,
                mFramesPerPacket: 1536, mBytesPerFrame: 0, mChannelsPerFrame: channels,
                mBitsPerChannel: 0, mReserved: 0)
            var out = AudioStreamBasicDescription(
                mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(4 * decodedChannelCount), mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(4 * decodedChannelCount), mChannelsPerFrame: UInt32(decodedChannelCount),
                mBitsPerChannel: 32, mReserved: 0)
            var made: AudioConverterRef?
            let status = AudioConverterNew(&input, &out, &made)
            guard status == noErr, let made else { throw OpenError(status: status) }
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_7_1_C
            let layoutStatus = AudioConverterSetProperty(made, kAudioConverterOutputChannelLayout,
                                                         UInt32(MemoryLayout<AudioChannelLayout>.size), &layout)
            guard layoutStatus == noErr else {
                AudioConverterDispose(made)
                throw OpenError(status: layoutStatus)
            }
            return made
        }

        private final class Pending {
            var bytes: UnsafeMutableRawPointer?
            var count = 0
            var consumed = true
            let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
            init() { description.initialize(to: AudioStreamPacketDescription()) }
            deinit { description.deallocate() }
        }

        private static let supplyInput: AudioConverterComplexInputDataProc = { _, ioPackets, ioData, outDescription, userData in
            let pending = Unmanaged<Pending>.fromOpaque(userData!).takeUnretainedValue()
            guard !pending.consumed, let bytes = pending.bytes else {
                ioPackets.pointee = 0
                return needMoreInput
            }
            pending.consumed = true
            ioData.pointee.mNumberBuffers = 1
            ioData.pointee.mBuffers.mData = bytes
            ioData.pointee.mBuffers.mDataByteSize = UInt32(pending.count)
            ioData.pointee.mBuffers.mNumberChannels = 0
            pending.description.pointee = AudioStreamPacketDescription(
                mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(pending.count))
            outDescription?.pointee = pending.description
            ioPackets.pointee = 1
            return noErr
        }

        private func peak(_ converter: AudioConverterRef, _ frame: [UInt8]) -> Float? {
            var peak: Float = 0
            var failed = false
            frame.withUnsafeBytes { raw in
                pending.bytes = UnsafeMutableRawPointer(mutating: raw.baseAddress)
                pending.count = raw.count
                pending.consumed = false
                defer { pending.bytes = nil }
                while true {
                    var frames = UInt32(output.count / decodedChannelCount)
                    let status: OSStatus = output.withUnsafeMutableBytes { out in
                        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                            mNumberChannels: UInt32(decodedChannelCount), mDataByteSize: UInt32(out.count),
                            mData: out.baseAddress))
                        return AudioConverterFillComplexBuffer(
                            converter, Self.supplyInput, Unmanaged.passUnretained(pending).toOpaque(),
                            &frames, &list, nil)
                    }
                    for i in 0..<Int(frames) * decodedChannelCount { peak = max(peak, abs(output[i])) }
                    if status == Self.needMoreInput || (status == noErr && frames == 0) { break }
                    if status != noErr { failed = true; break }
                    if pending.consumed && frames < UInt32(output.count / decodedChannelCount) { break }
                }
            }
            return failed ? nil : peak
        }
    }
}

/// Byte surgery on the `dec3` box of an init segment.
enum EAC3SampleEntry {
    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]

    /// The init with `flag_ec3_extension_type_a` and `complexity_index_type_a` dropped from `dec3`,
    /// every enclosing box shortened to match. Nil when there is no `dec3` with that extension, or
    /// when the file carries media (an `mdat`), whose chunk offsets the shift would break.
    static func removingJOCExtension(from data: Data) -> Data? {
        var bytes = [UInt8](data)
        guard !topLevelTypes(bytes).contains("mdat") else { return nil }
        guard let hit = findDEC3(bytes, from: 0, to: bytes.count, path: []) else { return nil }
        let (dec3Offset, dec3Size, ancestors) = hit
        guard let keep = bytesBeforeExtension(Array(bytes[(dec3Offset + 8)..<(dec3Offset + dec3Size)])) else {
            return nil
        }
        let cut = dec3Size - 8 - keep
        guard cut > 0 else { return nil }
        bytes.removeSubrange((dec3Offset + 8 + keep)..<(dec3Offset + dec3Size))
        for offset in ancestors + [dec3Offset] {
            let size = readU32(bytes, offset) - UInt32(cut)
            writeU32(&bytes, offset, size)
        }
        return Data(bytes)
    }

    /// Length of the `dec3` payload up to the extension: 2 bytes of data rate and substream count,
    /// then per independent substream 3 bytes, plus 1 when it has dependent substreams. Nil when the
    /// payload is shorter than that or carries no extension byte after it.
    static func bytesBeforeExtension(_ payload: [UInt8]) -> Int? {
        guard payload.count >= 2 else { return nil }
        let independent = Int(payload[1] & 0x07) + 1
        var offset = 2
        for _ in 0..<independent {
            guard payload.count >= offset + 3 else { return nil }
            let dependents = (payload[offset + 2] >> 1) & 0x0F
            offset += 3
            if dependents > 0 { offset += 1 }
        }
        guard payload.count > offset, payload[offset] & 0x01 == 1 else { return nil }
        return offset
    }

    private static func topLevelTypes(_ b: [UInt8]) -> [String] {
        var types: [String] = []
        var offset = 0
        while offset + 8 <= b.count {
            let size = Int(readU32(b, offset))
            types.append(type(b, offset))
            guard size >= 8 else { break }
            offset += size
        }
        return types
    }

    private static func findDEC3(_ b: [UInt8], from start: Int, to end: Int,
                                 path: [Int]) -> (Int, Int, [Int])? {
        var offset = start
        while offset + 8 <= end {
            let size = Int(readU32(b, offset))
            guard size >= 8, offset + size <= end else { return nil }
            let kind = type(b, offset)
            if kind == "dec3" { return (offset, size, path) }
            let childStart: Int? = containers.contains(kind) ? offset + 8
                : kind == "stsd" ? offset + 16
                : kind == "ec-3" ? offset + 36
                : nil
            if let childStart, childStart <= offset + size,
               let hit = findDEC3(b, from: childStart, to: offset + size, path: path + [offset]) {
                return hit
            }
            offset += size
        }
        return nil
    }

    private static func type(_ b: [UInt8], _ offset: Int) -> String {
        String(decoding: b[(offset + 4)..<(offset + 8)], as: UTF8.self)
    }

    private static func readU32(_ b: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(b[offset]) << 24 | UInt32(b[offset + 1]) << 16 | UInt32(b[offset + 2]) << 8 | UInt32(b[offset + 3])
    }

    private static func writeU32(_ b: inout [UInt8], _ offset: Int, _ value: UInt32) {
        b[offset] = UInt8(value >> 24); b[offset + 1] = UInt8((value >> 16) & 0xFF)
        b[offset + 2] = UInt8((value >> 8) & 0xFF); b[offset + 3] = UInt8(value & 0xFF)
    }
}
