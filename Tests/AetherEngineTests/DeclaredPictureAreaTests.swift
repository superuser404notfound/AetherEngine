// AE#1260: the host's picture area becomes a centred, even clap, or nothing.
import CoreGraphics
import Testing
@testable import AetherEngine

@Suite("Declared picture area: centred, even crop for the native route's clap", .timeLimit(.minutes(3)))
struct DeclaredPictureAreaTests {

    @Test("hp561's remux: cropdetect 1920:816:0:132 crops 132 lines top and bottom")
    func scopeIn1080() {
        let area = CGRect(x: 0, y: 132.0 / 1080, width: 1, height: 816.0 / 1080)
        #expect(DeclaredPictureArea.crop(for: area, width: 1920, height: 1080)
                == .init(top: 132, bottom: 132, left: 0, right: 0))
    }

    @Test("An off-centre area keeps the thinner bar on both sides, so the clap has no offset")
    func offCentreKeepsThinnerBar() {
        // 140 lines on top, 124 at the bottom.
        let area = CGRect(x: 0, y: 140.0 / 1080, width: 1, height: 816.0 / 1080)
        #expect(DeclaredPictureArea.crop(for: area, width: 1920, height: 1080)
                == .init(top: 124, bottom: 124, left: 0, right: 0))
    }

    @Test("Areas built from line counts keep their exact lines through float arithmetic", arguments: [2, 20, 132, 140, 276])
    func exactLinesSurviveFloat(lines: Int) {
        for height in [360, 720, 1080, 1608, 2160] where lines * 4 < height {
            let area = CGRect(x: 0, y: Double(lines) / Double(height), width: 1,
                              height: 1 - 2 * Double(lines) / Double(height))
            let expected = Double(lines) / Double(height) >= 0.01 ? lines : 0
            #expect(DeclaredPictureArea.crop(for: area, width: 1920, height: height)?.top ?? 0 == expected,
                    "\(lines) lines of \(height)")
        }
    }

    @Test("Odd line counts round down to even")
    func roundsDownToEven() {
        let area = CGRect(x: 0, y: 21.0 / 1080, width: 1, height: 1038.0 / 1080)
        #expect(DeclaredPictureArea.crop(for: area, width: 1920, height: 1080)
                == .init(top: 20, bottom: 20, left: 0, right: 0))
    }

    @Test("A pillarboxed 4:3 picture crops columns")
    func pillarbox() {
        let area = CGRect(x: 240.0 / 1920, y: 0, width: 1440.0 / 1920, height: 1)
        #expect(DeclaredPictureArea.crop(for: area, width: 1920, height: 1080)
                == .init(top: 0, bottom: 0, left: 240, right: 240))
    }

    @Test("Bars under 1% per side are left in; an area with none worth cropping declares nothing")
    func thinBarsIgnored() {
        let area = CGRect(x: 0.004, y: 0.004, width: 0.992, height: 0.992)
        #expect(DeclaredPictureArea.crop(for: area, width: 1920, height: 1080) == nil)
        #expect(DeclaredPictureArea.crop(for: CGRect(x: 0, y: 0, width: 1, height: 1), width: 1920, height: 1080) == nil)
    }

    @Test("Bad measurements declare nothing", arguments: [
        CGRect(x: 0, y: 0.45, width: 1, height: 0.1),
        CGRect(x: 0, y: 0, width: CGFloat.nan, height: 1),
        CGRect(x: 2, y: 2, width: 1, height: 1),
    ])
    func badAreas(area: CGRect) {
        #expect(DeclaredPictureArea.crop(for: area, width: 1920, height: 1080) == nil)
    }

    @Test("The normalized aperture matches the crop")
    func normalizedAperture() {
        let crop = DeclaredPictureArea.Crop(top: 132, bottom: 132, left: 0, right: 0)
        let rect = crop.normalizedRect(width: 1920, height: 1080)
        #expect(rect == CGRect(x: 0, y: 132.0 / 1080, width: 1, height: 816.0 / 1080))
    }

    @Test("A full-frame fill area under the aperture becomes the whole presented picture")
    func remapFullFrame() {
        let aperture = CGRect(x: 0, y: 0.125, width: 1, height: 0.75)
        let remapped = DeclaredPictureArea.remap(CGRect(x: 0, y: 0, width: 1, height: 1), into: aperture)
        #expect(remapped == CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    @Test("A fill area inside the aperture moves into the aperture's coordinates")
    func remapInside() {
        let aperture = CGRect(x: 0, y: 0.125, width: 1, height: 0.75)
        let area = CGRect(x: 0.125, y: 0.125, width: 0.75, height: 0.75)
        let remapped = DeclaredPictureArea.remap(area, into: aperture)
        #expect(abs(remapped.minX - 0.125) < 1e-9)
        #expect(abs(remapped.minY) < 1e-9)
        #expect(abs(remapped.width - 0.75) < 1e-9)
        #expect(abs(remapped.height - 1) < 1e-9)
    }
}
