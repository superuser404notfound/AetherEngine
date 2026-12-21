import Foundation
#if !targetEnvironment(simulator)
import Metal
#endif

/// One Anime4K network as the line-art stage runs it (AE#1039, AE#1317): its Metal source and the pass
/// graph, generated from the GLSL by `Scripts/generate-line-art-shader.py` (`LineArtNetwork+*.swift`).
///
/// Every pass reads textures by their mpv names and writes one. `MAIN` is the network's input; a restore
/// network's last pass writes `MAIN`, which is its output, the restored picture. An upscale network ends
/// in a depth-to-space step that reads `residuals` (one texture for S and M, which adds the same value to
/// R, G and B, three for L, one per channel) and writes the 2x picture.
struct LineArtNetwork: Sendable {
    struct Pass: Sendable {
        let kernel: String
        let inputs: [String]
        let output: String
    }

    let name: String
    /// Per source pixel, summed over the convolutions. It tracks the measured cost: on an A15, 1080p to
    /// 2160p, Upscale M (2060) took 20.6 ms and Restore S + Upscale S (1872) 19.1 ms.
    let multiplyAdds: Int
    let passes: [Pass]
    let residuals: [String]
    let depthToSpaceKernel: String?
    let source: String

    var isUpscale: Bool { depthToSpaceKernel != nil }

    /// The textures the passes write, other than `MAIN`, in the order they are first written.
    var featureNames: [String] {
        var names: [String] = []
        for pass in passes where pass.output != "MAIN" && !names.contains(pass.output) {
            names.append(pass.output)
        }
        return names
    }

    static let all: [LineArtNetwork] = [
        .upscaleS, .upscaleM, .upscaleL, .upscaleDenoiseS, .upscaleDenoiseM, .upscaleDenoiseL,
        .restoreS, .restoreM, .restoreL, .restoreSoftS, .restoreSoftM, .restoreSoftL,
    ]
}

extension LineArtSettings {
    /// The restore network that runs before the upscale, nil for `.denoise` and `.upscaleOnly`.
    var restoreNetwork: LineArtNetwork? {
        switch (mode, size) {
        case (.restore, .small): return .restoreS
        case (.restore, .medium): return .restoreM
        case (.restore, .large): return .restoreL
        case (.restoreSoft, .small): return .restoreSoftS
        case (.restoreSoft, .medium): return .restoreSoftM
        case (.restoreSoft, .large): return .restoreSoftL
        case (.denoise, _), (.upscaleOnly, _): return nil
        }
    }

    var upscaleNetwork: LineArtNetwork {
        switch (mode, size) {
        case (.denoise, .small): return .upscaleDenoiseS
        case (.denoise, .medium): return .upscaleDenoiseM
        case (.denoise, .large): return .upscaleDenoiseL
        case (_, .small): return .upscaleS
        case (_, .medium): return .upscaleM
        case (_, .large): return .upscaleL
        }
    }

    /// Anime4K's modes clamp the result to the input's local highlights (Clamp_Highlights); the bare
    /// upscale does not.
    var clampsHighlights: Bool { mode != .upscaleOnly }

    /// What one source pixel costs: the networks' multiply-adds. The cost memory compares rungs by it.
    var multiplyAdds: Int { (restoreNetwork?.multiplyAdds ?? 0) + upscaleNetwork.multiplyAdds }

    /// The next rung down when this one overruns: a size smaller in the same mode, so the look stays;
    /// at the small size the bare upscale, for a mode with a restore pass. nil at the bottom, where the
    /// stage leaves line art (`UpscaleRouteDecision.lineArtFallback`). `.denoise` small costs what the bare
    /// upscale does, so it has nothing below it.
    var cheaper: LineArtSettings? {
        switch size {
        case .large: return LineArtSettings(mode: mode, size: .medium)
        case .medium: return LineArtSettings(mode: mode, size: .small)
        case .small:
            return restoreNetwork != nil ? LineArtSettings(mode: .upscaleOnly, size: .small) : nil
        }
    }

    /// This rung and every one below it, in the order an overrun walks them.
    var ladder: [LineArtSettings] {
        var rungs = [self]
        while let next = rungs.last?.cheaper { rungs.append(next) }
        return rungs
    }

    var logName: String {
        let sizeName = switch size { case .small: "S"; case .medium: "M"; case .large: "L" }
        let modeName = switch mode {
        case .restore: "restore"
        case .restoreSoft: "restore soft"
        case .denoise: "denoise"
        case .upscaleOnly: "upscale only"
        }
        return "\(modeName) \(sizeName)"
    }
}

#if !targetEnvironment(simulator)
/// One network's pipelines, compiled on first use per device and kept for the process. A stage asks only
/// for the networks its rung runs, so the large networks' source (about 70 KB each) is never compiled for
/// a session that does not run them. `warm` compiles a ladder ahead, off the decoder's thread, so a drop to
/// the next rung needs no compile there.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class LineArtKernels: @unchecked Sendable {
    let network: LineArtNetwork
    let passes: [MTLComputePipelineState]
    let depthToSpace: MTLComputePipelineState?

    private init(network: LineArtNetwork, device: MTLDevice) throws {
        self.network = network
        let library = try device.makeLibrary(source: network.source, options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw FrameChain.Failure("kernel \(name) missing") }
            return try device.makeComputePipelineState(function: function)
        }
        passes = try network.passes.map { try pipeline($0.kernel) }
        depthToSpace = try network.depthToSpaceKernel.map(pipeline)
    }

    private static let caches: [String: MetalPipelineCache<LineArtKernels>] =
        Dictionary(uniqueKeysWithValues: LineArtNetwork.all.map { ($0.name, MetalPipelineCache<LineArtKernels>()) })

    static func shared(_ network: LineArtNetwork, device: MTLDevice) throws -> LineArtKernels {
        guard let cache = caches[network.name] else { throw FrameChain.Failure("unknown line-art network \(network.name)") }
        return try cache.resolve(device: device) { try LineArtKernels(network: network, device: device) }
    }

    /// Compiles every network of `settings`' ladder that is not compiled yet. Errors are left for the
    /// stage that needs the network to report.
    static func warm(_ settings: LineArtSettings, device: MTLDevice) {
        for rung in settings.ladder {
            if let restore = rung.restoreNetwork { _ = try? shared(restore, device: device) }
            _ = try? shared(rung.upscaleNetwork, device: device)
        }
    }
}
#endif
