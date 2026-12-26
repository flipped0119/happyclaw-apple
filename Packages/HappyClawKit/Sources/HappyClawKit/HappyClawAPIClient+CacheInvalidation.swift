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

    static func resolveAuthoritativeBundledWorkspaces(
        bundledSessions: [String: [SessionInfo]]?,
        droppedCounts: [String: Int],
        pages: [String: BundledSessionPage]?
    ) -> Set<String> {
        guard let bundledSessions else { return [] }
        var authoritative: Set<String> = []
        for (jid, sessions) in bundledSessions where (droppedCounts[jid] ?? 1) == 0 {
            let hasValidUniqueIds = Set(sessions.map(\.id)).count == sessions.count
                && sessions.allSatisfy { !$0.id.isEmpty }
            guard hasValidUniqueIds else { continue }
            if let page = pages?[jid] {
                let consistentTotal = page.total >= 0
                    && (page.hasMore ? page.total >= sessions.count : page.total == sessions.count)
                if consistentTotal { authoritative.insert(jid) }
            } else {
                authoritative.insert(jid)
            }
        }
        return authoritative
    }

    static func makeSessionsPage(
        raw: ResilientArray<SessionInfo>?,
        total: Int?,
        hasMoreFlag: Bool?,
        offset: Int?,
        nextCursor: String? = nil,
        usedCursor: Bool = false
    ) -> SessionsPage {
        let resilient = raw ?? ResilientArray()
        let items = SessionOrdering.sort(resilient.elements)
        let baseOffset = offset ?? 0
        let reportedTotal = total ?? (baseOffset + items.count)
        let hasMore = hasMoreFlag ?? (reportedTotal > baseOffset + items.count)
        let hasValidUniqueIds = Set(items.map(\.id)).count == items.count
            && items.allSatisfy { !$0.id.isEmpty }
        let consistentTotal: Bool = if let explicitTotal = total {
            explicitTotal >= 0 && (hasMore || usedCursor ? explicitTotal >= baseOffset + items.count : explicitTotal == baseOffset + items.count)
        } else {
            true
        }
        let authoritative = raw != nil
            && resilient.droppedCount == 0
            && hasValidUniqueIds
            && consistentTotal
        return SessionsPage(
            sessions: items,
            total: max(0, reportedTotal),
            hasMore: hasMore,
            isAuthoritativeSnapshot: authoritative,
            nextCursor: nextCursor
        )
    }
}
