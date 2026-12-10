import Foundation
import HappyClawCore
import HappyClawSession
#if canImport(UIKit)
import UIKit
#endif

/// 应用级生命周期观察：内存告警时丢掉可重取的缓存；退后台时申请后台时间，等磁盘缓存队列写完。
@MainActor
final class HCAppLifecycleObservers {
    nonisolated(unsafe) private var tokens: [any NSObjectProtocol] = []

    init(onMemoryWarning: @escaping @MainActor () -> Void) {
        #if canImport(UIKit)
        let center = NotificationCenter.default
        tokens.append(center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { onMemoryWarning() }
        })
        // `handleAppDidEnterBackground` 只把写入排进 `HCStateCache` 的串行队列；进程被挂起前要等它写完。
        tokens.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { Self.holdBackgroundTimeUntilStateCacheDrains() }
        })
        #endif
    }

    deinit {
        for token in tokens { NotificationCenter.default.removeObserver(token) }
    }

    private static func holdBackgroundTimeUntilStateCacheDrains() {
        #if canImport(UIKit)
        let task = BackgroundTimeGrant()
        task.id = UIApplication.shared.beginBackgroundTask(withName: "flush-state-cache") {
            MainActor.assumeIsolated { task.end() }
        }
        guard task.id != .invalid else { return }
        Task {
            await OffMainWork.run(priority: .utility) { HCStateCache.flush() }
            task.end()
        }
        #endif
    }
}

#if canImport(UIKit)
@MainActor
private final class BackgroundTimeGrant {
    var id = UIBackgroundTaskIdentifier.invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
#endif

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
}

/// Upper bounds for refetchable caches (RFC-0003 P1-8). Hitting a bound drops entries of sessions
/// that no window shows, down to three quarters of the bound, so trimming runs rarely; entries of
/// visible sessions are never dropped by the bound.
enum HCCacheBounds {
    static let turnTraces = 400
    static let fileListings = 64
    static let autocompleteRoots = 32

    /// Keys to drop from `keys` so that at most `target` remain, never choosing a protected key.
    /// Candidates are taken oldest first along `insertionOrder` (keys missing from it, which should
    /// not happen, go first); dictionary order is arbitrary and would evict fresh entries.
    static func evictions<K: Hashable>(
        _ keys: some Collection<K>, insertionOrder: [K] = [], target: Int, isProtected: (K) -> Bool
    ) -> [K] {
        let excess = keys.count - target
        guard excess > 0 else { return [] }
        let present = Set(keys)
        let ordered = Set(insertionOrder)
        let candidates = keys.filter { !ordered.contains($0) } + insertionOrder.filter { present.contains($0) }
        return Array(candidates.lazy.filter { !isProtected($0) }.prefix(excess))
    }

    /// `insertionOrder` with keys newly added between `old` and `new` appended and removed keys
    /// dropped. Costs O(n) per write with n bounded by the cache limit.
    static func updatedInsertionOrder<K: Hashable, V>(_ order: [K], old: [K: V], new: [K: V]) -> [K] {
        var next = order.filter { new[$0] != nil }
        for key in new.keys where old[key] == nil { next.append(key) }
        return next
    }

    /// Turn-trace cache keys are `namespace::chatJid::turnId`. A trace belongs to a visible session
    /// when its chat JID is that session's key or the workspace JID the session lives under.
    static func isTraceKey(_ key: String, visibleIn visible: Set<String>) -> Bool {
        let parts = key.components(separatedBy: "::")
        guard parts.count >= 3 else { return false }
        // The namespace embeds the server URL (an IPv6 host can contain `::`); chat JIDs and turn
        // ids never do, so take the segment before the last.
        let chatJid = parts[parts.count - 2]
        return visible.contains { $0 == chatJid || $0.hasPrefix(chatJid + "#agent:") }
    }
}

extension HCSharedAppData {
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
