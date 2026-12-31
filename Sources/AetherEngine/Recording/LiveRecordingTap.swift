import Foundation
import AetherLibavcodec
import AetherLibavutil

/// The recording tap both live routes share (AE#560, AE#1257).
///
/// The route's read loop hands every source packet to `tap`. The tap feeds the lookback ring when
/// the session asked for one, then the running recording, if any. The packet keeps the sequence
/// number the ring gave it, and a recording that replays the ring drops every packet whose number
/// it already replayed. `install` pins the ring and installs the recording under the tap's lock. So
/// every packet reaches the file exactly once, either from the ring or live.
final class LiveRecordingTap: @unchecked Sendable {

    /// `from` is older than anything the ring can replay from. `earliestSourceSeconds` is where it
    /// could start instead, nil when there is no ring or nothing in it.
    struct LookbackMiss: Error, Equatable {
        let earliestSourceSeconds: Double?
    }

    #if DEBUG
    /// Test-only: runs on the read loop between the ring append and the hand-off to the sink.
    nonisolated(unsafe) var afterAppendForTesting: (() -> Void)?
    #endif

    private let lock = NSLock()
    private var sink: LiveRecordingSink?
    private var ring: RecordingLookbackRing?

    var lookbackRing: RecordingLookbackRing? { lock.withLock { ring } }
    var isRecording: Bool { lock.withLock { sink != nil } }

    /// Starts keeping `seconds` of source packets. Called once the route knows its streams, before
    /// its read loop runs. A ring that cannot be created leaves the lookback off and says so.
    func enableLookback(seconds: Double, videoStreamIndex: Int32?, timeBases: [Int32: AVRational]) {
        guard seconds > 0 else { return }
        // A replacement ring numbers on from the old one, so a replay that spans the swap sees the
        // break as a gap rather than resuming at a reused number.
        let firstSeq = lock.withLock { ring?.nextSequence ?? 0 }
        do {
            let made = try RecordingLookbackRing(directory: Self.makeDirectory(), lookbackSeconds: seconds,
                                                 videoStreamIndex: videoStreamIndex, timeBases: timeBases,
                                                 firstSeq: firstSeq)
            let old = lock.withLock { () -> RecordingLookbackRing? in
                let old = ring
                ring = made
                return old
            }
            old?.close()
        } catch {
            EngineLog.emit("[Recording] lookback off, no ring directory: \(error)", category: .session)
        }
    }

    /// `enableLookback` from the descriptors a route reports for its recording.
    func enableLookback(seconds: Double, descriptors: [RecordingStreamDescriptor]) {
        var timeBases: [Int32: AVRational] = [:]
        for d in descriptors { timeBases[d.sourceStreamIndex] = AVRational(num: d.timeBaseNum, den: d.timeBaseDen) }
        enableLookback(seconds: seconds,
                       videoStreamIndex: descriptors.first(where: \.isVideo)?.sourceStreamIndex,
                       timeBases: timeBases)
    }

    /// Read loop. Never blocks on the disk.
    func tap(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        let bytes = UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))
        let index = packet.pointee.stream_index
        let pts = packet.pointee.pts, dts = packet.pointee.dts, duration = packet.pointee.duration
        let key = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
        lock.lock()
        let seq = ring?.append(packetBytes: bytes, sourceStreamIndex: index, pts: pts, dts: dts,
                               duration: duration, isKeyframe: key)
        let current = sink
        lock.unlock()
        #if DEBUG
        afterAppendForTesting?()
        #endif
        current?.accept(packetBytes: bytes, sourceStreamIndex: index, pts: pts, dts: dts,
                        duration: duration, isKeyframe: key, ringSeq: seq)
    }

    func setSink(_ new: LiveRecordingSink?) {
        lock.withLock { sink = new }
    }

    /// Installs the writer `makeWriter` builds. With `from`, the writer first replays the ring from
    /// the start point at or before it. A `from` at or past the newest packet replays nothing and
    /// starts at the next keyframe like a plain recording. Throws `LookbackMiss` when the ring cannot
    /// reach `from` (the half-made file is removed), or whatever `makeWriter` throws.
    ///
    /// The writer, and with it the file, is built before the lock is taken, so the read loop never
    /// waits for a file open. Only the pin and the install share the lock.
    @discardableResult
    func install(_ makeWriter: () throws -> LiveRecordingWriter,
                 replayFromSourceSeconds from: Double?) throws -> LiveRecordingWriter {
        let writer = try makeWriter()
        lock.lock()
        do {
            if let from {
                guard let ring else { throw LookbackMiss(earliestSourceSeconds: nil) }
                guard let newest = ring.newestSourceSeconds else { throw LookbackMiss(earliestSourceSeconds: nil) }
                if from < newest {
                    guard let cursor = ring.pin(fromSourceSeconds: from) else {
                        throw LookbackMiss(earliestSourceSeconds: ring.earliestStartSourceSeconds)
                    }
                    writer.attachReplay(RecordingReplay(cursor: cursor, chase: { [weak self] after, caughtUp in
                        guard let self else { caughtUp(); return nil }
                        self.lock.lock()
                        defer { self.lock.unlock() }
                        if let next = self.ring?.pin(afterSeq: after) { return next }
                        caughtUp()
                        return nil
                    }))
                }
            }
            sink = writer
            lock.unlock()
            return writer
        } catch {
            lock.unlock()
            writer.discard()
            throw error
        }
    }

    /// Ends the lookback and deletes its files.
    func close() {
        let old = lock.withLock { () -> RecordingLookbackRing? in
            let old = ring
            ring = nil
            sink = nil
            return old
        }
        old?.close()
    }

    // MARK: - Directory

    private static let cleanup = NSLock()
    nonisolated(unsafe) private static var cleanedStale = false

    static var directoryRoot: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("AetherRecordingLookback", isDirectory: true)
    }

    /// A fresh directory per ring, named `<pid>-<uuid>`. The first ring of a process sweeps, off the
    /// calling thread, what crashed processes left behind.
    static func makeDirectory() -> URL {
        let root = directoryRoot
        let sweep = cleanup.withLock { () -> Bool in
            defer { cleanedStale = true }
            return !cleanedStale
        }
        if sweep {
            DispatchQueue.global(qos: .utility).async { removeStaleDirectories(in: root) }
        }
        return root.appendingPathComponent("\(getpid())-\(UUID().uuidString)", isDirectory: true)
    }

    /// Removes the ring directories whose process is gone. A process that still runs (another
    /// engine on the same temp directory) keeps its own.
    static func removeStaleDirectories(in root: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names {
            let pidText = name.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
            if let pid = pid_t(pidText), pid > 0, kill(pid, 0) == 0 || errno == EPERM { continue }
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }
}
