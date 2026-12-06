import Foundation
#if canImport(Network)
import Network
#endif

/// Observes Wi-Fi / Cellular / VPN reachability transitions using Apple's `NWPathMonitor`
/// (inspired by Hermex `NetworkPathMonitor`) so WebSocket reconnects instantaneously when
/// switching networks instead of sitting idle in exponential backoff.
@MainActor
public final class HCNetworkPathMonitor {
    public static let shared = HCNetworkPathMonitor()

    public private(set) var isSatisfied: Bool = true
    public private(set) var interfaceDescription: String = "在线"
    private var started = false
    private var hasObservedInitialPath = false
    private var onPathRestored: (@MainActor () -> Void)?

    #if canImport(Network)
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "io.happyclaw.network-path-monitor", qos: .utility)
    #endif

    private init() {}

    /// The first update after `start` only reports the current path. Treating it as a
    /// restoration would cycle a socket that is still bootstrapping and consume the
    /// foreground-refresh throttle, swallowing a genuine resume moments later.
    nonisolated static func shouldNotifyRestored(isInitialPath: Bool, satisfied: Bool) -> Bool {
        satisfied && !isInitialPath
    }

    public func start(onRestored: @escaping @MainActor () -> Void) {
        self.onPathRestored = onRestored
        guard !started else { return }
        started = true
        #if canImport(Network)
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let iface: String
            if !satisfied {
                iface = "离线"
            } else if path.usesInterfaceType(.wifi) {
                iface = "Wi-Fi"
            } else if path.usesInterfaceType(.cellular) {
                iface = "蜂窝网络"
            } else if path.usesInterfaceType(.wiredEthernet) {
                iface = "有线网络"
            } else {
                iface = "在线"
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previousIface = self.interfaceDescription
                let wasSatisfied = self.isSatisfied
                let isInitialPath = !self.hasObservedInitialPath
                self.hasObservedInitialPath = true
                self.isSatisfied = satisfied
                self.interfaceDescription = iface

                if previousIface != iface || wasSatisfied != satisfied {
                    HCDiagnosticsLog.shared.record(
                        category: .network,
                        level: satisfied ? .info : .warning,
                        title: satisfied ? "网络就绪（\(iface)）" : "网络连接中断",
                        detail: previousIface != iface ? "切换自 \(previousIface)" : nil
                    )
                    if Self.shouldNotifyRestored(isInitialPath: isInitialPath, satisfied: satisfied) {
                        self.onPathRestored?()
                    }
                }
            }
        }
        monitor.start(queue: queue)
        #endif
    }
}
