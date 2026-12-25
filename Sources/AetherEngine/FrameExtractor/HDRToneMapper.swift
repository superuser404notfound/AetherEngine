import Foundation
import AetherLibavfilter
import AetherLibavutil

/// Tone-maps a decoded HDR (PQ/HLG, BT.2020) AVFrame to SDR BT.709 RGBA via a
/// zscale + tonemap libavfilter graph. Caller owns the returned frame and must av_frame_free it.
///
/// The graph is kept between calls while its input and output stay the same. A scrub asks one
/// decode context for many stills of one segment, and building the graph (zscale's zimg graph
/// above all) cost more than running a frame through it. A different input or output, or any
/// failure, builds a new one.
final class HDRToneMapper: @unchecked Sendable {
    /// Everything the graph was configured for. The buffer source is told the size, format, time
    /// base, aspect, colorspace and range; transfer and primaries are in the key because zscale and
    /// tonemap read them from the frame, and a change of them gets a fresh graph rather than relying
    /// on each filter to notice.
    struct GraphKey: Equatable {
        let sourceWidth: Int32
        let sourceHeight: Int32
        let pixelFormat: Int32
        let colorspace: UInt32
        let range: UInt32
        let transfer: UInt32
        let primaries: UInt32
        let sarNum: Int32
        let sarDen: Int32
        let timeBaseNum: Int32
        let timeBaseDen: Int32
        let outputWidth: Int
        let outputHeight: Int
        let highQuality: Bool
    }

    private let lock = NSLock()
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var source: UnsafeMutablePointer<AVFilterContext>?
    private var sink: UnsafeMutablePointer<AVFilterContext>?
    private var key: GraphKey?
    private var builtCount = 0
    /// Graphs built so far. Tests read it to see whether a call reused the graph.
    var graphsBuilt: Int {
        lock.lock()
        defer { lock.unlock() }
        return builtCount
    }

    init() {}

    /// Lets a test hold the mapper the way a running still does.
    func whileBusyForTesting(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body()
    }

    /// The engine's scrub mapper dies with the engine, usually on the main actor, and a still that
    /// was in flight at stop can have built a graph after the reset. Freed here it would stall the
    /// main thread the same way (AE#1307).
    deinit {
        if let graph {
            let detached = DetachedGraph(graph: graph)
            DispatchQueue.global(qos: .utility).async { detached.free() }
        }
    }

    func toneMap(
        frame: UnsafeMutablePointer<AVFrame>,
        targetWidth: Int,
        timeBase: AVRational,
        sar: AVRational,
        highQuality: Bool = false
    ) -> UnsafeMutablePointer<AVFrame>? {
        // A mapper busy on another thread is not waited for: that call builds a graph of its own,
        // which is what every call did before graphs were kept.
        guard lock.try() else {
            return HDRToneMapper().toneMap(frame: frame, targetWidth: targetWidth, timeBase: timeBase,
                                           sar: sar, highQuality: highQuality)
        }
        defer { lock.unlock() }
        let srcW = Int(frame.pointee.width)
        let srcH = Int(frame.pointee.height)
        guard srcW > 0, srcH > 0, targetWidth > 0 else { return nil }
        let (width, height) = FrameDecodeContext.displayDimensions(
            srcW: srcW, srcH: srcH, sar: sar, targetWidth: targetWidth)
        let sarNum = sar.num > 0 ? sar.num : 1
        let sarDen = sar.den > 0 ? sar.den : 1
        let wanted = GraphKey(
            sourceWidth: frame.pointee.width, sourceHeight: frame.pointee.height,
            pixelFormat: frame.pointee.format,
            colorspace: frame.pointee.colorspace.rawValue, range: frame.pointee.color_range.rawValue,
            transfer: frame.pointee.color_trc.rawValue, primaries: frame.pointee.color_primaries.rawValue,
            sarNum: sarNum, sarDen: sarDen, timeBaseNum: timeBase.num, timeBaseDen: timeBase.den,
            outputWidth: width, outputHeight: height, highQuality: highQuality)
        if key != wanted {
            freeGraph()
            guard buildGraph(for: wanted) else { freeGraph(); return nil }
        }

        // KEEP_REF: without it buffersrc takes the frame's refs and resets it (w/h=0),
        // so the caller's sws fallback after a failed tone-map gets an emptied frame and returns nil.
        let addRet = av_buffersrc_add_frame_flags(
            source, frame, Int32(AV_BUFFERSRC_FLAG_KEEP_REF)
        )
        guard addRet >= 0 else {
            EngineLog.emit("[HDRToneMap] add_frame failed ret=\(addRet)", category: .swPlayback)
            freeGraph()
            return nil
        }

        guard let out = av_frame_alloc() else { freeGraph(); return nil }
        var outOpt: UnsafeMutablePointer<AVFrame>? = out
        let getRet = av_buffersink_get_frame(sink, out)
        if getRet < 0 {
            EngineLog.emit("[HDRToneMap] get_frame failed ret=\(getRet)", category: .swPlayback)
            av_frame_free(&outOpt)
            // A frame left inside would come out of the next call instead of that call's own.
            freeGraph()
            return nil
        }
        return out
    }

    /// Frees the kept graph on the calling thread. The owning decode context calls it when it
    /// closes, on its own decode queue.
    func reset() {
        detachGraph()?.free()
    }

    /// Drops the kept graph now and frees it on `queue`. Freeing joins the graph's slice threads,
    /// which held a Mac's main thread for 685 ms when playback stopped (AE#1307), so the engine's
    /// main-actor callers use this one.
    ///
    /// A running still holds the lock for its whole conversion, so then the wait for it moves to
    /// `queue` too. That late reset can drop a graph the next session already built, which costs one
    /// rebuild and changes no pixels.
    func resetInBackground(on queue: DispatchQueue = .global(qos: .utility)) {
        guard lock.try() else {
            queue.async { self.reset() }
            return
        }
        let detached = detachGraphLocked()
        lock.unlock()
        guard let detached else { return }
        queue.async { detached.free() }
    }

    /// A graph nobody else points at any more, so whichever thread frees it needs no lock.
    private struct DetachedGraph: @unchecked Sendable {
        var graph: UnsafeMutablePointer<AVFilterGraph>?
        func free() {
            var graph = graph
            avfilter_graph_free(&graph)
        }
    }

    private func detachGraph() -> DetachedGraph? {
        lock.lock()
        defer { lock.unlock() }
        return detachGraphLocked()
    }

    private func detachGraphLocked() -> DetachedGraph? {
        let detached = graph.map { DetachedGraph(graph: $0) }
        graph = nil
        source = nil
        sink = nil
        key = nil
        return detached
    }

    private func freeGraph() {
        if graph != nil { avfilter_graph_free(&graph) }
        graph = nil
        source = nil
        sink = nil
        key = nil
    }

    private func buildGraph(for key: GraphKey) -> Bool {
        guard let graph = avfilter_graph_alloc() else { return false }
        self.graph = graph
        builtCount += 1

        guard let bufferFilter = avfilter_get_by_name("buffer"),
              let sinkFilter = avfilter_get_by_name("buffersink") else { return false }

        // AE#499: colorspace and range belong in the args. Without them the link is configured as
        // unspecified, the first frame arrives as BT.2020 and buffersrc warns that changing frame
        // properties on the fly is not supported by all filters. zscale reads the frame rather than the
        // link, so this was never the cause of a failure, but a graph that describes its own input
        // wrongly is a bad place to debug the next one from.
        let args = "video_size=\(key.sourceWidth)x\(key.sourceHeight)" +
                   ":pix_fmt=\(key.pixelFormat)" +
                   ":time_base=\(key.timeBaseNum)/\(key.timeBaseDen)" +
                   ":pixel_aspect=\(key.sarNum)/\(key.sarDen)" +
                   ":colorspace=\(key.colorspace)" +
                   ":range=\(key.range)"

        var srcCtx: UnsafeMutablePointer<AVFilterContext>?
        var sinkCtx: UnsafeMutablePointer<AVFilterContext>?
        let srcRet = avfilter_graph_create_filter(&srcCtx, bufferFilter, "in", args, nil, graph)
        let sinkRet = avfilter_graph_create_filter(&sinkCtx, sinkFilter, "out", nil, nil, graph)
        guard srcRet >= 0, sinkRet >= 0 else {
            EngineLog.emit("[HDRToneMap] create_filter failed src=\(srcRet) sink=\(sinkRet) args=\(args)", category: .swPlayback)
            return false
        }

        // BT.2020 PQ/HLG to linear, Hable tone-map to SDR, BT.709 (tv range), RGBA.
        // CGImage does not carry SAR. Bake the same display dimensions as SDR/DV into the pixels.
        let chain = "zscale=w=\(key.outputWidth):h=\(key.outputHeight):t=linear:npl=100:f=\(key.highQuality ? "bicubic" : "bilinear")," +
                    "tonemap=tonemap=hable:desat=0," +
                    "zscale=p=bt709:t=bt709:m=bt709:r=tv," +
                    "format=pix_fmts=rgba"

        var inputs = avfilter_inout_alloc()
        var outputs = avfilter_inout_alloc()
        defer { avfilter_inout_free(&inputs); avfilter_inout_free(&outputs) }
        guard inputs != nil, outputs != nil else { return false }
        outputs!.pointee.name = strdup("in")
        outputs!.pointee.filter_ctx = srcCtx
        outputs!.pointee.pad_idx = 0
        outputs!.pointee.next = nil
        inputs!.pointee.name = strdup("out")
        inputs!.pointee.filter_ctx = sinkCtx
        inputs!.pointee.pad_idx = 0
        inputs!.pointee.next = nil

        let parseRet = avfilter_graph_parse_ptr(graph, chain, &inputs, &outputs, nil)
        guard parseRet >= 0 else {
            EngineLog.emit("[HDRToneMap] parse_ptr failed ret=\(parseRet) chain=\(chain)", category: .swPlayback)
            return false
        }
        let configRet = avfilter_graph_config(graph, nil)
        guard configRet >= 0 else {
            EngineLog.emit("[HDRToneMap] graph_config failed ret=\(configRet)", category: .swPlayback)
            return false
        }
        source = srcCtx
        sink = sinkCtx
        self.key = key
        return true
    }
}
