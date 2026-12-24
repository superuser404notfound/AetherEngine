import Combine
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// AE#1334: the native picture stays in an open Picture in Picture window until the session that follows
/// has one of its own.
extension AetherEngine {
    /// An open window shows the native host's item. True also after a load that failed or was superseded
    /// before it mounted anything, where the backend already reads `.none`.
    var pictureInPictureHoldsNativeItem: Bool {
        pictureInPictureActive && nativeHost?.avPlayer.currentItem != nil
    }

    /// Whether the app is in the background right now. Not `isBackgrounded`: that starts false, also in an
    /// engine made in the background.
    var appIsInBackground: Bool {
        #if canImport(UIKit) && !os(watchOS)
        return isBackgrounded || UIApplication.shared.applicationState == .background
        #else
        return isBackgrounded
        #endif
    }

    /// Whether the outgoing native host lives on for the open window. The caller drops it otherwise.
    func keepForPictureInPicture(_ host: NativeAVPlayerHost) -> Bool {
        // A host already kept is the one in the window; this one never got there.
        guard pictureInPictureActive, pictureInPictureOutgoingHost == nil,
              host.avPlayer.currentItem != nil else { return false }
        let hasSession = pictureInPictureSession != nil
        #if os(tvOS)
        // No software picture ever reaches a window here (FB9751461), so only a session has a use for it.
        guard hasSession else { return false }
        #endif
        host.prepareForItemHandover()
        // Muted, not paused: a paused window in the background lets iOS suspend the app mid-load.
        host.avPlayer.isMuted = true
        pictureInPictureOutgoingHost = host
        let firstFrame = $hasFirstFrameReadyForDisplay.dropFirst().filter { $0 }.map { _ in () }
        // A native successor reports no first frame inside a window.
        let nativeReady = $isSessionReady.dropFirst()
            .filter { [weak self] in $0 && self?.nativeHost != nil }.map { _ in () }
        // A session may keep the old picture up after a failure, a host with its own controller gets the
        // window closed as before.
        let failed = $state.dropFirst().filter { if case .error = $0 { return !hasSession } else { return false } }
            .map { _ in () }
        // Two main turns later, so a host that swaps its own content source has done so.
        pictureInPictureOutgoingRelease = Publishers.Merge3(firstFrame, nativeReady, failed)
            .receive(on: DispatchQueue.main).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.releasePictureInPictureOutgoingHost() }
        EngineLog.emit("[AetherEngine] AE#1334 the PiP window keeps the native picture until the next session has one",
                       category: .engine)
        return true
    }

    func releasePictureInPictureOutgoingHost() {
        pictureInPictureOutgoingRelease = nil
        guard let host = pictureInPictureOutgoingHost else { return }
        pictureInPictureOutgoingHost = nil
        host.tearDown()
    }
}
