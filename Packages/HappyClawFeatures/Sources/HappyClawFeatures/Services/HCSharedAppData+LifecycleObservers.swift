import Foundation
import HappyClawCore
import HappyClawFeatureSupport

extension HCSharedAppData {
    func installLifecycleObservers() {
        guard lifecycleObservers == nil else { return }
        lifecycleObservers = HCAppLifecycleObservers { [weak self] in self?.purgeRefetchableCaches() }
    }

    /// 只丢能按需重取的：文件列表、不可见会话的 @ 补全根目录与回合轨迹。
    /// 消息不丢：它们带分页和未发送状态，重取会改变用户正在看的内容。
    func purgeRefetchableCaches() {
        let visible = resume.sceneRegistry?.visibleSessionKeys ?? []
        if !fileListingCache.isEmpty { fileListingCache = [:] }
        let completions = autocompleteRootFilesBySessionKey.filter { visible.contains($0.key) }
        if completions.count != autocompleteRootFilesBySessionKey.count { autocompleteRootFilesBySessionKey = completions }
        let traces = turnTracesByKey.filter { HCCacheBounds.isTraceKey($0.key, visibleIn: visible) }
        if traces.count != turnTracesByKey.count { turnTracesByKey = traces }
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
