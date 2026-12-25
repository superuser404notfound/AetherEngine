import Foundation

/// One small picture from `AetherEngine.installVideoFrameTap` (AE#1383).
public struct VideoTapFrame: Sendable, Equatable {
    /// At most the `maxWidth` of the install, never wider than the source.
    public let width: Int
    /// Follows the display aspect, so a source with non-square pixels comes out in its real shape.
    public let height: Int
    /// `width * height * 4` bytes, rows top to bottom without padding, R G B X in sRGB. The fourth byte
    /// is always 255. HDR is tone-mapped. Host-drawn subtitles and controls are not in it.
    public let rgba: Data
    /// Seconds on the source axis, the one `AetherEngine.sourceTime` reads.
    public let presentationTime: Double

    public init(width: Int, height: Int, rgba: Data, presentationTime: Double) {
        self.width = width
        self.height = height
        self.rgba = rgba
        self.presentationTime = presentationTime
    }
}

/// What the video frame tap is doing (`AetherEngine.videoFrameTapState`).
public enum VideoFrameTapState: Sendable, Equatable {
    /// No tap installed, or its stream has ended.
    case off
    /// Frames are read while the picture moves.
    case active
    /// The tap stays installed and delivers nothing until the reason is gone.
    case suspended(VideoFrameTapSuspension)
}

/// Why an installed video frame tap delivers nothing right now.
public enum VideoFrameTapSuspension: Sendable, Equatable {
    /// Not playing: paused, seeking, buffering or ended.
    case notPlaying
    case background
    case pictureInPicture
    /// AirPlay video or another external screen shows the picture.
    case externalPlayback
    /// Native Dolby Vision, for the whole title: reading its frames would switch the layer's Dolby Vision
    /// processing off. On the software path only the profiles whose base layer has no colour of its own
    /// (Profile 5, 20, AV1 Profile 10).
    case dolbyVision
    /// The stream's dynamic range is not known yet, so it could still turn out to be Dolby Vision.
    case formatPending
}
