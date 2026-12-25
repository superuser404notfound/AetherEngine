import Foundation
import Testing
import AetherLibavutil
@testable import AetherEngine

/// A decode context keeps its HDR tone-map graph between stills. The graph must be rebuilt for any
/// input or output it was not configured for, and a kept graph must give the same pixels a fresh one
/// gives, or a scrub would show a still mapped for another source or size.
@Suite("HDR tone map keeps its graph", .offCooperativePool, .timeLimit(.minutes(3)))
struct HDRToneMapGraphReuseTests {

    /// A 10-bit BT.2020 PQ frame with a gradient, so a wrong mapping changes pixels.
    private func pqFrame(width: Int32 = 640, height: Int32 = 360, pts: Int64,
                         trc: AVColorTransferCharacteristic = AVCOL_TRC_SMPTE2084) throws
        -> UnsafeMutablePointer<AVFrame> {
        let frame = try #require(av_frame_alloc())
        frame.pointee.width = width
        frame.pointee.height = height
        frame.pointee.format = AV_PIX_FMT_YUV420P10LE.rawValue
        frame.pointee.colorspace = AVCOL_SPC_BT2020_NCL
        frame.pointee.color_trc = trc
        frame.pointee.color_primaries = AVCOL_PRI_BT2020
        frame.pointee.color_range = AVCOL_RANGE_MPEG
        frame.pointee.pts = pts
        #expect(av_frame_get_buffer(frame, 0) == 0)
        for plane in 0..<3 {
            let w = plane == 0 ? Int(width) : Int(width) / 2
            let h = plane == 0 ? Int(height) : Int(height) / 2
            let stride = Int(plane == 0 ? frame.pointee.linesize.0
                             : plane == 1 ? frame.pointee.linesize.1 : frame.pointee.linesize.2)
            let base = try #require(plane == 0 ? frame.pointee.data.0
                                    : plane == 1 ? frame.pointee.data.1 : frame.pointee.data.2)
            for y in 0..<h {
                let row = UnsafeMutableRawPointer(base + y * stride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<w {
                    row[x] = plane == 0 ? UInt16(64 + (x * 876) / max(1, w - 1)) : 512
                }
            }
        }
        return frame
    }

    private func pixels(_ frame: UnsafeMutablePointer<AVFrame>) -> Data {
        var out = Data()
        let rowBytes = Int(frame.pointee.width) * 4
        for y in 0..<Int(frame.pointee.height) {
            out.append(frame.pointee.data.0! + y * Int(frame.pointee.linesize.0), count: rowBytes)
        }
        return out
    }

    private func map(_ mapper: HDRToneMapper, _ frame: UnsafeMutablePointer<AVFrame>,
                     width: Int = 320) throws -> Data {
        var out: UnsafeMutablePointer<AVFrame>? = try #require(mapper.toneMap(
            frame: frame, targetWidth: width, timeBase: AVRational(num: 1, den: 90_000),
            sar: AVRational(num: 1, den: 1)))
        defer { av_frame_free(&out) }
        return pixels(out!)
    }

    @Test("a second still of the same source reuses the graph and matches a fresh one")
    func sameInputReusesGraph() throws {
        let mapper = HDRToneMapper()
        var first: UnsafeMutablePointer<AVFrame>? = try pqFrame(pts: 900_000)
        var earlier: UnsafeMutablePointer<AVFrame>? = try pqFrame(pts: 90_000)
        defer { av_frame_free(&first); av_frame_free(&earlier) }
        let a = try map(mapper, first!)
        // Scrub stills arrive in any order, so the kept graph sees time go backwards.
        let b = try map(mapper, earlier!)
        #expect(mapper.graphsBuilt == 1)
        #expect(a == b)
        #expect(a == (try map(HDRToneMapper(), earlier!)))
    }

    @Test("another output size, input or transfer builds a new graph")
    func changedKeyRebuilds() throws {
        let mapper = HDRToneMapper()
        var frame: UnsafeMutablePointer<AVFrame>? = try pqFrame(pts: 0)
        var larger: UnsafeMutablePointer<AVFrame>? = try pqFrame(width: 1280, height: 720, pts: 0)
        var hlg: UnsafeMutablePointer<AVFrame>? = try pqFrame(pts: 0, trc: AVCOL_TRC_ARIB_STD_B67)
        defer { av_frame_free(&frame); av_frame_free(&larger); av_frame_free(&hlg) }
        _ = try map(mapper, frame!)
        let small = try map(mapper, frame!, width: 160)
        #expect(mapper.graphsBuilt == 2)
        #expect(small.count == 160 * 90 * 4)
        _ = try map(mapper, larger!, width: 160)
        #expect(mapper.graphsBuilt == 3)
        let mapped = try map(mapper, hlg!, width: 160)
        #expect(mapper.graphsBuilt == 4)
        #expect(mapped == (try map(HDRToneMapper(), hlg!, width: 160)))
    }

    @Test("reset frees the graph and the next still builds one")
    func resetRebuilds() throws {
        let mapper = HDRToneMapper()
        var frame: UnsafeMutablePointer<AVFrame>? = try pqFrame(pts: 0)
        defer { av_frame_free(&frame) }
        let before = try map(mapper, frame!)
        mapper.reset()
        #expect(try map(mapper, frame!) == before)
        #expect(mapper.graphsBuilt == 2)
    }

    /// AE#1307: stop runs on the main actor, and freeing the graph joins its slice threads.
    @Test("a background reset returns before the old graph is freed, and the mapper goes on")
    func backgroundResetFreesElsewhere() throws {
        let mapper = HDRToneMapper()
        var frame: UnsafeMutablePointer<AVFrame>? = try pqFrame(pts: 0)
        defer { av_frame_free(&frame) }
        let before = try map(mapper, frame!)
        let queue = DispatchQueue(label: "test.tonemap.free")
        queue.suspend()
        mapper.resetInBackground(on: queue)
        // The free is parked on the suspended queue, so the mapper already builds a new graph
        // while the old one still exists.
        #expect(try map(mapper, frame!) == before)
        #expect(mapper.graphsBuilt == 2)
        queue.resume()
        queue.sync {}
        mapper.resetInBackground(on: queue)
        queue.sync {}
        #expect(try map(mapper, frame!) == before)
        #expect(mapper.graphsBuilt == 3)
    }

    /// AE#1307: a running still holds the mapper for its whole conversion, and stop must not wait for it.
    @Test("a background reset does not wait for a running still, and still drops the graph")
    func backgroundResetSkipsBusyMapper() throws {
        let mapper = HDRToneMapper()
        var frame: UnsafeMutablePointer<AVFrame>? = try pqFrame(pts: 0)
        defer { av_frame_free(&frame) }
        let before = try map(mapper, frame!)
        let queue = DispatchQueue(label: "test.tonemap.busy")
        let busy = DispatchSemaphore(value: 0)
        let resetReturned = DispatchSemaphore(value: 0)
        let stillEnded = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var returnedWhileBusy = false
        Thread.detachNewThread {
            mapper.whileBusyForTesting {
                busy.signal()
                // Past the suite's time limit, so a runner that stalls this test cannot turn it red.
                // It only runs out when the reset does wait for the lock.
                returnedWhileBusy = resetReturned.wait(timeout: .now() + 240) == .success
            }
            stillEnded.signal()
        }
        busy.wait()
        mapper.resetInBackground(on: queue)
        resetReturned.signal()
        stillEnded.wait()
        #expect(returnedWhileBusy)
        queue.sync {}
        #expect(try map(mapper, frame!) == before)
        #expect(mapper.graphsBuilt == 2)
    }
}
