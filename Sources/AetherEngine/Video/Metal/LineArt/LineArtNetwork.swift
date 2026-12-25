import Foundation
#if !targetEnvironment(simulator)
import Metal
#endif

/// One Anime4K network as the line-art stage runs it (AE#1039, AE#1317): its Metal source and the kernel
/// graph, generated from the GLSL by `Scripts/generate-line-art-shader.py` (`LineArtNetwork+*.swift`).
///
/// Each mpv hook pass is one inline function. The kernels run them with fewer textures between them:
/// passes that read the same textures share one kernel with one output each (the L networks' pairs), and
/// an upscale network's residual passes run inside its output kernels, so the residuals are never stored.
/// Most 3x3 passes of the S and M networks write a small block of samples per thread (`Pass.block`), which
/// shares the reads between neighbours. Every pass keeps its own half-precision arithmetic, so the picture is
/// the same bit for bit as one kernel per pass and one sample per thread.
///
/// Kernels read and write textures by their mpv names; `MAIN` is the network's input. A restore network's
/// last kernel writes `MAIN`, its output, the restored picture. An upscale network's residual passes run
/// inside its two output kernels (`FrameChainShaderSource.lineArtOutput`), which read `outputInputs`.
struct LineArtNetwork: Sendable {
    struct Pass: Sendable {
        let kernel: String
        let inputs: [String]
        let outputs: [String]
        /// The samples one thread writes. The grid is the picture divided by this, rounded up.
        var block: (width: Int, height: Int) = (1, 1)

        func grid(width: Int, height: Int) -> (Int, Int) {
            ((width + block.width - 1) / block.width, (height + block.height - 1) / block.height)
        }
    }

    let name: String
    /// Per source pixel, summed over the convolutions. It tracks the measured cost: on an A15, 1080p to
    /// 2160p, Upscale M (2060) took 20.6 ms and Restore S + Upscale S (1872) 19.1 ms.
    let multiplyAdds: Int
    let passes: [Pass]
    /// True for an upscale network: it ends in the depth-to-space step the output kernels run.
    let isUpscale: Bool
    /// The textures the output kernels read, from slot 4 on; empty for a restore network.
    let outputInputs: [String]
    let source: String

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
/// the next rung needs no compile there. A picture with an odd width or height has pipelines of its own
/// (`partialBlocks`): its last block of samples can reach past the edge, and the code for that slows the
/// even sizes, which are nearly all video.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class LineArtKernels: @unchecked Sendable {
    let network: LineArtNetwork
    let passes: [MTLComputePipelineState]
    /// An upscale network's output kernels, without and with the highlight clamp: to the output planes
    /// (`lineArtOutput`) and to a 2x RGB texture (`lineArtDepthToSpace`). Empty for a restore network.
    private let outputs: [MTLComputePipelineState]
    private let depthToSpaces: [MTLComputePipelineState]

    private init(network: LineArtNetwork, device: MTLDevice, partialBlocks: Bool) throws {
        self.network = network
        let source = network.isUpscale ? network.source + FrameChainShaderSource.lineArtOutput : network.source
        let library = try device.makeLibrary(source: source, options: nil)
        func pipeline(_ name: String, clamps: Bool = false) throws -> MTLComputePipelineState {
            let values = MTLFunctionConstantValues()
            var clamps = clamps, partial = partialBlocks
            values.setConstantValue(&clamps, type: .bool, index: 0)
            values.setConstantValue(&partial, type: .bool, index: 1)
            return try device.makeComputePipelineState(function: library.makeFunction(name: name, constantValues: values))
        }
        passes = try network.passes.map { try pipeline($0.kernel) }
        outputs = network.isUpscale ? try [false, true].map { try pipeline("lineArtOutput", clamps: $0) } : []
        depthToSpaces = network.isUpscale ? try [false, true].map { try pipeline("lineArtDepthToSpace", clamps: $0) } : []
    }

    /// The kernel that writes the output planes, one thread per source sample.
    func output(clamps: Bool) -> MTLComputePipelineState? {
        outputs.isEmpty ? nil : outputs[clamps ? 1 : 0]
    }

    /// The kernel that writes the 2x RGB texture, one thread per source sample.
    func depthToSpace(clamps: Bool) -> MTLComputePipelineState? {
        depthToSpaces.isEmpty ? nil : depthToSpaces[clamps ? 1 : 0]
    }

    private struct Key: Hashable {
        let network: String
        let partialBlocks: Bool
    }

    private static let caches: [Key: MetalPipelineCache<LineArtKernels>] =
        Dictionary(uniqueKeysWithValues: LineArtNetwork.all.flatMap { network in
            [false, true].map { (Key(network: network.name, partialBlocks: $0), MetalPipelineCache<LineArtKernels>()) }
        })

    static func resetForTesting() { caches.values.forEach { $0.removeAll() } }

    private static func partialBlocks(_ size: (Int, Int)) -> Bool { size.0 % 2 != 0 || size.1 % 2 != 0 }

    /// Whether a stage for `settings` and a picture of `size` finds its networks compiled.
    static func areCompiled(_ settings: LineArtSettings, size: (Int, Int), device: MTLDevice) -> Bool {
        ([settings.restoreNetwork].compactMap { $0 } + [settings.upscaleNetwork]).allSatisfy {
            caches[Key(network: $0.name, partialBlocks: partialBlocks(size))]?.isResolved(device: device) ?? false
        }
    }

    /// The network's pipelines for a picture of `size`.
    static func shared(_ network: LineArtNetwork, size: (Int, Int), device: MTLDevice) throws -> LineArtKernels {
        let partialBlocks = partialBlocks(size)
        guard let cache = caches[Key(network: network.name, partialBlocks: partialBlocks)] else {
            throw FrameChain.Failure("unknown line-art network \(network.name)")
        }
        return try cache.resolve(device: device) {
            try LineArtKernels(network: network, device: device, partialBlocks: partialBlocks)
        }
    }

    /// Compiles every network of `settings`' ladder that is not compiled yet, for a picture of `size`. Errors
    /// are left for the stage that needs the network to report.
    static func warm(_ settings: LineArtSettings, size: (Int, Int), device: MTLDevice) {
        for rung in settings.ladder {
            if let restore = rung.restoreNetwork { _ = try? shared(restore, size: size, device: device) }
            _ = try? shared(rung.upscaleNetwork, size: size, device: device)
        }
    }
}
#endif
