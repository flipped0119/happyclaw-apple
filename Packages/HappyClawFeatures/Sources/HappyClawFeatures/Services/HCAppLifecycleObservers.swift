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
        let traces = turnTracesByKey.filter { entry in visible.contains { entry.key.contains("::\($0)::") } }
        if traces.count != turnTracesByKey.count { turnTracesByKey = traces }
    }
}
