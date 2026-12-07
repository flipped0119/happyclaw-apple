import Foundation

/// Account-scoped tasks. Keyed tasks (`set`) replace each other; `run` adds an unkeyed task that
/// removes itself when it finishes. `close()` cancels everything and refuses new work, which is what
/// ending the owning session does.
@MainActor
final class AccountTaskSet {
    private var tasks: [String: Task<Void, Never>] = [:]
    private(set) var isClosed = false

    var isEmpty: Bool { tasks.isEmpty }

    /// Stores `task` under `key`, cancelling the previous task under that key (unless it is the same
    /// task). Passing `nil` cancels and removes the key.
    func set(_ key: String, _ task: Task<Void, Never>?) {
        if let previous = tasks[key], previous != task { previous.cancel() }
        tasks[key] = task
    }

    /// Starts `operation` as a task owned by this set, so ending the session cancels it. Once the set
    /// is closed nothing is registered and the returned task is already cancelled.
    @discardableResult
    func run(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        guard !isClosed else {
            let task = Task<Void, Never> {}
            task.cancel()
            return task
        }
        let key = "run." + UUID().uuidString
        // Registered before the body can start: both run on the main actor.
        let task = Task { @MainActor [weak self] in
            await operation()
            self?.tasks.removeValue(forKey: key)
        }
        tasks[key] = task
        return task
    }

    func cancel(_ key: String) {
        tasks.removeValue(forKey: key)?.cancel()
    }

    func cancelAll() {
        let all = tasks.values
        tasks.removeAll()
        all.forEach { $0.cancel() }
    }

    /// Cancels everything and makes later `run` calls no-ops.
    func close() {
        isClosed = true
        cancelAll()
    }
}
