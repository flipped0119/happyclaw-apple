import Foundation

/// Upper bounds for refetchable caches (RFC-0003 P1-8). Hitting a bound drops entries of sessions
/// that no window shows, down to three quarters of the bound, so trimming runs rarely; entries of
/// visible sessions are never dropped by the bound.
public enum HCCacheBounds {
    public static let turnTraces = 400
    public static let fileListings = 64
    public static let autocompleteRoots = 32

    /// Keys to drop from `keys` so that at most `target` remain, never choosing a protected key.
    /// Candidates are taken oldest first along `insertionOrder` (keys missing from it, which should
    /// not happen, go first); dictionary order is arbitrary and would evict fresh entries.
    public static func evictions<K: Hashable>(
        _ keys: some Collection<K>, insertionOrder: [K] = [], target: Int, isProtected: (K) -> Bool
    ) -> [K] {
        let excess = keys.count - target
        guard excess > 0 else { return [] }
        let present = Set(keys)
        let ordered = Set(insertionOrder)
        let candidates = keys.filter { !ordered.contains($0) } + insertionOrder.filter { present.contains($0) }
        return Array(candidates.filter { !isProtected($0) }.prefix(excess))
    }

    /// `insertionOrder` with keys newly added between `old` and `new` appended and removed keys
    /// dropped. Costs O(n) per write with n bounded by the cache limit.
    public static func updatedInsertionOrder<K: Hashable, V>(_ order: [K], old: [K: V], new: [K: V]) -> [K] {
        var next = order.filter { new[$0] != nil }
        for key in new.keys where old[key] == nil { next.append(key) }
        return next
    }

    /// Turn-trace cache keys are `namespace::chatJid::turnId`. A trace belongs to a visible session
    /// when its chat JID is that session's key or the workspace JID the session lives under.
    public static func isTraceKey(_ key: String, visibleIn visible: Set<String>) -> Bool {
        let parts = key.components(separatedBy: "::")
        guard parts.count >= 3 else { return false }
        // The namespace embeds the server URL (an IPv6 host can contain `::`); chat JIDs and turn
        // ids never do, so take the segment before the last.
        let chatJid = parts[parts.count - 2]
        return visible.contains { $0 == chatJid || $0.hasPrefix(chatJid + "#agent:") }
    }
}
