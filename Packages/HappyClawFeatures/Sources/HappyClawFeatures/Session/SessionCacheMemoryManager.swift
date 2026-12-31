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
    }

    private static var trackers: [ObjectIdentifier: Tracker] = [:]

    /// Computes session keys whose in-memory messages must never be evicted:
    /// visible in any window, currently streaming/stopping/waiting, or owning pending outbox sends.
    static func protectedMessageSessionKeys(in sharedData: HCSharedAppData) -> Set<String> {
        var protected = sharedData.resume.sceneRegistry?.visibleSessionKeys ?? []
        protected.formUnion(sharedData.streamingSessionKeys)
        protected.formUnion(sharedData.stoppingSessionKeys)
        protected.formUnion(sharedData.sendingSessionKeys)
        protected.formUnion(sharedData.stagingSessionKeys)
        protected.formUnion(sharedData.waitingQuestionSessionKeys)
        for item in sharedData.pendingOutgoing.values {
            protected.insert(item.sessionKey)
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
        target: Int = HCCacheBounds.messageSessionsTrimTarget
    ) -> [String] {
        pruneDeallocatedTrackers()
        let id = ObjectIdentifier(sharedData)
        var tracker = trackers[id] ?? Tracker(box: WeakBox(sharedData))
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
            applyEvictions(evictKeys, to: sharedData, order: &tracker.messageSessionOrder)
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
            applyEvictions(droppedMessages, to: sharedData, order: &tracker.messageSessionOrder)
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
        order: inout [String]
    ) {
        let keySet = Set(keys)
        var nextMessages = sharedData.messagesBySessionKey
        var nextHasMore = sharedData.hasMoreMessagesBySessionKey
        for key in keys {
            nextMessages.removeValue(forKey: key)
            nextHasMore.removeValue(forKey: key)
        }
        sharedData.messagesBySessionKey = nextMessages
        sharedData.hasMoreMessagesBySessionKey = nextHasMore
        order.removeAll { keySet.contains($0) }
    }

    private static func pruneDeallocatedTrackers() {
        trackers = trackers.filter { $0.value.box.value != nil }
    }
}
