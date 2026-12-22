import Testing
@testable import AetherEngine

// CEA-708 packets arrive two bytes per cc_data triplet, split over several pictures. The assembler
// puts them back together before the decoder sees a byte.
@Suite("DTVCC packet assembly from cc_data triplets", .timeLimit(.minutes(3)))
struct DTVCCPacketAssemblerTests {

    private typealias Bytes = CEA708TestBytes

    /// Push every triplet and collect the packets that complete.
    private func assemble(_ assembler: inout DTVCCPacketAssembler,
                          _ triplets: [CCDataParser.CCTriplet]) -> [DTVCCPacketAssembler.Packet] {
        triplets.compactMap { assembler.push(type: $0.type, $0.data0, $0.data1) }
    }

    @Test("A packet completes on the triplet that brings its announced size")
    func completesOnSize() {
        var assembler = DTVCCPacketAssembler()
        let data = Bytes.serviceBlock(1, Bytes.text("HELLO"))             // 6 bytes, padded to 7
        let triplets = Bytes.triplets(forPacket: Bytes.packet(sequence: 0, data))
        #expect(triplets.count == 4)
        for triplet in triplets.dropLast() {
            #expect(assembler.push(type: triplet.type, triplet.data0, triplet.data1) == nil)
        }
        let last = triplets[3]
        let packet = assembler.push(type: last.type, last.data0, last.data1)
        #expect(packet == .init(data: data + [0x00], afterSequenceBreak: false))
    }

    @Test("Size code 0 announces 127 bytes")
    func sizeCodeZero() {
        #expect(DTVCCPacketAssembler.dataSize(sizeCode: 0) == 127)
        #expect(DTVCCPacketAssembler.dataSize(sizeCode: 1) == 1)
        #expect(DTVCCPacketAssembler.dataSize(sizeCode: 63) == 125)
        var assembler = DTVCCPacketAssembler()
        let data = [UInt8](repeating: 0x00, count: 127)
        let packets = assemble(&assembler, Bytes.triplets(forPacket: Bytes.packet(sequence: 0, data)))
        #expect(packets.map(\.data.count) == [127])
    }

    @Test("Data triplets before the first packet start are ignored")
    func dataBeforeStart() {
        var assembler = DTVCCPacketAssembler()
        #expect(assembler.push(type: 2, 0x41, 0x42) == nil)
        let packets = assemble(&assembler, Bytes.triplets(forPacket: Bytes.packet(sequence: 0, [0x21, 0x41])))
        #expect(packets.map(\.data) == [[0x21, 0x41, 0x00]])
    }

    @Test("A new start drops a packet whose tail never arrived, and the next packet follows a break")
    func startDropsOpenPacket() {
        var assembler = DTVCCPacketAssembler()
        let long = Bytes.triplets(forPacket: Bytes.packet(sequence: 0, Bytes.serviceBlock(1, Bytes.text("LOST TAIL"))))
        #expect(assemble(&assembler, Array(long.dropLast(2))).isEmpty)
        // The sequence number follows on, but the dropped packet's commands are lost all the same.
        let next = Bytes.triplets(forPacket: Bytes.packet(sequence: 1, Bytes.serviceBlock(1, Bytes.text("OK"))))
        let packets = assemble(&assembler, next)
        #expect(packets.map(\.data) == [Bytes.serviceBlock(1, Bytes.text("OK"))])
        #expect(packets.map(\.afterSequenceBreak) == [true])
        // The break is over with that packet.
        let third = Bytes.triplets(forPacket: Bytes.packet(sequence: 2, Bytes.serviceBlock(1, Bytes.text("FINE"))))
        #expect(assemble(&assembler, third).map(\.afterSequenceBreak) == [false])
    }

    @Test("Sequence numbers that follow on, including 3 to 0, are not a break")
    func sequenceWraps() {
        var assembler = DTVCCPacketAssembler()
        var packets: [DTVCCPacketAssembler.Packet] = []
        for sequence in 0..<6 {
            packets += assemble(&assembler, Bytes.triplets(forPacket: Bytes.packet(sequence: sequence, [0x21, 0x41])))
        }
        #expect(packets.count == 6)
        #expect(packets.allSatisfy { !$0.afterSequenceBreak })
    }

    @Test("A skipped sequence number marks the packet that follows the gap")
    func sequenceBreak() {
        var assembler = DTVCCPacketAssembler()
        var packets: [DTVCCPacketAssembler.Packet] = []
        for sequence in [0, 1, 3, 0] {
            packets += assemble(&assembler, Bytes.triplets(forPacket: Bytes.packet(sequence: sequence, [0x21, 0x41])))
        }
        #expect(packets.map(\.afterSequenceBreak) == [false, false, true, false])
    }

    @Test("Reset forgets the open packet and the sequence")
    func reset() {
        var assembler = DTVCCPacketAssembler()
        let first = Bytes.triplets(forPacket: Bytes.packet(sequence: 0, Bytes.serviceBlock(1, Bytes.text("ABCDE"))))
        #expect(assemble(&assembler, Array(first.dropLast())).isEmpty)
        assembler.reset()
        #expect(assembler.push(type: 2, 0x41, 0x42) == nil)   // the old packet's tail has nowhere to go
        // Sequence 2 after 0 would be a break; after a reset there is nothing to break from.
        let packets = assemble(&assembler, Bytes.triplets(forPacket: Bytes.packet(sequence: 2, [0x21, 0x41])))
        #expect(packets.map(\.afterSequenceBreak) == [false])
    }
}
