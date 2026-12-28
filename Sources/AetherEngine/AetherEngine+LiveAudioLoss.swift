import Foundation

extension AetherEngine {
    /// The native track moved to another stream without a pick, or back to the chosen one.
    func noteLiveAudioStreamChanged(to stream: Int, chosen: Int, tracks: [TrackInfo]) {
        if !audioTracks.contains(where: { $0.id == stream }) { audioTracks += tracks.filter { $0.id == stream } }
        liveAudioStandInFor = stream == chosen ? nil : chosen
        if activeAudioTrackIndex != stream { activeAudioTrackIndex = stream }
    }
}
