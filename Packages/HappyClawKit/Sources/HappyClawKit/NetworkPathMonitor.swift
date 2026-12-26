import Foundation
#if canImport(Network)
import Network
#endif

/// Observes Wi-Fi / Cellular / VPN reachability transitions using Apple's `NWPathMonitor`
/// so WebSocket reconnects instantaneously on genuine network transitions instead of sitting
/// idle in exponential backoff or churning on duplicate `NWPath` callbacks.
@MainActor
public final class HCNetworkPathMonitor {
    public static let shared = HCNetworkPathMonitor()

    public private(set) var isSatisfied: Bool = true
    public private(set) var interfaceDescription: String = "在线"
    /// Most recent observed network path signature, kept in memory only for deduplication.
    public private(set) var currentSignature: HCNetworkPathSignature?
    /// Count of duplicate path updates suppressed because their signature matched `currentSignature`.
    public private(set) var unchangedPathUpdateCount: Int = 0

    private var started = false
    private var hasObservedInitialPath = false
    private var onPathRestored: (@MainActor () -> Void)?
    private var onInterfaceChanged: (@MainActor () -> Void)?
    private var pendingInterfaceChange: Task<Void, Never>?
    private var lastInterfaceChangeNotifiedAt: Date?
    private let debounceDuration: Duration
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void

    /// Quiet time before an interface change is reported: a hand-over usually emits several path updates.
    public nonisolated static let interfaceChangeDebounce: Duration = .milliseconds(500)

    #if canImport(Network)
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "io.happyclaw.network-path-monitor", qos: .utility)
    #endif

    internal init(
        debounce: Duration = HCNetworkPathMonitor.interfaceChangeDebounce,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        }
    ) {
        self.debounceDuration = debounce
        self.now = now
        self.sleep = sleep
    }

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

    /// Legacy key-based helper retained for existing unit tests.
    nonisolated static func shouldNotifyInterfaceChanged(
        isInitialPath: Bool,
        wasSatisfied: Bool,
        satisfied: Bool,
        previousKey: String,
        newKey: String
    ) -> Bool {
        !isInitialPath && wasSatisfied && satisfied && previousKey != newKey
    }

    /// Signature-based online-to-online transition check: fires only when both paths are satisfied
    /// and the full `HCNetworkPathSignature` actually changed.
    public nonisolated static func shouldNotifyInterfaceChanged(
        isInitialPath: Bool,
        wasSatisfied: Bool,
        previousSignature: HCNetworkPathSignature?,
        newSignature: HCNetworkPathSignature
    ) -> Bool {
        guard !isInitialPath, wasSatisfied, newSignature.isSatisfied else { return false }
        return previousSignature != newSignature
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
            let signature = HCNetworkPathSignature(path)
            let iface = HCNetworkPathSignature.interfaceDescription(for: path)
            // Preserve strict FIFO ordering from `queue` onto the main actor so rapid handovers
            // (e.g. wifi -> offline -> wifi) can never be reordered against signature deduplication.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    _ = self?.handlePathUpdate(signature, interfaceDescription: iface)
                }
            }
        }
        monitor.start(queue: queue)
        #endif
    }

    /// Installs callbacks without starting the system `NWPathMonitor` (for deterministic unit tests).
    internal func configureHandlersForTesting(
        onRestored: @escaping @MainActor () -> Void,
        onInterfaceChanged: (@MainActor () -> Void)? = nil
    ) {
        self.onPathRestored = onRestored
        self.onInterfaceChanged = onInterfaceChanged
    }

    /// Applies an observed `HCNetworkPathSignature`. Returns `true` when the signature changed
    /// (or was the initial observation), and `false` when an identical path update was suppressed.
    @discardableResult
    internal func handlePathUpdate(
        _ signature: HCNetworkPathSignature,
        interfaceDescription explicitDescription: String? = nil
    ) -> Bool {
        if hasObservedInitialPath, currentSignature == signature {
            unchangedPathUpdateCount += 1
            return false
        }

        let isInitialPath = !hasObservedInitialPath
        let previousSignature = currentSignature
        let previousIface = self.interfaceDescription
        let wasSatisfied = self.isSatisfied
        let satisfied = signature.isSatisfied
        let iface = explicitDescription ?? signature.inferredInterfaceDescription

        self.hasObservedInitialPath = true
        self.currentSignature = signature
        self.isSatisfied = satisfied
        self.interfaceDescription = iface

        if Self.shouldNotifyInterfaceChanged(
            isInitialPath: isInitialPath,
            wasSatisfied: wasSatisfied,
            previousSignature: previousSignature,
            newSignature: signature
        ) {
            scheduleInterfaceChange()
        } else if !satisfied || !wasSatisfied {
            // Offline, or the restore below reconnects immediately.
            pendingInterfaceChange?.cancel()
            pendingInterfaceChange = nil
        }

        if previousIface != iface || wasSatisfied != satisfied {
            HCDiagnosticSink.record(
                category: .network,
                level: satisfied ? .info : .warning,
                title: satisfied ? "网络就绪（\(iface)）" : "网络连接中断",
                detail: previousIface != iface ? "切换自 \(previousIface)" : nil
            )
            if Self.shouldNotifyRestored(isInitialPath: isInitialPath, satisfied: satisfied) {
                onPathRestored?()
            }
        }

        return true
    }

    /// Awaits any scheduled debounced interface-change task (for deterministic unit tests).
    internal func flushPendingInterfaceChangeForTesting() async {
        await pendingInterfaceChange?.value
    }

    private func scheduleInterfaceChange() {
        pendingInterfaceChange?.cancel()
        let debounce = debounceDuration
        let clock = now
        let sleepFn = sleep
        pendingInterfaceChange = Task { @MainActor [weak self] in
            if debounce > .zero {
                try? await sleepFn(debounce)
            }
            guard !Task.isCancelled, let self, self.isSatisfied else { return }
            // Inside the rate-limit window the change is deferred to the window's end, not dropped.
            let delay = Self.interfaceChangeDelay(lastNotifiedAt: self.lastInterfaceChangeNotifiedAt, now: clock())
            if delay > 0 {
                try? await sleepFn(.seconds(delay))
                guard !Task.isCancelled, self.isSatisfied else { return }
            }
            self.pendingInterfaceChange = nil
            self.lastInterfaceChangeNotifiedAt = clock()
            HCDiagnosticSink.record(category: .network, level: .info, title: "网络接口切换（\(self.interfaceDescription)）", detail: nil)
            self.onInterfaceChanged?()
        }
    }
}
