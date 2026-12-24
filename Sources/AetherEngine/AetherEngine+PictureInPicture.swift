import Combine
import Foundation

/// AE#1334: the native picture stays in an open Picture in Picture window until the software session
/// that follows has one of its own.
extension AetherEngine {
    /// Whether the outgoing native host lives on for the open window. The caller drops it otherwise.
    func keepForPictureInPicture(_ host: NativeAVPlayerHost) -> Bool {
        #if os(tvOS)
        // No software picture ever reaches a window here (FB9751461), so there is nothing to wait for.
        return false
        #else
        // A host already kept is the one in the window; this one never got there.
        guard pictureInPictureActive, pictureInPictureOutgoingHost == nil,
              host.avPlayer.currentItem != nil else { return false }
        // Muted, not paused: a paused window in the background lets iOS suspend the app mid-load.
        host.avPlayer.isMuted = true
        pictureInPictureOutgoingHost = host
        // Two main turns after the picture, so a host that swaps its own content source has done so.
        pictureInPictureOutgoingRelease = $hasFirstFrameReadyForDisplay
            .dropFirst().filter { $0 }
            .receive(on: DispatchQueue.main).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.releasePictureInPictureOutgoingHost() }
        EngineLog.emit("[AetherEngine] AE#1334 the PiP window keeps the native picture until the software session has one",
                       category: .engine)
        return true
        #endif
    }

    func releasePictureInPictureOutgoingHost() {
        pictureInPictureOutgoingRelease = nil
        guard let host = pictureInPictureOutgoingHost else { return }
        pictureInPictureOutgoingHost = nil
        host.tearDown()
    }
}
