import Foundation

/// Bounded, thread-safe memoization for immutable text parsing results.
final class TextMemo<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Value] = [:]
    private var order: [String] = []
    func value(for source: String, build: () -> Value) -> Value {
        lock.lock(); defer { lock.unlock() }
        if let value = values[source] { return value }
        let value = build()
        // Avoid retaining very large previews and bound total retained source size.
        if source.utf8.count <= 256_000 {
            if order.count >= 24 { values[order.removeFirst()] = nil }
            order.append(source); values[source] = value
        }
        return value
    }
}
