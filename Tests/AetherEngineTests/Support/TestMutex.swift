import Foundation

/// The part of `Synchronization.Mutex` the tests use, on an `NSLock`.
///
/// `Synchronization.Mutex` needs macOS 15 / iOS 18, and the test target builds at the package's
/// floor (macOS 14.4, iOS / tvOS 17.4). Declared in this module, it wins over the imported one, so
/// a test writes `Mutex(…)` and `withLock` as before.
final class Mutex<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
