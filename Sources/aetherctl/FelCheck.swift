#if DolbyVisionFelCurves && DualLayerDolbyVision
import Foundation
@_spi(Diagnostics) import AetherEngine

/// `aetherctl felcheck [--every N] [--step N] [--json FILE] <url>`: measures the curve fold frame by frame
/// against the composed FEL picture, next to the base layer alone and the stream's mapping without the fold.
func runFelCheck(url: URL, every: Int, step: Int, jsonPath: String?) -> Int32 {
    do {
        let r = try AetherEngine.felCheck(url: url, every: every, pixelStep: step) { n in
            if n % 100 == 0 { FileHandle.standardError.write("measured \(n) frames\n".data(using: .utf8)!) }
        }
        if let jsonPath {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(r.frames).write(to: URL(fileURLWithPath: jsonPath))
        }
        print(FelCheckReport(frames: r.frames).text)
        print("fold: scenes fitted \(r.fold.scenesFitted), without residual \(r.fold.scenesWithoutResidual), "
              + "failed \(r.fold.scenesFailed), refits at keyframes \(r.fold.keyframeRefits), recovered \(r.fold.scenesRecovered); "
              + "\(String(format: "%.1f", r.seconds)) s in all")
        return r.frames.isEmpty ? 1 : 0
    } catch {
        print("felcheck failed: \(error)")
        return 1
    }
}

/// The summary `felcheck` prints: per-frame and per-scene distributions, and how often the fold loses.
struct FelCheckReport {
    let frames: [FelCheckFrame]

    static func quantile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted()
        let position = q * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down)), upper = Int(position.rounded(.up))
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - Double(lower))
    }

    var text: String {
        guard !frames.isEmpty else { return "no frame measured" }
        let ways: [(String, (FelCheckFrame) -> FelCheckError)] = [
            ("base layer (HDR10)", \.base), ("mapping, no fold", \.mapping), ("mapping + fold", \.fold)]
        let scenes = Dictionary(grouping: frames, by: \.scene).values.map { $0 }
        func row(_ label: String, _ values: [Double]) -> String {
            let cells = [0.5, 0.95, 0.99, 1.0].map { String(format: "%6.2f", Self.quantile(values, $0)) }
            return label.padding(toLength: 20, withPad: " ", startingAt: 0) + cells.joined(separator: " ")
        }
        var lines = ["\(frames.count) frames, \(scenes.count) scenes, Delta E ITP against the composed FEL picture",
                     "", "per frame, mean over the picture between letterbox bars",
                     String(repeating: " ", count: 20) + "median    p95    p99    max"]
        for (label, pick) in ways { lines.append(row(label, frames.map { pick($0).activeMean })) }
        lines += ["", "per frame, mean over the whole picture"]
        for (label, pick) in ways { lines.append(row(label, frames.map { pick($0).mean })) }
        lines += ["", "per frame, 99th percentile pixel between letterbox bars"]
        for (label, pick) in ways { lines.append(row(label, frames.map { pick($0).activeP99 })) }
        lines += ["", "per scene, mean of its frames (letterbox excluded)"]
        for (label, pick) in ways {
            lines.append(row(label, scenes.map { s in s.reduce(0) { $0 + pick($1).activeMean } / Double(s.count) }))
        }
        let showsBase = frames.filter(\.foldShowsBase).count
        if showsBase > 0 {
            lines += ["", "\(showsBase) frames show the base layer under the fold (its conversion refused the RPU); counted as such"]
        }
        func share(_ count: Int, of total: Int) -> String { String(format: "%5.1f %%", 100 * Double(count) / Double(total)) }
        lines += ["", "fold worse than the mapping without it (letterbox excluded)"]
        for margin in [0.0, 0.5, 1.0] {
            let f = frames.filter { $0.fold.activeMean > $0.mapping.activeMean + margin }.count
            let s = scenes.filter { s in
                s.reduce(0) { $0 + $1.fold.activeMean } > s.reduce(0) { $0 + $1.mapping.activeMean } + margin * Double(s.count)
            }.count
            lines.append(String(format: "  by more than %.1f: ", margin) + "frames \(share(f, of: frames.count)), "
                         + "scenes \(share(s, of: scenes.count))")
        }
        if let worst = frames.max(by: { $0.fold.activeMean - $0.mapping.activeMean < $1.fold.activeMean - $1.mapping.activeMean }),
           worst.fold.activeMean > worst.mapping.activeMean {
            lines.append(String(format: "  largest loss: %.2f at %.3f s (fold %.2f, mapping %.2f)",
                                worst.fold.activeMean - worst.mapping.activeMean, worst.seconds,
                                worst.fold.activeMean, worst.mapping.activeMean))
        } else {
            lines.append("  the fold is not worse on any frame")
        }
        return lines.joined(separator: "\n")
    }
}
#endif
