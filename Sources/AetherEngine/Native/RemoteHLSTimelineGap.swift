import Foundation

/// Puts a remote HLS stream that starts mid-item on the item's timeline (`LoadOptions.timelineOrigin`).
///
/// AVPlayer counts an HLS item from the first entry of its media playlist and ignores the segments'
/// own timestamps for that (measured on macOS 27: a stream stamped from 30 s still plays from 0). So the
/// only way to make its clock, its duration and AVKit's Now Playing read item time is a playlist that
/// starts at item zero: `#EXT-X-GAP` entries covering `0..<origin`, which AVPlayer never fetches, then
/// the real segments. A seek into the gap completes and leaves AVPlayer at rate 0, so the engine keeps
/// seeks out of it (`AetherEngine.timelineGapSeek`).
enum RemoteHLSTimelineGap {

    /// The gap entries' URIs, relative so behind the relay they name the local server, which has no
    /// such route and answers 404 if a player ever asks.
    static let uriPrefix = "aether-timeline-gap/"

    /// Used when a media playlist names no target duration, which a valid one always does.
    private static let fallbackTargetSeconds = 10

    /// Tags that describe the whole playlist. The gap goes after these, so a segment-scoped tag in
    /// front of the first real segment (a key, a date) stays with that segment.
    private static let headerTags = [
        "#EXTM3U", "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE",
        "#EXT-X-DISCONTINUITY-SEQUENCE", "#EXT-X-PLAYLIST-TYPE", "#EXT-X-START",
        "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-SERVER-CONTROL", "#EXT-X-PART-INF", "#EXT-X-DEFINE",
        "#EXT-X-ALLOW-CACHE", "#EXT-X-MAP",
    ]

    /// `playlist` with the gap in front of its first segment and a forward `EXT-X-START` moved by
    /// `origin`. A master playlist, or an origin that is not above zero, comes back unchanged. The
    /// prefix depends only on `origin` and the target duration, so every refresh of a growing EVENT
    /// playlist gets the same one and keeps its numbering.
    static func prefixed(_ playlist: String, origin: Double) -> String {
        guard origin.isFinite, origin > 0 else { return playlist }
        let lines = playlist.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        // A media playlist names a target duration. One that lists no segment yet (a remux whose first
        // segment is still being written) gets the same prefix, so no refresh disagrees with another.
        guard !lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }),
              lines.contains(where: { $0.hasPrefix("#EXT-X-TARGETDURATION:") })
        else { return playlist }
        let firstSegment = lines.firstIndex(where: { $0.hasPrefix("#EXTINF") }) ?? lines.count

        var insertAt = 0
        for index in 0..<firstSegment where isHeader(lines[index]) {
            insertAt = index + 1
        }

        var output = lines.map(shiftedStart(origin: origin))
        output.insert(contentsOf: gapEntries(origin: origin, targetSeconds: targetSeconds(in: lines)),
                      at: insertAt)
        return withGapVersion(output).joined(separator: "\n")
    }

    /// `EXT-X-GAP` is protocol version 8. A lower declared version is raised, a missing one written
    /// after `#EXTM3U`, a higher one kept.
    private static func withGapVersion(_ lines: [String]) -> [String] {
        let tag = "#EXT-X-VERSION:"
        var lines = lines
        if let index = lines.firstIndex(where: { $0.hasPrefix(tag) }) {
            let declared = Int(lines[index].dropFirst(tag.count).trimmingCharacters(in: .whitespaces)) ?? 0
            if declared < gapVersion { lines[index] = tag + "\(gapVersion)" }
        } else {
            lines.insert(tag + "\(gapVersion)", at: lines.first == "#EXTM3U" ? 1 : 0)
        }
        return lines
    }

    private static let gapVersion = 8

    private static func isHeader(_ line: String) -> Bool {
        headerTags.contains { line == $0 || line.hasPrefix($0 + ":") }
    }

    private static func targetSeconds(in lines: [String]) -> Int {
        let tag = "#EXT-X-TARGETDURATION:"
        guard let line = lines.first(where: { $0.hasPrefix(tag) }),
              let value = Double(line.dropFirst(tag.count).trimmingCharacters(in: .whitespaces)),
              value >= 1
        else { return fallbackTargetSeconds }
        // The spec writes an integer; a fractional one is floored so no gap entry is longer than it.
        // Capped at a day, `Int` traps on a number it cannot hold.
        return Int(min(value, 86_400).rounded(.down))
    }

    /// Whole targets, then the remainder, counted in milliseconds so the entries add up to exactly
    /// the origin. No entry is longer than the target duration, which the spec requires.
    private static func gapEntries(origin: Double, targetSeconds: Int) -> [String] {
        let total = Int((origin * 1000).rounded())
        let target = targetSeconds * 1000
        var durations = Array(repeating: target, count: total / target)
        if total % target > 0 { durations.append(total % target) }
        return durations.enumerated().flatMap { index, milliseconds in
            ["#EXT-X-GAP", "#EXTINF:\(seconds(milliseconds)),", "\(uriPrefix)\(index)"]
        }
    }

    /// A start counted from the front (`TIME-OFFSET >= 0`) named a point in the stream, which now sits
    /// `origin` further in. One counted from the end (negative) still names the same point.
    private static func shiftedStart(origin: Double) -> (String) -> String {
        { line in
            let key = "TIME-OFFSET="
            guard line.hasPrefix("#EXT-X-START:"), let range = line.range(of: key) else { return line }
            let valueEnd = line[range.upperBound...].firstIndex(of: ",") ?? line.endIndex
            guard let offset = Double(line[range.upperBound..<valueEnd]), offset >= 0,
                  offset <= 1e9 else { return line }
            let shifted = Int(((offset + origin) * 1000).rounded())
            return line.replacingCharacters(in: range.upperBound..<valueEnd, with: seconds(shifted))
        }
    }

    private static func seconds(_ milliseconds: Int) -> String {
        String(format: "%d.%03d", milliseconds / 1000, milliseconds % 1000)
    }
}
