import Foundation
import HappyClawCore
import HappyClawFeatureSupport

extension HCSharedAppData {
    func installLifecycleObservers() {
        guard lifecycleObservers == nil else { return }
        lifecycleObservers = HCAppLifecycleObservers { [weak self] in self?.purgeRefetchableCaches() }
    }

    /// 内存告警时丢弃可重取缓存与非活跃、无待发消息的会话热缓存；可见/流式/有待发消息的会话不丢。
    func purgeRefetchableCaches() {
        _ = SessionCacheMemoryManager.purgeRefetchableCaches(in: self)
    }

    private var visibleSessionKeysForTrim: Set<String> { resume.sceneRegistry?.visibleSessionKeys ?? [] }

    func trimTurnTraces() {
        let visible = visibleSessionKeysForTrim
        let drop = HCCacheBounds.evictions(
            turnTracesByKey.keys, insertionOrder: turnTraceInsertionOrder, target: HCCacheBounds.turnTraces * 3 / 4
        ) { HCCacheBounds.isTraceKey($0, visibleIn: visible) }
        guard !drop.isEmpty else { return }
        var next = turnTracesByKey
        for key in drop { next[key] = nil }
        turnTracesByKey = next
    }

    func trimFileListings() {
        let drop = HCCacheBounds.evictions(fileListingCache.keys, insertionOrder: fileListingInsertionOrder, target: HCCacheBounds.fileListings * 3 / 4) { _ in false }
        guard !drop.isEmpty else { return }
        var next = fileListingCache
        for key in drop { next[key] = nil }
        fileListingCache = next
    }

    func trimAutocompleteRoots() {
        let visible = visibleSessionKeysForTrim
        let drop = HCCacheBounds.evictions(autocompleteRootFilesBySessionKey.keys, insertionOrder: autocompleteRootInsertionOrder, target: HCCacheBounds.autocompleteRoots * 3 / 4) { visible.contains($0) }
        guard !drop.isEmpty else { return }
        var next = autocompleteRootFilesBySessionKey
        for key in drop { next[key] = nil }
        autocompleteRootFilesBySessionKey = next
    }
}
