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
    private var onInterfaceChanged: (@MainActor () -> Void)?
    /// Interface type plus the first interface's name, so Wi-Fi → another Wi-Fi (en0 → en1) or a VPN counts too.
    private var interfaceKey = ""
    private var pendingInterfaceChange: Task<Void, Never>?
    private var lastInterfaceChangeNotifiedAt: Date?
    /// Quiet time before an interface change is reported: a hand-over usually emits several path updates.
    public nonisolated static let interfaceChangeDebounce: Duration = .milliseconds(500)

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

    /// The path stayed satisfied (online before and after) but the interface under it changed.
    /// Forced resumes for interface changes are at least this far apart, so a flapping path does not
    /// keep dropping a healthy socket.
    nonisolated static let interfaceChangeMinInterval: TimeInterval = 10

    nonisolated static func allowsInterfaceChangeNotify(lastNotifiedAt: Date?, now: Date) -> Bool {
        guard let lastNotifiedAt else { return true }
        return now.timeIntervalSince(lastNotifiedAt) >= interfaceChangeMinInterval
    }

    /// Seconds still to wait before a change inside the window may notify (trailing edge), 0 when allowed now.
    nonisolated static func interfaceChangeDelay(lastNotifiedAt: Date?, now: Date) -> TimeInterval {
        guard let lastNotifiedAt else { return 0 }
        return max(0, interfaceChangeMinInterval - now.timeIntervalSince(lastNotifiedAt))
    }

    nonisolated static func shouldNotifyInterfaceChanged(
        isInitialPath: Bool,
        wasSatisfied: Bool,
        satisfied: Bool,
        previousKey: String,
        newKey: String
    ) -> Bool {
        !isInitialPath && wasSatisfied && satisfied && previousKey != newKey
    }

    public func start(
        onRestored: @escaping @MainActor () -> Void,
        onInterfaceChanged: (@MainActor () -> Void)? = nil
    ) {
        self.onPathRestored = onRestored
        self.onInterfaceChanged = onInterfaceChanged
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
            // Key on the primary physical interface: VPN tunnels (utun, ipsec) appearing or reordering
            // do not change the route the socket uses.
            let primary = path.availableInterfaces.first { $0.type != .other && path.usesInterfaceType($0.type) }
            let key = satisfied ? "\(iface)|\(primary?.name ?? "")" : ""
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previousIface = self.interfaceDescription
                let previousKey = self.interfaceKey
                self.interfaceKey = key
                let wasSatisfied = self.isSatisfied
                let isInitialPath = !self.hasObservedInitialPath
                self.hasObservedInitialPath = true
                self.isSatisfied = satisfied
                self.interfaceDescription = iface

                if Self.shouldNotifyInterfaceChanged(
                    isInitialPath: isInitialPath,
                    wasSatisfied: wasSatisfied,
                    satisfied: satisfied,
                    previousKey: previousKey,
                    newKey: key
                ) {
                    self.scheduleInterfaceChange()
                } else if !satisfied || !wasSatisfied {
                    // Offline, or the restore below reconnects anyway.
                    self.pendingInterfaceChange?.cancel()
                    self.pendingInterfaceChange = nil
                }

                if previousIface != iface || wasSatisfied != satisfied {
                    HCDiagnosticSink.record(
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

    private func scheduleInterfaceChange() {
        pendingInterfaceChange?.cancel()
        pendingInterfaceChange = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.interfaceChangeDebounce)
            guard !Task.isCancelled, let self, self.isSatisfied else { return }
            // Inside the rate-limit window the change is deferred to the window's end, not dropped.
            let delay = Self.interfaceChangeDelay(lastNotifiedAt: self.lastInterfaceChangeNotifiedAt, now: Date())
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, self.isSatisfied else { return }
            }
            self.pendingInterfaceChange = nil
            self.lastInterfaceChangeNotifiedAt = Date()
            HCDiagnosticSink.record(category: .network, level: .info, title: "网络接口切换（\(self.interfaceDescription)）", detail: nil)
            self.onInterfaceChanged?()
        }
    }
}
