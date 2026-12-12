import Foundation
import AetherLibavcodec
import AetherLibavutil

/// The recording tap both live routes share (AE#560, AE#1257).
///
/// The route's read loop hands every source packet to `tap`. The tap feeds the lookback ring when
/// the session asked for one, then the running recording, if any. Both happen under one lock, and
/// `install` pins the ring and installs the new recording under the same lock, so every packet is
/// either in the cursor the recording replays or goes to the recording live, never both and never
/// neither.
final class LiveRecordingTap: @unchecked Sendable {

    /// `from` is older than anything the ring can replay from. `earliestSourceSeconds` is where it
    /// could start instead, nil when there is no ring or nothing in it.
    struct LookbackMiss: Error, Equatable {
        let earliestSourceSeconds: Double?
    }

    private let lock = NSLock()
    private var sink: LiveRecordingSink?
    private var ring: RecordingLookbackRing?

    var lookbackRing: RecordingLookbackRing? { lock.withLock { ring } }

    /// Starts keeping `seconds` of source packets. Called once the route knows its streams, before
    /// its read loop runs. A ring that cannot be created leaves the lookback off and says so.
    func enableLookback(seconds: Double, videoStreamIndex: Int32?, timeBases: [Int32: AVRational]) {
        guard seconds > 0 else { return }
        do {
            let made = try RecordingLookbackRing(directory: Self.makeDirectory(), lookbackSeconds: seconds,
                                                 videoStreamIndex: videoStreamIndex, timeBases: timeBases)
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
        ring?.append(packetBytes: bytes, sourceStreamIndex: index, pts: pts, dts: dts,
                     duration: duration, isKeyframe: key)
        let current = sink
        lock.unlock()
        current?.accept(packetBytes: bytes, sourceStreamIndex: index, pts: pts, dts: dts,
                        duration: duration, isKeyframe: key)
    }

    func setSink(_ new: LiveRecordingSink?) {
        lock.withLock { sink = new }
    }

    /// Installs the sink `makeSink` builds. With `from`, the sink first gets a cursor over the ring
    /// from the start point at or before it; a `from` at or past the newest packet gets no cursor
    /// and starts at the next keyframe like a plain recording. Throws `LookbackMiss` when the ring
    /// cannot reach `from`, or whatever `makeSink` throws.
    ///
    /// The sink is built under the tap's lock: that is what makes the pin and the install one
    /// step. It costs the read loop the time it takes to open the file.
    @discardableResult
    func install(_ makeSink: (RecordingReplay?) throws -> LiveRecordingSink,
                 replayFromSourceSeconds from: Double?) throws -> LiveRecordingSink {
        lock.lock()
        defer { lock.unlock() }
        var cursor: RecordingLookbackCursor?
        if let from {
            guard let ring else { throw LookbackMiss(earliestSourceSeconds: nil) }
            if let newest = ring.newestSourceSeconds, from < newest {
                guard let pinned = ring.pin(fromSourceSeconds: from) else {
                    throw LookbackMiss(earliestSourceSeconds: ring.earliestStartSourceSeconds)
                }
                cursor = pinned
            }
        }
        let replay = cursor.map { pinned in
            RecordingReplay(cursor: pinned, chase: { [weak self] after, caughtUp in
                guard let self else { caughtUp(); return nil }
                self.lock.lock()
                defer { self.lock.unlock() }
                if let next = self.ring?.pin(afterSeq: after) { return next }
                caughtUp()
                return nil
            })
        }
        do {
            let made = try makeSink(replay)
            sink = made
            return made
        } catch {
            cursor?.release()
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

    /// A fresh directory per ring under `AetherRecordingLookback`. The first ring of a process
    /// removes what a crashed run left there.
    static func makeDirectory() -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("AetherRecordingLookback", isDirectory: true)
        cleanup.withLock {
            if !cleanedStale {
                cleanedStale = true
                try? FileManager.default.removeItem(at: root)
            }
        }
        return root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }
}
