import Testing
import Foundation
import AetherLibavutil
@testable import AetherEngine

/// 180° and 360° sources: the projection a source declares (`VideoProjection`), and its publication at load.
@Suite("Video projection", .timeLimit(.minutes(3)))
struct VideoProjectionTests {

    @Test("PR #1248: the declared projection reads as the source says, a VR180 tile as the front half")
    func declaredProjection() {
        let quarter = UInt32(1) << 30
        func projection(_ type: AVSphericalProjection, bounds: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0),
                        padding: UInt32 = 0) -> VideoProjection {
            var mapping = AVSphericalMapping()
            mapping.projection = type
            (mapping.bound_left, mapping.bound_top, mapping.bound_right, mapping.bound_bottom) = bounds
            mapping.padding = padding
            return VideoProjection.resolve(mapping)
        }
        #expect(projection(AV_SPHERICAL_EQUIRECTANGULAR) == .equirectangular)
        #expect(projection(AV_SPHERICAL_HALF_EQUIRECTANGULAR) == .halfEquirectangular)
        #expect(projection(AV_SPHERICAL_EQUIRECTANGULAR_TILE, bounds: (quarter, 0, quarter, 0)) == .halfEquirectangular)
        // An uneven split within 1% of the width still reads as the front half, a wider one is a tile.
        let off = quarter / 200, beyond = quarter / 16
        #expect(projection(AV_SPHERICAL_EQUIRECTANGULAR_TILE, bounds: (quarter + off, 0, quarter - off, 0))
                == .halfEquirectangular)
        #expect(projection(AV_SPHERICAL_EQUIRECTANGULAR_TILE, bounds: (quarter + beyond, 0, quarter - beyond, 0))
                == .equirectangularTile(left: 0.265625, top: 0, right: 0.234375, bottom: 0))
        // A rounding-level top or bottom bound is still the front half, a real one is a tile.
        #expect(projection(AV_SPHERICAL_EQUIRECTANGULAR_TILE, bounds: (quarter, 1, quarter, 1)) == .halfEquirectangular)
        #expect(projection(AV_SPHERICAL_EQUIRECTANGULAR_TILE, bounds: (quarter, beyond, quarter, 0))
                == .equirectangularTile(left: 0.25, top: 0.015625, right: 0.25, bottom: 0))
        // Any other part of the sphere is a tile, with the fraction left out on each side.
        #expect(projection(AV_SPHERICAL_EQUIRECTANGULAR_TILE, bounds: (quarter * 2, 0, 0, 0))
                == .equirectangularTile(left: 0.5, top: 0, right: 0, bottom: 0))
        #expect(projection(AV_SPHERICAL_EQUIRECTANGULAR_TILE, bounds: (quarter, quarter / 2, quarter, quarter / 2))
                == .equirectangularTile(left: 0.25, top: 0.125, right: 0.25, bottom: 0.125))
        #expect(projection(AV_SPHERICAL_CUBEMAP, padding: 4) == .cubemap(padding: 4))
        #expect(projection(AV_SPHERICAL_FISHEYE) == .fisheye)
        #expect(projection(AV_SPHERICAL_PARAMETRIC_IMMERSIVE) == .parametricImmersive)
        #expect(projection(AV_SPHERICAL_RECTILINEAR) == .rectilinear)
        // A projection this list does not name yet.
        #expect(projection(AVSphericalProjection(rawValue: 99)) == .other)
    }

    @Test("PR #1248: a load publishes the declared projection, a reload keeps it, stop clears it")
    @MainActor
    func loadPublishesProjection() async throws {
        let bytes = try #require(Data(base64Encoded: Self.vr180Base64, options: .ignoreUnknownCharacters))
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("source-projection-\(UUID().uuidString).mp4")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions()
        options.autoplay = false
        options.preferredDecodePath = .software
        _ = try await engine.load(url: file, options: options)
        #expect(engine.sourceVideoProjection == .halfEquirectangular)
        try await engine.reloadAtCurrentPosition()
        #expect(engine.sourceVideoProjection == .halfEquirectangular)
        engine.stop()
        #expect(engine.sourceVideoProjection == nil)
    }

    /// Two black 64x32 H.264 frames in an MP4 whose sample entry carries Google's `sv3d` with an
    /// equirectangular tile, a quarter left out on each side (VR180). libavformat reads it as a tile.
    static let vr180Base64 = """
AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAAoZtZGF0AAACUQYF//9N3EXpvebZSLeWLNgg2SPu73gy
NjQgLSBjb3JlIDE2NSByMzIyMiBiMzU2MDVhIC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyNSAt
IGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTAgcmVmPTEgZGVibG9jaz0wOjA6MCBh
bmFseXNlPTA6MCBtZT1kaWEgc3VibWU9MCBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0wIG1lX3JhbmdlPTE2IGNo
cm9tYV9tZT0xIHRyZWxsaXM9MCA4eDhkY3Q9MCBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29m
ZnNldD0wIHRocmVhZHM9MSBsb29rYWhlYWRfdGhyZWFkcz0xIHNsaWNlZF90aHJlYWRzPTAgbnI9MCBkZWNpbWF0ZT0xIGludGVy
bGFjZWQ9MCBibHVyYXlfY29tcGF0PTAgY29uc3RyYWluZWRfaW50cmE9MCBiZnJhbWVzPTAgd2VpZ2h0cD0wIGtleWludD0xIGtl
eWludF9taW49MSBzY2VuZWN1dD0wIGludHJhX3JlZnJlc2g9MCByYz1jcmYgbWJ0cmVlPTAgY3JmPTIzLjAgcWNvbXA9MC42MCBx
cG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MACAAAAAEGWIhDomKAAJAsnJyddddeAAAAARZYiCATom
KAAO78nJyddddeAAAANCbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAB9AAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAA
AAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAApF0cmFrAAAAXHRraGQAAAADAAAA
AAAAAAAAAAABAAAAAAAAB9AAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAAAg
AAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAfQAAAAAAABAAAAAAIJbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAgABV
xAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABtG1pbmYAAAAUdm1oZAAAAAEAAAAAAAAA
AAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAXRzdGJsAAABCHN0c2QAAAAAAAAAAQAAAPhhdmMxAAAAAAAA
AAEAAAAAAAAAAAAAAAAAAAAAAEAAIABIAAAASAAAAAAAAAABDExhdmMgbGlieDI2NAAAAAAAAAAAAAAAAAAAAAAAAAAAGP//AAAA
LWF2Y0MBQsAK/+EAFmdCwArcRbARAAADAAEAAAMAAg8SJ4ABAARozg/IAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAACfgA
AAAAAAAAUXN2M2QAAAANc3ZoZAAAAAAAAAAAPHByb2oAAAAYcHJoZAAAAAAAAAAAAAAAAAAAAAAAAAAcZXF1aQAAAAAAAAAAAAAA
AEAAAABAAAAAAAAAGHN0dHMAAAAAAAAAAQAAAAIAAEAAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAACAAAAAQAAABxzdHN6AAAAAAAA
AAAAAAACAAACaQAAABUAAAAUc3RjbwAAAAAAAAABAAAAMAAAAD11ZHRhAAAANW1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAG1kaXJh
cHBsAAAAAAAAAAAAAAAACGlsc3Q=
"""
}
