import AVFoundation
import Combine
import Foundation

/// Opt-in small frames of the running picture, for ambient light (AE#1383). See docs/api.md, "The video frame tap".
extension AetherEngine {

    /// Small sRGB pictures of what is on screen, while it plays, on the native and the software path.
    ///
    /// Each frame arrives when it is shown. The stream keeps only the newest one, so a slow consumer
    /// loses frames and never slows playback down. While the tap cannot or must not read the picture it
    /// stays installed and `videoFrameTapState` says why. Nothing runs without a tap.
    ///
    /// One tap per engine, bound to its session like `installAudioTap`: `load()`, `stop()`, a
    /// session-preserving reload and a second install finish the stream. With no video session it
    /// finishes at once.
    ///
    /// - Parameters:
    ///   - maxFPS: 1 to 60. A slower source delivers its own rate.
    ///   - maxWidth: 1 to 512 pixels. The height follows the display aspect.
    public func installVideoFrameTap(maxFPS: Int = 20, maxWidth: Int = 64) -> AsyncStream<VideoTapFrame> {
        removeVideoFrameTap()
        let (stream, continuation) = AsyncStream.makeStream(of: VideoTapFrame.self, bufferingPolicy: .bufferingNewest(1))
        guard nativeHost != nil || softwareHost != nil else {
            continuation.finish()
            return stream
        }
        let controller = VideoFrameTapController(engine: self, maxFPS: maxFPS, maxWidth: maxWidth,
                                                 continuation: continuation)
        videoFrameTapController = controller
        continuation.onTermination = { [weak self, weak controller] _ in
            Task { @MainActor in
                guard let self, let controller, self.videoFrameTapController === controller else { return }
                self.removeVideoFrameTap()
            }
        }
        controller.start()
        EngineLog.emit("[VideoFrameTap] installed (backend=\(playbackBackend.rawValue) fps=\(controller.worker.maxFPS) "
                       + "width=\(controller.worker.maxWidth) state=\(videoFrameTapState))", category: .engine)
        return stream
    }

    /// Remove the tap and finish its stream. Safe to call when none is installed.
    public func removeVideoFrameTap() {
        guard let controller = videoFrameTapController else { return }
        videoFrameTapController = nil
        controller.stop()
        videoFrameTapState = .off
        EngineLog.emit("[VideoFrameTap] removed", category: .engine)
    }

    /// Why the tap must not read the picture right now, nil when it may. `isNative` picks the Dolby Vision
    /// rule: an output on a native item switches its processing off, a software frame only lacks a colour of
    /// its own on the profiles that need reshaping.
    nonisolated static func videoFrameTapSuspension(
        isNative: Bool, videoFormat: VideoFormat?, dolbyVisionProfile: Int?, backgrounded: Bool,
        pictureInPicture: Bool, externalPlayback: Bool, playing: Bool
    ) -> VideoFrameTapSuspension? {
        if let videoFormat {
            let unreadable = isNative ? videoFormat == .dolbyVision
                : heldPictureNeedsReshaping(videoFormat: videoFormat, dolbyVisionProfile: dolbyVisionProfile)
            if unreadable { return .dolbyVision }
        }
        if backgrounded { return .background }
        if pictureInPicture { return .pictureInPicture }
        if externalPlayback { return .externalPlayback }
        if videoFormat == nil { return .formatPending }
        return playing ? nil : .notPlaying
    }

    /// The loaded stream's format, nil on remote HLS until AVPlayer has parsed it: that route has no probe,
    /// and its default reads SDR for a Dolby Vision title.
    fileprivate var videoFrameTapFormat: VideoFormat? {
        guard let host = nativeHost else { return sourceVideoFormat }
        if sourceVideoFormat == .dolbyVision || host.detectedVideoFormat == .dolbyVision
            || host.itemCarriesDolbyVisionRecord { return .dolbyVision }
        return nativeVideoSession == nil ? host.detectedVideoFormat : sourceVideoFormat
    }

    fileprivate var videoFrameTapSuspensionNow: VideoFrameTapSuspension? {
        Self.videoFrameTapSuspension(
            isNative: nativeHost != nil, videoFormat: videoFrameTapFormat, dolbyVisionProfile: sourceDVProfile,
            backgrounded: isBackgrounded, pictureInPicture: pictureInPictureActive,
            externalPlayback: Self.externalPlaybackActive(nativeHost), playing: state == .playing && !isBuffering)
    }

    /// What turns item time into `sourceTime`, the way the clock sinks of the two native routes do it:
    /// remote HLS takes its measured offset off, a sequential origin publishes item time as it is, and
    /// the loopback adds the shift of the seam the frame lies behind. That one is looked up per frame,
    /// since it changes at the seam and not at a poll.
    nonisolated static func videoFrameTapItemToSource(
        isRemote: Bool, remoteOffset: Double, displayAxisIsItemAxis: Bool,
        axis: AtomicPresentationAxisMap, fallbackShift: Double
    ) -> @Sendable (Double) -> Double {
        if isRemote { return { $0 - remoteOffset } }
        if displayAxisIsItemAxis { return { $0 } }
        return { $0 + (axis.get().shiftSeconds(atItemSeconds: $0) ?? fallbackShift) }
    }

    fileprivate var videoFrameTapItemToSourceNow: @Sendable (Double) -> Double {
        Self.videoFrameTapItemToSource(
            isRemote: nativeVideoSession == nil, remoteOffset: remoteHLSItemOffset,
            displayAxisIsItemAxis: displayAxisIsItemAxis, axis: presentationAxisMirror,
            fallbackShift: playlistShiftSeconds)
    }
}

/// Follows the session for one video frame tap: decides whether it may read, and keeps the native output
/// on the current item only as long as it may.
@MainActor
final class VideoFrameTapController {

    /// External playback, a replaced item and the playback rate have no one signal to follow, so they are read.
    static let pollInterval: Duration = .milliseconds(250)

    let worker: VideoFrameTapWorker
    private weak var engine: AetherEngine?
    private let continuation: AsyncStream<VideoTapFrame>.Continuation
    private var poll: Task<Void, Never>?
    private var sinks: Set<AnyCancellable> = []
    private var attached: (output: AVPlayerItemVideoOutput, item: AVPlayerItem)?
    private weak var tappedHost: SoftwarePlaybackHost?

    init(engine: AetherEngine, maxFPS: Int, maxWidth: Int, continuation: AsyncStream<VideoTapFrame>.Continuation) {
        self.engine = engine
        self.continuation = continuation
        worker = VideoFrameTapWorker(maxFPS: maxFPS, maxWidth: maxWidth) { continuation.yield($0) }
    }

    func start() {
        // The publishers fire before the property is written, so the read has to wait a turn.
        if let engine {
            engine.$state.map { _ in }.merge(with: engine.$isBuffering.map { _ in })
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
                .store(in: &sinks)
        }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self, !Task.isCancelled else { return }
                self.refresh()
            }
        }
        refresh()
    }

    func refresh() {
        guard poll != nil, let engine else { return }
        let suspension = engine.videoFrameTapSuspensionNow
        // A pause keeps the output: a new one needs about 300 ms before it vends.
        let mayRead = suspension == nil || suspension == .notPlaying
        if let host = engine.softwareHost {
            detachOutput()
            worker.setPlaybackRate(Double(min(engine.desiredRate ?? 1, engine.maxSupportedRate)))
            if mayRead, tappedHost !== host {
                tappedHost?.setVideoFrameTap(nil)
                host.setVideoFrameTap(worker)
                tappedHost = host
            } else if !mayRead {
                detachSoftware()
            }
        } else {
            detachSoftware()
            if mayRead, let item = engine.nativeHost?.avPlayer.currentItem {
                attachOutput(to: item)
                worker.setItemToSource(engine.videoFrameTapItemToSourceNow)
            } else {
                detachOutput()
            }
        }
        worker.setRunning(suspension == nil)
        let state: VideoFrameTapState = suspension.map { .suspended($0) } ?? .active
        if engine.videoFrameTapState != state { engine.videoFrameTapState = state }
    }

    func stop() {
        poll?.cancel()
        poll = nil
        sinks.removeAll()
        detachOutput()
        detachSoftware()
        worker.stop()
        continuation.finish()
    }

    private func attachOutput(to item: AVPlayerItem) {
        if attached?.item === item { return }
        detachOutput()
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()
        ])
        item.add(output)
        attached = (output, item)
        worker.setOutput(output)
    }

    private func detachOutput() {
        guard let attached else { return }
        worker.setOutput(nil)
        attached.item.remove(attached.output)
        self.attached = nil
    }

    private func detachSoftware() {
        guard let tappedHost else { return }
        tappedHost.setVideoFrameTap(nil)
        self.tappedHost = nil
        worker.discardWaiting()
    }
}
