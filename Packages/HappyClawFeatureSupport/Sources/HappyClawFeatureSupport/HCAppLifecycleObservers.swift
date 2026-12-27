import Foundation
import HappyClawCore
import HappyClawSession
#if canImport(UIKit)
import UIKit
#endif

/// 应用级生命周期观察：内存告警时丢掉可重取的缓存；退后台时申请后台时间，等磁盘缓存队列写完。
@MainActor
public final class HCAppLifecycleObservers {
    nonisolated(unsafe) private var tokens: [any NSObjectProtocol] = []

    public init(onMemoryWarning: @escaping @MainActor () -> Void) {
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
