import Foundation

/// Account-scoped tasks keyed by name. Replacing or cancelling a key cancels the task stored under
/// it; `cancelAll()` cancels everything, e.g. when the owning session is retired.
@MainActor
final class AccountTaskSet {
    private var tasks: [String: Task<Void, Never>] = [:]

    var isEmpty: Bool { tasks.isEmpty }

    /// Stores `task` under `key`, cancelling the previous task under that key (unless it is the same
    /// task). Passing `nil` cancels and removes the key.
    func set(_ key: String, _ task: Task<Void, Never>?) {
        if let previous = tasks[key], previous != task { previous.cancel() }
        tasks[key] = task
    }

    func cancel(_ key: String) {
        tasks.removeValue(forKey: key)?.cancel()
    }

    func cancelAll() {
        let all = tasks.values
        tasks.removeAll()
        all.forEach { $0.cancel() }
    }
}
