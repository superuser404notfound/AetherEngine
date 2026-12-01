import Foundation

extension Array {
    /// Sorted by start time, cues that start together kept in the order they are in the array (the order they
    /// were added, which is the source's). Swift doesn't document `sorted` as stable, so the tie is broken
    /// explicitly by position: `docs/api.md` promises hosts that same-start cues keep the source's order.
    func sortedByStart(_ start: (Element) -> Double) -> [Element] {
        enumerated()
            .sorted { (start($0.element), $0.offset) < (start($1.element), $1.offset) }
            .map(\.element)
    }
}
