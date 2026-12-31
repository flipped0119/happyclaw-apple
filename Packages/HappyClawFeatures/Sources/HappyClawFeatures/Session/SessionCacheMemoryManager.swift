import Foundation
import HappyClawCore

/// Manages bounded LRU eviction and memory-warning pruning for in-memory session caches
/// without adding stored properties or lines to frozen `AppStore` / `HCSharedAppData`.
@MainActor
enum SessionCacheMemoryManager {
    private final class WeakBox {
        weak var value: HCSharedAppData?
        init(_ value: HCSharedAppData) { self.value = value }
    }

    private struct Tracker {
        let box: WeakBox
        var messageSessionOrder: [String] = []
        var pendingPersistSessionKeys: Set<String> = []
        var onEvict: (([String]) -> Void)?
    }

    private static var trackers: [ObjectIdentifier: Tracker] = [:]

    static func markPersistPending(_ sessionKey: String, in sharedData: HCSharedAppData) {
        pruneDeallocatedTrackers()
        let id = ObjectIdentifier(sharedData)
        var tracker = trackers[id] ?? Tracker(box: WeakBox(sharedData))
        tracker.pendingPersistSessionKeys.insert(sessionKey)
        trackers[id] = tracker
    }

    static func clearPersistPending(_ sessionKey: String, in sharedData: HCSharedAppData) {
        let id = ObjectIdentifier(sharedData)
        guard var tracker = trackers[id] else { return }
        tracker.pendingPersistSessionKeys.remove(sessionKey)
        trackers[id] = tracker
    }

    /// Computes session keys whose in-memory messages must never be evicted:
    /// selected in any registered scene (including backgrounded scenes so returning offline never
    /// shows an empty chat), currently streaming/stopping/waiting, owning pending outbox sends,
    /// or waiting for a scheduled disk-cache write to flush.
    static func protectedMessageSessionKeys(in sharedData: HCSharedAppData) -> Set<String> {
        var protected = sharedData.resume.sceneRegistry?.allRegisteredSessionKeys ?? []
        protected.formUnion(sharedData.streamingSessionKeys)
        protected.formUnion(sharedData.stoppingSessionKeys)
        protected.formUnion(sharedData.sendingSessionKeys)
        protected.formUnion(sharedData.stagingSessionKeys)
        protected.formUnion(sharedData.waitingQuestionSessionKeys)
        if let pending = trackers[ObjectIdentifier(sharedData)]?.pendingPersistSessionKeys {
            protected.formUnion(pending)
        }
        for item in sharedData.pendingOutgoing.values {
            protected.insert(item.sessionKey)
        }
        // Keep cleared/empty authoritative buffers pinned so stale disk snapshots cannot resurrect deleted rows.
        for (key, rows) in sharedData.messagesBySessionKey where rows.isEmpty {
            protected.insert(key)
        }
        return protected
    }

    /// Touches `sessionKey` as most-recently-used and trims inactive cached sessions when
    /// `messagesBySessionKey` exceeds `limit`.
    @discardableResult
    static func recordMessageSessionAccess(
        _ sessionKey: String,
        in sharedData: HCSharedAppData,
        limit: Int = HCCacheBounds.messageSessions,
        target: Int = HCCacheBounds.messageSessionsTrimTarget,
        onEvict: (([String]) -> Void)? = nil
    ) -> [String] {
        pruneDeallocatedTrackers()
        let id = ObjectIdentifier(sharedData)
        var tracker = trackers[id] ?? Tracker(box: WeakBox(sharedData))
        if let onEvict {
            tracker.onEvict = onEvict
        }
        tracker.messageSessionOrder = HCCacheBounds.touchLRU(sessionKey, in: tracker.messageSessionOrder)
        let protected = protectedMessageSessionKeys(in: sharedData)
        let evictKeys = HCCacheBounds.lruEvictions(
            sharedData.messagesBySessionKey.keys,
            accessOrder: tracker.messageSessionOrder,
            limit: limit,
            target: target,
            isProtected: { protected.contains($0) }
        )
        if !evictKeys.isEmpty {
            applyEvictions(evictKeys, to: sharedData, order: &tracker.messageSessionOrder, onEvict: tracker.onEvict)
        }
        trackers[id] = tracker
        return evictKeys
    }

    /// Releases all refetchable caches plus inactive, non-protected session message buffers on memory warning.
    @discardableResult
    static func purgeRefetchableCaches(in sharedData: HCSharedAppData) -> [String] {
        pruneDeallocatedTrackers()
        let visible = sharedData.resume.sceneRegistry?.visibleSessionKeys ?? []
        if !sharedData.fileListingCache.isEmpty { sharedData.fileListingCache = [:] }
        let completions = sharedData.autocompleteRootFilesBySessionKey.filter { visible.contains($0.key) }
        if completions.count != sharedData.autocompleteRootFilesBySessionKey.count {
            sharedData.autocompleteRootFilesBySessionKey = completions
        }
        let traces = sharedData.turnTracesByKey.filter { HCCacheBounds.isTraceKey($0.key, visibleIn: visible) }
        if traces.count != sharedData.turnTracesByKey.count {
            sharedData.turnTracesByKey = traces
        }

        let protected = protectedMessageSessionKeys(in: sharedData)
        let droppedMessages = HCCacheBounds.memoryWarningEvictions(
            sharedData.messagesBySessionKey.keys,
            isProtected: { protected.contains($0) }
        )
        if !droppedMessages.isEmpty {
            let id = ObjectIdentifier(sharedData)
            var tracker = trackers[id] ?? Tracker(box: WeakBox(sharedData))
            applyEvictions(droppedMessages, to: sharedData, order: &tracker.messageSessionOrder, onEvict: tracker.onEvict)
            trackers[id] = tracker
        }
        return droppedMessages
    }

    static func reset(for sharedData: HCSharedAppData) {
        trackers.removeValue(forKey: ObjectIdentifier(sharedData))
    }

    private static func applyEvictions(
        _ keys: [String],
        to sharedData: HCSharedAppData,
        order: inout [String],
        onEvict: (([String]) -> Void)?
    ) {
        let keySet = Set(keys)
        var nextMessages = sharedData.messagesBySessionKey
        var nextHasMore = sharedData.hasMoreMessagesBySessionKey
        for key in keys {
            nextMessages.removeValue(forKey: key)
            nextHasMore.removeValue(forKey: key)
            sharedData.threadLedger.markMemoryEvicted(key)
        }
        sharedData.messagesBySessionKey = nextMessages
        sharedData.hasMoreMessagesBySessionKey = nextHasMore
        order.removeAll { keySet.contains($0) }
        onEvict?(keys)
    }

    private static func pruneDeallocatedTrackers() {
        trackers = trackers.filter { $0.value.box.value != nil }
    }
}
