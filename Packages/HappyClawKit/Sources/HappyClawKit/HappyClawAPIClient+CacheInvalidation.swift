import Foundation

/// Lock-protected queue of pending cache-invalidation mutation paths so synchronous `@MainActor`
/// WebSocket projection can invalidate cached and coalesced GETs without an async race window.
final class PendingCacheInvalidationQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    private var pathSet: Set<String> = []

    func enqueue(_ path: String) {
        lock.lock()
        if pathSet.insert(path).inserted {
            paths.append(path)
        }
        lock.unlock()
    }

    func drain() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard !paths.isEmpty else { return [] }
        let drained = paths
        paths.removeAll(keepingCapacity: true)
        pathSet.removeAll(keepingCapacity: true)
        return drained
    }
}

extension HappyClawAPIClient {
    /// Synchronously marks `path` for cache and in-flight GET invalidation before the next request
    /// reads `responseCache`, joins `inFlightGets`, or commits a finished response to cache.
    public nonisolated func invalidateResponseCacheSoon(forMutationPath path: String) {
        pendingCacheInvalidations.enqueue(path)
    }

    func drainPendingCacheInvalidations() {
        for path in pendingCacheInvalidations.drain() {
            invalidateResponseCache(forMutationPath: path)
        }
    }
}
