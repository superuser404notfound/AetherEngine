import Testing
@testable import AetherEngine

struct InitSegmentBoxesWalkTests {

    @Test("A largesize near Int64.max ends the walk instead of trapping", .timeLimit(.minutes(3)))
    func hugeLargesizeStopsTheWalk() {
        let free = Array("free".utf8)
        let bytes: [UInt8] = [0, 0, 0, 8] + free
            + [0, 0, 0, 1] + free + [0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        let boxes = InitSegmentBoxes.children(bytes, from: 0, to: bytes.count)
        #expect(boxes.map(\.type) == ["free"])
    }
}
