import Foundation

extension AetherEngine {

    /// The shortest wait a host accepts for one detour block before the reader re-anchors its
    /// streaming connection instead.
    ///
    /// A detour block is a second request beside the pump's. Against an origin that answers a block
    /// it already holds at once, and fetches anything else over the single upstream connection the
    /// pump's own range is flowing on, that request can only wait: it rode the whole 4 s budget and
    /// then the reconnect served in milliseconds. A host that fronts every source with such an origin
    /// (a local proxy with one provider connection) names a budget a held block meets and nothing
    /// else does. nil restores the engine's own budget. Process-wide, read at each block fetch.
    public nonisolated static func setSourceDetourBlockBudget(seconds: TimeInterval?) {
        AVIOReader.hostDetourBlockBudgetSeconds = AVIOReader.hostDetourBlockBudget(requested: seconds)
    }
}
