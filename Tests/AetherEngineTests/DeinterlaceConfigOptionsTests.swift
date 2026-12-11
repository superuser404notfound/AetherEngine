import Testing
@testable import AetherEngine

struct DeinterlaceConfigOptionsTests {
    @Test("LoadOptions defaults to auto hardware, field rate")
    func defaults() {
        let o = LoadOptions()
        #expect(o.deinterlaceMode == .auto)
        #expect(o.deinterlaceFieldRate == .field)
        #expect(!o.deinterlaceDecomb)
        #expect(o.teletextPage == nil)  // Phase-1 field still present
    }

    @Test("deinterlace options are settable and Equatable")
    func settable() {
        let a = LoadOptions(deinterlaceMode: .software, deinterlaceFieldRate: .frame)
        #expect(a.deinterlaceMode == .software)
        #expect(a.deinterlaceFieldRate == .frame)
        #expect(a != LoadOptions())
    }

    @Test("AE#1230: decomb goes first only when asked for, linked and not under inverse telecine")
    func decombCandidates() {
        let linked = ["bwdif_videotoolbox", "yadif_videotoolbox"]
        let decomb = DeinterlaceFilter.decombFilterName
        #expect(DeinterlaceFilter.hardwareCandidates(decomb: false, inverseTelecine: false, decombLinked: true,
                                                     linked: linked, failed: []) == linked)
        #expect(DeinterlaceFilter.hardwareCandidates(decomb: true, inverseTelecine: false, decombLinked: true,
                                                     linked: linked, failed: []) == [decomb] + linked)
        // After fieldmatch there is nothing left to weave, so inverse telecine keeps bwdif_videotoolbox.
        #expect(DeinterlaceFilter.hardwareCandidates(decomb: true, inverseTelecine: true, decombLinked: true,
                                                     linked: linked, failed: []) == linked)
        // A build without the filter plays as before.
        #expect(DeinterlaceFilter.hardwareCandidates(decomb: true, inverseTelecine: false, decombLinked: false,
                                                     linked: linked, failed: []) == linked)
        // One that failed hands over to bwdif_videotoolbox.
        #expect(DeinterlaceFilter.hardwareCandidates(decomb: true, inverseTelecine: false, decombLinked: true,
                                                     linked: linked, failed: [decomb]) == linked)
    }

    @Test("AE#1230: deinterlaceDecomb is settable and reaches Equatable")
    func decombSettable() {
        let a = LoadOptions(deinterlaceDecomb: true)
        #expect(a.deinterlaceDecomb)
        #expect(a != LoadOptions())
    }
}
