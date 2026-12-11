import Foundation

/// The operations `SoftwarePacketReadAhead` needs from its packet store. `SoftwarePacketDiskFIFO`
/// keeps the records in session files; `SoftwarePacketMemoryFIFO` keeps the same records in
/// purgeable memory, which is what tvOS uses (see there).
protocol SoftwarePacketStore: AnyObject, Sendable {
    var snapshot: SoftwarePacketDiskFIFO.Snapshot { get }
    /// Whether consumed records stay readable as history (cached seeks, published residency).
    var retainsConsumedPackets: Bool { get }
    @discardableResult func append(_ data: Data) throws -> SoftwarePacketDiskFIFO.Cursor
    func pop() throws -> Data?
    /// Appends a packet's record. The memory store writes it straight into its chunk.
    @discardableResult func append(encoding packet: SoftwareStoredPacket) throws -> SoftwarePacketDiskFIFO.Cursor
    /// Pops one record and hands `body` its bytes. The memory store lends them in place, under its
    /// lock, so `body` must not keep the pointer or call back into the store.
    func popRecord<T>(_ body: (UnsafeRawBufferPointer) throws -> T) throws -> T?
    func restore(to cursor: SoftwarePacketDiskFIFO.Cursor) throws
    func readHistory(from cursor: SoftwarePacketDiskFIFO.Cursor, visit: (Data) throws -> Bool) throws
    func trimConsumed(toByteBudget budget: Int) throws
    func reset() throws
    func close() throws
    /// Drops history the system reclaimed behind the store's back. Returns whether anything went.
    func evictPurgedHistory() -> Bool
}

extension SoftwarePacketStore {
    func evictPurgedHistory() -> Bool { false }

    @discardableResult
    func append(encoding packet: SoftwareStoredPacket) throws -> SoftwarePacketDiskFIFO.Cursor {
        try append(packet.encoded())
    }

    func popRecord<T>(_ body: (UnsafeRawBufferPointer) throws -> T) throws -> T? {
        guard let data = try pop() else { return nil }
        return try data.withUnsafeBytes(body)
    }
}

extension SoftwarePacketDiskFIFO: SoftwarePacketStore {}
