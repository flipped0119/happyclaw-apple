import Foundation

/// Structured off-main execution that runs a `@Sendable` closure on Swift's cooperative pool
/// without detaching from the caller's task tree.
///
/// Unlike `Task.detached`, awaiting `OffMainWork.run` inherits parent task cancellation and
/// priority escalation, while guaranteeing the body never executes on `@MainActor`.
public enum OffMainWork {
    private actor Executor {
        func run<T: Sendable>(_ body: @Sendable () throws -> T) throws -> T {
            try Task.checkCancellation()
            return try body()
        }

        func run<T: Sendable>(_ body: @Sendable () -> T) -> T {
            body()
        }
    }

    public static func run<T: Sendable>(_ body: @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await Executor().run(body)
    }

    public static func run<T: Sendable>(_ body: @Sendable () -> T) async -> T {
        await Executor().run(body)
    }
}

/// Structured cancellation scope owned by a single `AccountSession` (RFC-0001 §3.2 / #82).
///
/// Every account-scoped background task (WebSocket loop, sync/resync, outbox retries, debounced
/// persistence, trace prefetch) registers here. Calling `close()` / `cancelAllAndWait()`
/// synchronously marks the scope closed, cancels every tracked task and cancellation hook, and
/// awaits all owned background tasks until `activeTaskCount == 0`.
///
/// Once closed, any subsequent `spawn` / `spawnKeyed` call is rejected immediately and never runs.
@MainActor
public final class AccountTaskScope: Identifiable {
    private struct TrackedTaskContext: Sendable {
        let scopeID: UUID
        let taskID: UUID
    }

    @TaskLocal private static var currentTrackedTask: TrackedTaskContext?

    public let id: UUID

    private var tasksById: [UUID: Task<Void, Never>] = [:]
    private var keyedTaskIds: [String: UUID] = [:]
    private var cancelHooks: [UUID: @MainActor () -> Void] = [:]
    private var drainTask: Task<Void, Never>?

    public private(set) var isClosed = false

    public init(id: UUID = UUID()) {
        self.id = id
    }

    /// Number of uncompleted background tasks currently owned by this scope.
    public var activeTaskCount: Int {
        tasksById.count
    }

    /// `true` while this scope has not been closed and the current task has not been cancelled.
    public var isActive: Bool {
        !isClosed && !Task.isCancelled
    }

    /// Spawns a tracked `@MainActor` task owned by this scope.
    ///
    /// If the scope is already closed, returns an already-completed no-op task without running `operation`.
    @discardableResult
    public func spawn(
        priority: TaskPriority? = nil,
        _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        guard !isClosed else {
            return Task {}
        }
        let taskId = UUID()
        let task = Self.$currentTrackedTask.withValue(TrackedTaskContext(scopeID: id, taskID: taskId)) {
            Task(priority: priority) { @MainActor [weak self] in
                defer {
                    self?.removeTask(id: taskId)
                }
                guard !Task.isCancelled, self?.isClosed == false else { return }
                await operation()
            }
        }
        tasksById[taskId] = task
        return task
    }

    /// Spawns a tracked task under `key`, cancelling any previous task registered under the same key.
    @discardableResult
    public func spawnKeyed(
        _ key: String,
        priority: TaskPriority? = nil,
        _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        cancel(key: key)
        guard !isClosed else {
            return Task {}
        }
        let taskId = UUID()
        let task = Self.$currentTrackedTask.withValue(TrackedTaskContext(scopeID: id, taskID: taskId)) {
            Task(priority: priority) { @MainActor [weak self] in
                defer {
                    self?.removeTask(id: taskId, key: key)
                }
                guard !Task.isCancelled, self?.isClosed == false else { return }
                await operation()
            }
        }
        tasksById[taskId] = task
        keyedTaskIds[key] = taskId
        return task
    }

    /// Cancels and removes the task registered under `key`, if any.
    public func cancel(key: String) {
        guard let taskId = keyedTaskIds.removeValue(forKey: key) else { return }
        tasksById[taskId]?.cancel()
    }

    /// Cancels all keyed tasks whose key starts with `prefix`.
    public func cancelAll(withPrefix prefix: String) {
        let matching = keyedTaskIds.keys.filter { $0.hasPrefix(prefix) }
        for key in matching {
            cancel(key: key)
        }
    }

    /// Registers a synchronous cleanup/cancellation hook invoked when `cancelAll()` runs
    /// (for example, cancelling an external coordinator or non-owned in-flight handle).
    @discardableResult
    public func registerCancellationHook(_ hook: @escaping @MainActor () -> Void) -> UUID {
        if isClosed {
            hook()
            return UUID()
        }
        let token = UUID()
        cancelHooks[token] = hook
        return token
    }

    public func removeCancellationHook(_ token: UUID) {
        cancelHooks.removeValue(forKey: token)
    }

    /// Synchronously closes the scope and cancels every tracked task and cancellation hook.
    public func cancelAll() {
        isClosed = true
        let hooks = Array(cancelHooks.values)
        cancelHooks.removeAll()
        for hook in hooks {
            hook()
        }
        keyedTaskIds.removeAll()
        for task in tasksById.values {
            task.cancel()
        }
    }

    /// Idempotently closes the scope, cancels all owned tasks, and waits for them to finish.
    ///
    /// Guarantees `activeTaskCount == 0` upon return for external callers. If invoked from inside a
    /// task owned by this scope (e.g. a 401 handler running inside a spawned task), cancels the
    /// caller as well while avoiding self-await deadlock.
    public func cancelAllAndWait() async {
        let callerTaskId: UUID? = if let current = Self.currentTrackedTask, current.scopeID == id {
            current.taskID
        } else {
            nil
        }
        if callerTaskId == nil, let existing = drainTask {
            await existing.value
            return
        }
        cancelAll()
        if let callerTaskId {
            let siblings = tasksById.filter { $0.key != callerTaskId }.map(\.value)
            for item in siblings {
                item.cancel()
            }
            for item in siblings {
                await item.value
            }
            return
        }
        let task = Task { @MainActor [weak self] in
            while let self, !self.tasksById.isEmpty {
                let snapshot = Array(self.tasksById.values)
                for item in snapshot {
                    item.cancel()
                }
                for item in snapshot {
                    await item.value
                }
            }
        }
        drainTask = task
        await task.value
    }

    private func removeTask(id: UUID, key: String? = nil) {
        tasksById.removeValue(forKey: id)
        if let key, keyedTaskIds[key] == id {
            keyedTaskIds.removeValue(forKey: key)
        }
    }
}
