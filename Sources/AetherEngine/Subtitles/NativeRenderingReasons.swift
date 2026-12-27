/// The displays that need AVKit to draw the subtitles, because the host's overlay does not reach them.
struct NativeRenderingReasons: OptionSet, Sendable {
    let rawValue: Int
    /// `setNativeSubtitleRendering(true)`.
    static let host = NativeRenderingReasons(rawValue: 1)
    /// A wireless AirPlay receiver (AE#955).
    static let airPlay = NativeRenderingReasons(rawValue: 2)
    /// The open window of a `PictureInPictureSession` (AE#1485).
    static let pictureInPicture = NativeRenderingReasons(rawValue: 4)
}
