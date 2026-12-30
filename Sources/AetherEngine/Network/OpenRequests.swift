import Foundation

/// The network requests of one source that have started and not ended yet.
///
/// Cancelling a `URLSessionTask` only asks for its end, so a source whose `close()` returned can still be connected.
/// A request counts from its start until URLSession reports the end, which reaches its delegate also when the reader
/// that started it is gone. The delegate therefore holds the `Request`, and the `Request` holds this object.
final class OpenRequests: @unchecked Sendable {
    /// One started request. Ends once, at the latest when its last holder lets go of it.
    final class Request: @unchecked Sendable {
        private let owner: OpenRequests
        private let lock = NSLock()
        private var ended = false

        fileprivate init(_ owner: OpenRequests) { self.owner = owner }

        func end() {
            let first = lock.withLock {
                defer { ended = true }
                return !ended
            }
            if first { owner.requestEnded() }
        }

        deinit { end() }
    }

    private let lock = NSLock()
    private var count = 0
    private var waiting: [@Sendable () -> Void] = []
    /// Test seam: takes over the report of an end, so a test can deliver it late.
    var endReportForTesting: (@Sendable (_ report: @escaping @Sendable () -> Void) -> Void)?

    var isEmpty: Bool { lock.withLock { count == 0 } }

    func begin() -> Request {
        lock.withLock { count += 1 }
        return Request(self)
    }

    /// Runs `action` once, as soon as no request is open: right away, or on the thread that reports the last end.
    func whenAllEnded(_ action: @escaping @Sendable () -> Void) {
        let none = lock.withLock {
            if count > 0 { waiting.append(action) }
            return count == 0
        }
        if none { action() }
    }

    private func requestEnded() {
        if let endReportForTesting { endReportForTesting { [self] in countDown() } } else { countDown() }
    }

    private func countDown() {
        let actions = lock.withLock { () -> [@Sendable () -> Void] in
            count -= 1
            guard count == 0 else { return [] }
            defer { waiting = [] }
            return waiting
        }
        for action in actions { action() }
    }
}
