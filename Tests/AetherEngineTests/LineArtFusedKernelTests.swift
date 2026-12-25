#if !targetEnvironment(simulator)
import Foundation
import Metal
import Testing
@testable import AetherEngine

private enum LineArtGate {
    static var gpuAvailable: Bool {
        guard #available(macOS 26, iOS 26, tvOS 26, visionOS 26, *) else { return false }
        return MTLCreateSystemDefaultDevice() != nil
    }
}

/// The line-art kernels run several Anime4K passes each: an upscale network's residual passes inside its output
/// kernels, the L networks' pairs of passes in one kernel, and the highlight clamp inside depth-to-space. Most 3x3
/// passes also write a block of samples per thread (`LineArtNetwork.Pass.block`). They must write the same bytes as
/// one kernel per pass and one sample per thread with a texture between passes, the way the stage ran before.
///
/// The reference is built here from the same generated pass functions (`{network}_c{i}`), so it checks how the
/// passes are joined, not their weights (`Scripts/generate-line-art-shader.py` keeps those). It maps each pass to
/// its output by pass order and takes the residual passes in pass order, so a kernel that writes the wrong texture,
/// or an output kernel that adds the wrong residual, differs from it. It runs on whatever GPU runs the suite, so
/// it also shows whether that GPU's compiler keeps the joined passes and the blocks exact. If a block does not, give
/// its kernel a smaller one in the generator's `BLOCKS`. The odd size has blocks that reach past both
/// edges and runs the pipelines compiled for that; the even size runs the ones nearly all video does.
@Suite("Line-art fused kernels", .serialized, .offCooperativePoolOneLane, .enabled(if: LineArtGate.gpuAvailable))
struct LineArtFusedKernelTests {

    static let sizes: [(Int, Int)] = [(61, 37), (128, 72)]

    @Test(.timeLimit(.minutes(10)), arguments: LineArtNetwork.all.map(\.name))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func fusedKernelsWriteTheBytesOfOneKernelPerPass(network name: String) throws {
        let network = try #require(LineArtNetwork.all.first { $0.name == name })
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let gpu = GPU(device: device, queue: queue)
        let reference = try OnePassPerKernel(network: network, device: device)

        for (w, h) in Self.sizes {
            let fused = try LineArtKernels.shared(network, size: (w, h), device: device)
            let main = try gpu.texture(.rgba16Float, w, h, filledWith: Self.picture(w, h))
            let stats = try gpu.texture(.r16Float, w, h, filledWith: Self.statistics(w, h))

            // Every texture the passes write, a restore network's output (`MAIN`) included.
            let mine = try gpu.run(network: network, kernels: fused.passes, main: main)
            let theirs = try gpu.run(reference: reference, main: main)
            if !network.isUpscale { #expect(mine["MAIN"] != nil, "\(name): the restored picture is not compared") }
            for (texture, made) in mine {
                let expected = try #require(theirs[texture], "\(name): the reference makes no \(texture)")
                let a = try gpu.bytes(made), b = try gpu.bytes(expected)
                #expect(a == b, "\(name) \(w)x\(h): \(texture)")
            }
            guard network.isUpscale else { continue }
            let residuals = reference.residualOutputs.map { theirs[$0]! }

            for clamps in [false, true] {
                // To a 2x RGB texture. The reference writes the unclamped picture, then clamps it in a pass of its own.
                let out = try gpu.texture(.rgba16Float, w * 2, h * 2)
                try gpu.dispatch(try #require(fused.depthToSpace(clamps: clamps)), grid: (w, h),
                                 textures: [main, out, main, clamps ? stats : main] + network.outputInputs.map { mine[$0]! })
                let plain = try gpu.texture(.rgba16Float, w * 2, h * 2)
                try gpu.dispatch(reference.depthToSpace, grid: (w, h),
                                 textures: [main, plain, main, main] + Self.residualSlots(residuals))
                var expected = plain
                if clamps {
                    expected = try gpu.texture(.rgba16Float, w * 2, h * 2)
                    try gpu.dispatch(reference.clamp, grid: (w * 2, h * 2), textures: [plain, stats, expected])
                }
                #expect(try gpu.bytes(out) == gpu.bytes(expected), "\(name) \(w)x\(h) depth-to-space, clamps \(clamps)")

                // Straight to the output planes.
                for tenBit in [false, true] {
                    var params = FrameChainColorParams(tenBit: tenBit, videoRange: true, matrix: .bt709, siting: .left,
                                                       origin: (0, 0))
                    func planes(_ pipeline: MTLComputePipelineState, _ features: [MTLTexture]) throws -> [[UInt8]] {
                        let y = try gpu.texture(tenBit ? .r16Unorm : .r8Unorm, w * 2, h * 2)
                        let c = try gpu.texture(tenBit ? .rg16Unorm : .rg8Unorm, w, h)
                        try gpu.dispatch(pipeline, grid: (w, h), textures: [main, y, c, clamps ? stats : main] + features,
                                         params: &params)
                        return [try gpu.bytes(y), try gpu.bytes(c)]
                    }
                    let direct = try planes(try #require(fused.output(clamps: clamps)),
                                            network.outputInputs.map { mine[$0]! })
                    let expectedPlanes = try planes(try #require(reference.output[clamps]), Self.residualSlots(residuals))
                    #expect(direct == expectedPlanes,
                            "\(name) \(w)x\(h) output planes, clamps \(clamps), \(tenBit ? 10 : 8)-bit")
                }
            }
        }
    }

    /// Slots 4, 5, 6 of the reference output kernels: S and M add one residual to all three channels.
    static func residualSlots(_ residuals: [MTLTexture]) -> [MTLTexture] {
        residuals.count == 1 ? [residuals[0], residuals[0], residuals[0]] : residuals
    }

    /// Noise, hard edges and a ramp, 0...1, alpha 1.
    static func picture(_ w: Int, _ h: Int) -> [Float16] {
        var s: UInt64 = 0x1317
        func next() -> Float { s = s &* 6364136223846793005 &+ 1442695040888963407; return Float(s >> 40) / Float(1 << 24) }
        var v: [Float16] = []
        v.reserveCapacity(w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                for c in 0..<3 {
                    let value: Float = switch (x + y) % 23 {
                    case ..<8: next()
                    case ..<16: ((x / 5 + y / 3 + c) % 2 == 0) ? 0.06 : 0.92
                    default: Float(x * (c + 1) % w) / Float(w)
                    }
                    v.append(Float16(value))
                }
                v.append(1)
            }
        }
        return v
    }

    /// Highlight statistics in 0.2...1, some below the picture's peaks so the clamp acts.
    static func statistics(_ w: Int, _ h: Int) -> [Float16] {
        (0..<(w * h)).map { i in Float16(0.2 + 0.8 * Float((i * 7919) % 101) / 100) }
    }
}

/// One compute kernel per generated pass function, each writing its own texture, plus the output kernels with
/// their residuals read from textures and the clamp as a pass over the 2x picture.
@available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
struct OnePassPerKernel {
    struct Step {
        let inputs: [String]
        let output: String
        let pipeline: MTLComputePipelineState
    }

    let steps: [Step]
    /// The textures the residual passes write, in pass order (r, then g and b in the L networks).
    let residualOutputs: [String]
    let depthToSpace: MTLComputePipelineState
    let output: [Bool: MTLComputePipelineState]
    let clamp: MTLComputePipelineState

    struct Failure: Error, CustomStringConvertible { let description: String }

    /// `text` without the definition that starts at `head` and ends at the next closing brace in column 0.
    static func removing(_ head: String, from text: String) throws -> String {
        guard let start = text.range(of: head),
              let end = text.range(of: "\n}", range: start.upperBound..<text.endIndex) else {
            throw Failure(description: "\(head) not in the source")
        }
        var t = text
        t.removeSubrange(start.lowerBound..<end.upperBound)
        return t
    }

    static func body(of kernel: String, in source: String) -> Substring? {
        guard let start = source.range(of: "kernel void \(kernel)("),
              let end = source.range(of: "\n}", range: start.upperBound..<source.endIndex) else { return nil }
        return source[start.upperBound..<end.lowerBound]
    }

    init(network: LineArtNetwork, device: MTLDevice) throws {
        let source = network.source
        // name -> (pass index, the textures it reads, in its parameter order)
        var functions: [String: (index: Int, binds: [String])] = [:]
        for m in source.matches(of: try Regex(#"static inline half4 (\w+_c(\d+))\(([^)]*)\)"#)) {
            let name = String(m.output[1].substring!), params = String(m.output[3].substring!)
            let binds = params.matches(of: try Regex(#"access::read> (\w+)"#)).map { String($0.output[1].substring!) }
            functions[name] = (Int(m.output[2].substring!)!, binds)
        }
        guard !functions.isEmpty else { throw Failure(description: "\(network.name): no pass functions") }

        // A pass that runs in blocks is a function of its nine taps instead: `s_x_y` is the sample at (x - 1, y - 1),
        // `p_x_y` and `n_x_y` its positive and negative half.
        var taps: [String: [String]] = [:]
        for m in source.matches(of: try Regex(#"always_inline\)\) half4 (\w+_c(\d+))\(([^)]*)\)"#)) {
            let name = String(m.output[1].substring!)
            taps[name] = String(m.output[3].substring!).split(separator: ",").map { String($0.split(separator: " ")[1]) }
            let kernel = try #require(network.passes.first { pass in
                pass.block != (1, 1) && Self.body(of: pass.kernel, in: source)?.contains("\(name)(") == true
            }, "\(name): no block kernel calls it")
            functions[name] = (Int(m.output[2].substring!)!, kernel.inputs)
        }
        guard Set(network.passes.filter { $0.block != (1, 1) }.map(\.kernel)).count <= taps.count else {
            throw Failure(description: "\(network.name): a block kernel without tap functions")
        }

        // Each kernel's passes in pass order, matched to its outputs in order.
        var outputOf: [String: String] = [:]
        var called = Set<String>()
        for pass in network.passes {
            guard let body = Self.body(of: pass.kernel, in: source) else {
                throw Failure(description: "\(pass.kernel) not in the source")
            }
            let inKernel = Set(body.matches(of: try Regex(#"(\w+_c\d+)\("#)).map { String($0.output[1].substring!) })
                .sorted { functions[$0]!.index < functions[$1]!.index }
            guard inKernel.count == pass.outputs.count else {
                throw Failure(description: "\(pass.kernel): \(inKernel.count) passes, \(pass.outputs.count) outputs")
            }
            for (f, o) in zip(inKernel, pass.outputs) { outputOf[f] = o }
            called.formUnion(inKernel)
        }
        let residuals = functions.keys.filter { !called.contains($0) }.sorted { functions[$0]!.index < functions[$1]!.index }
        if network.isUpscale {
            guard residuals.count == 1 || residuals.count == 3 else {
                throw Failure(description: "\(network.name): \(residuals.count) residual passes")
            }
            for (i, f) in residuals.enumerated() { outputOf[f] = "la_residual\(i)" }
        } else if !residuals.isEmpty {
            throw Failure(description: "\(network.name): passes outside every kernel: \(residuals)")
        }

        let ordered = functions.keys.sorted { functions[$0]!.index < functions[$1]!.index }
        // The network's own kernels and residual function are left out, so each pass function has one caller here,
        // as it has in the engine's library. With a second caller the compiler may keep it out of line, and under
        // fast math that alone moves bits.
        var kept = source
        for pass in network.passes { kept = try Self.removing("kernel void \(pass.kernel)(", from: kept) }
        if network.isUpscale { kept = try Self.removing("static inline void \(network.name)_residuals(", from: kept) }
        var extra = ""
        for f in ordered {
            let binds = functions[f]!.binds
            let params = binds.enumerated().map { "texture2d<half, access::read> t\($0.offset) [[texture(\($0.offset))]]" }
            var args = (0..<binds.count).map { "t\($0)" } + ["g", "lim", "gid"]
            var reads = ""
            if let names = taps[f] {
                args = names
                var read = Set<String>()
                for tap in names {
                    let parts = tap.split(separator: "_"), x = Int(parts[1])! - 1, y = Int(parts[2])! - 1
                    let sample = "s_\(parts[1])_\(parts[2])"
                    if read.insert(sample).inserted {
                        reads += "const half4 \(sample) = t0.read(uint2(clamp(g + int2(\(x), \(y)), int2(0), lim)));\n"
                    }
                    if parts[0] != "s" { reads += "const half4 \(tap) = max(\(parts[0] == "n" ? "-" : "")\(sample), 0.0h);\n" }
                }
            }
            extra += """

            kernel void ref_\(f)(\((params + ["texture2d<half, access::write> out [[texture(\(binds.count))]]",
                                              "uint2 gid [[thread_position_in_grid]]"]).joined(separator: ", "))) {
                if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
                const int2 g = int2(gid);
                const int2 lim = int2(out.get_width() - 1, out.get_height() - 1);
                \(reads)
                out.write(\(f)(\(args.joined(separator: ", "))), gid);
            }

            """
        }
        var full = kept + extra
        if network.isUpscale {
            full += """

            #undef LA_FEATURE_TEXTURES
            #define LA_FEATURE_TEXTURES texture2d<half, access::read> la_r [[texture(4)]], texture2d<half, access::read> la_g [[texture(5)]], texture2d<half, access::read> la_b [[texture(6)]]
            #undef LA_RESIDUALS
            #define LA_RESIDUALS(r, rg, rb) r = la_r.read(gid); rg = la_g.read(gid); rb = la_b.read(gid)

            """ + FrameChainShaderSource.lineArtOutput + """

            kernel void refClampHighlights(texture2d<half, access::read> src [[texture(0)]],
                                           texture2d<half, access::sample> stats [[texture(1)]],
                                           texture2d<half, access::write> out [[texture(2)]],
                                           uint2 gid [[thread_position_in_grid]]) {
                if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
                constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
                float m = float(stats.sample(bilinear, (float2(gid) + 0.5) / float2(out.get_width(), out.get_height())).r);
                out.write(half4(half3(clampHighlight(float3(src.read(gid).rgb), m)), 1.0h), gid);
            }

            """
        }
        let library = try device.makeLibrary(source: full, options: nil)
        func pipeline(_ name: String, clamps: Bool? = nil) throws -> MTLComputePipelineState {
            let function: MTLFunction?
            if let clamps {
                let values = MTLFunctionConstantValues()
                var v = clamps
                values.setConstantValue(&v, type: .bool, index: 0)
                function = try library.makeFunction(name: name, constantValues: values)
            } else {
                function = library.makeFunction(name: name)
            }
            guard let function else { throw Failure(description: "\(name) missing") }
            return try device.makeComputePipelineState(function: function)
        }
        steps = try ordered.map { Step(inputs: functions[$0]!.binds, output: outputOf[$0]!, pipeline: try pipeline("ref_\($0)")) }
        residualOutputs = residuals.map { outputOf[$0]! }
        if network.isUpscale {
            depthToSpace = try pipeline("lineArtDepthToSpace", clamps: false)
            output = [false: try pipeline("lineArtOutput", clamps: false), true: try pipeline("lineArtOutput", clamps: true)]
            clamp = try pipeline("refClampHighlights")
        } else {
            // Unused for a restore network.
            depthToSpace = steps[0].pipeline
            output = [:]
            clamp = steps[0].pipeline
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
private struct GPU {
    let device: MTLDevice
    let queue: MTLCommandQueue

    func texture(_ format: MTLPixelFormat, _ w: Int, _ h: Int, filledWith halves: [Float16]? = nil) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        let t = try #require(device.makeTexture(descriptor: d))
        let bpp = Self.bytesPerPixel(format)
        // Every texture starts from known bytes, so a sample a kernel misses cannot match by chance.
        let bytes: [UInt8] = halves.map { h in h.withUnsafeBytes { Array($0) } } ?? [UInt8](repeating: 0xA5, count: w * h * bpp)
        let buffer = try #require(device.makeBuffer(bytes: bytes, length: bytes.count, options: .storageModeShared))
        let cb = try #require(queue.makeCommandBuffer()), blit = try #require(cb.makeBlitCommandEncoder())
        blit.copy(from: buffer, sourceOffset: 0, sourceBytesPerRow: w * bpp, sourceBytesPerImage: w * h * bpp,
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: t, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        return t
    }

    func bytes(_ t: MTLTexture) throws -> [UInt8] {
        let bpp = Self.bytesPerPixel(t.pixelFormat), n = t.width * t.height * bpp
        let buffer = try #require(device.makeBuffer(length: n, options: .storageModeShared))
        let cb = try #require(queue.makeCommandBuffer()), blit = try #require(cb.makeBlitCommandEncoder())
        blit.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: t.width, height: t.height, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: t.width * bpp, destinationBytesPerImage: n)
        blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        return Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: UInt8.self), count: n))
    }

    func dispatch(_ pipeline: MTLComputePipelineState, grid: (Int, Int), textures: [MTLTexture]) throws {
        var none: UInt8 = 0
        try dispatch(pipeline, grid: grid, textures: textures, params: &none)
    }

    func dispatch<P: BitwiseCopyable>(_ pipeline: MTLComputePipelineState, grid: (Int, Int), textures: [MTLTexture], params: inout P) throws {
        let cb = try #require(queue.makeCommandBuffer()), enc = try #require(cb.makeComputeCommandEncoder())
        enc.setComputePipelineState(pipeline)
        enc.setBytes(&params, length: MemoryLayout<P>.size, index: 0)
        for (i, t) in textures.enumerated() { enc.setTexture(t, index: i) }
        // Whole threadgroups, which every GPU takes; the kernels discard the threads past the edge.
        let tg = MTLSize(width: 8, height: 8, depth: 1)
        enc.dispatchThreadgroups(MTLSize(width: (grid.0 + 7) / 8, height: (grid.1 + 7) / 8, depth: 1), threadsPerThreadgroup: tg)
        enc.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        if let error = cb.error { throw error }
    }

    /// The passes as the stage runs them: each kernel's inputs, then its outputs.
    func run(network: LineArtNetwork, kernels: [MTLComputePipelineState], main: MTLTexture) throws -> [String: MTLTexture] {
        var made: [String: MTLTexture] = ["MAIN": main]
        for (pass, pipeline) in zip(network.passes, kernels) {
            let outs = try pass.outputs.map { _ in try texture(.rgba16Float, main.width, main.height) }
            try dispatch(pipeline, grid: pass.grid(width: main.width, height: main.height), textures: pass.inputs.map { made[$0]! } + outs)
            for (name, t) in zip(pass.outputs, outs) { made[name] = t }
        }
        // The input itself is not an output; a restore network's last pass replaces `MAIN` with its own.
        return made.filter { $0.value !== main }
    }

    func run(reference: OnePassPerKernel, main: MTLTexture) throws -> [String: MTLTexture] {
        var made: [String: MTLTexture] = ["MAIN": main]
        for step in reference.steps {
            let out = try texture(.rgba16Float, main.width, main.height)
            try dispatch(step.pipeline, grid: (main.width, main.height), textures: try step.inputs.map { try #require(made[$0]) } + [out])
            made[step.output] = out
        }
        return made.filter { $0.value !== main }
    }

    static func bytesPerPixel(_ f: MTLPixelFormat) -> Int {
        switch f {
        case .rgba16Float: 8
        case .r16Float, .r16Unorm, .rg8Unorm: 2
        case .rg16Unorm: 4
        default: 1
        }
    }
}
#endif
