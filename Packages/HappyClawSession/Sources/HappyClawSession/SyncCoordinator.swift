import Foundation
import Observation
import HappyClawCore
import HappyClawKit

/// Explicit lifecycle phase of `SyncCoordinator` (RFC-0001 #80).
///
/// Typical foreground round-trip:
/// `live → suspended → resuming → syncing → live`
/// (or `live → suspended → resuming → live` when WebSocket resume ack reports `gap: false`).
public enum SyncPhase: String, Equatable, Sendable {
    /// Connected and caught up; normal live event streaming.
    case live
    /// Every window reached the background; all in-flight sync work is cancelled.
    case suspended
    /// Returning from background or reconnecting; waiting for bootstrap, handshake, or `ws_resume_ack`.
    case resuming
    /// Executing a single coalesced catch-up resync across visible sessions and directory domains.
    case syncing
}

/// Side-effect boundary driven by `SyncCoordinator` (`#80`).
///
/// Production code injects `AppStoreSyncExecutor`; unit tests inject deterministic counting fakes.
@MainActor
public protocol SyncExecuting: AnyObject {
    var isSignedIn: Bool { get }
    var socketState: HCReconnectSocketState { get }
    var liveBootstrapPending: Bool { get }
    var visibleSessionKeys: Set<String> { get }
    func completeBootstrap() async
    /// Returns `true` when the live socket responded and stayed open without reconnecting.
    func probeSocket() async -> Bool
    func resumeSocket() async
    /// Executes one coalesced catch-up pull of `domains` for `visibleSessionKeys`.
    func resync(domains: Set<HCSyncDomain>, visibleSessionKeys: Set<String>, resumeID: UUID) async
    /// Every registered scene reached the background.
    func didSuspend()
    /// The app as a whole came back from the background (triggers local outbox drain only).
    func didResume()
}

public extension SyncExecuting {
    func probeSocket() async -> Bool {
        await resumeSocket()
        return false
    }
}

/// Unified account-scoped foreground/reconnect coordinator (RFC-0001 #80).
///
/// Mounted on `AccountSession.syncCoordinator`, replacing legacy per-window resume handlers.
/// - Pure transition decisions come from `HCReconnectPlan`.
/// - Multi-window phase aggregation and `visibleSessionKeys` union come from `SceneRegistry`.
/// - All timers and debounce windows use injectable `clock` and `sleep` for deterministic testing.
@MainActor
@Observable
public final class SyncCoordinator: AccountSessionSyncCoordinatorHook {
    public private(set) var phase: SyncPhase = .live
    /// Unique identifier for the current foreground/reconnect cycle; cleared on suspend/reset.
    public private(set) var resumeID: UUID?
    /// Total catch-up resync passes started by this coordinator (exposed to `ResumeCountProbe`).
    public private(set) var resyncCount: Int = 0
    public private(set) var wasSuspended: Bool = false
    public private(set) var awaitingResumeAck: Bool = false
    public private(set) var lastResyncAt: Date?
    public private(set) var foregroundGate: HCForegroundRefreshGate

    @ObservationIgnored public weak var executor: (any SyncExecuting)?
    @ObservationIgnored public var clock: @Sendable () -> Date
    @ObservationIgnored public var monotonicClock: @Sendable () -> ContinuousClock.Instant
    @ObservationIgnored public var sleep: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored public var onForegroundHousekeeping: (@MainActor () async -> Void)?
    @ObservationIgnored public private(set) var activeResyncTask: Task<Void, Never>?
    @ObservationIgnored public private(set) var activeHousekeepingTask: Task<Void, Never>?

    @ObservationIgnored private var ackTimer: Task<Void, Never>?
    @ObservationIgnored private var socketResumeTask: Task<Void, Never>?
    @ObservationIgnored private var bootstrapTask: Task<Void, Never>?
    @ObservationIgnored private var latestVisibleSessionKeys: Set<String> = []
    @ObservationIgnored private var activeResyncMessageSessionKeys: Set<String> = []
    @ObservationIgnored private var isStopped: Bool = false

    public var isResyncInFlight: Bool {
        activeResyncTask != nil
    }

    public func isMessageResyncInFlight(for sessionKey: String) -> Bool {
        activeResyncTask != nil && activeResyncMessageSessionKeys.contains(sessionKey)
    }

    public init(
        executor: (any SyncExecuting)? = nil,
        clock: @escaping @Sendable () -> Date = Date.init,
        monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        foregroundGate: HCForegroundRefreshGate = HCForegroundRefreshGate(),
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.executor = executor
        self.clock = clock
        self.monotonicClock = monotonicClock
        self.foregroundGate = foregroundGate
        self.sleep = sleep
    }

    /// Consumes an app-level phase transition folded across all open windows by `SceneRegistry`.
    public func handleAppPhaseTransition(
        _ transition: HCAppPhaseTransition,
        visibleSessionKeys: Set<String>
    ) {
        guard !isStopped else { return }
        latestVisibleSessionKeys = visibleSessionKeys

        switch transition {
        case .suspended:
            wasSuspended = true
            phase = .suspended
            resumeID = nil
            foregroundGate.enteredBackground(at: monotonicClock())
            cancelInFlightTasks()
            executor?.didSuspend()

        case .resumed:
            let nextResumeID = UUID()
            resumeID = nextResumeID
            phase = .resuming
            _ = handle(.foreground, visibleSessionKeys: visibleSessionKeys)
            wasSuspended = false
            executor?.didResume()
            if onForegroundHousekeeping != nil {
                _ = triggerForegroundHousekeeping(isInitial: false)
            }
            settlePhaseIfIdle()
        }
    }

    /// Evaluates `HCForegroundRefreshGate` and schedules/skips secondary foreground housekeeping.
    /// Cold starts defer past the first frame (`initialDelay`); brief app switches within cooldown skip.
    @discardableResult
    public func triggerForegroundHousekeeping(isInitial: Bool) -> HCForegroundRefreshGate.Action {
        guard !isStopped, phase != .suspended else { return .skip }
        let decision = foregroundGate.evaluate(isInitial: isInitial, at: monotonicClock())
        switch decision {
        case .skip:
            return .skip
        case .runNow:
            activeHousekeepingTask?.cancel()
            activeHousekeepingTask = nil
            foregroundGate.markRan(at: monotonicClock())
            if let hook = onForegroundHousekeeping {
                let taskID = UUID()
                let task = Task { @MainActor [weak self] in
                    defer {
                        if let self, self.activeHousekeepingTaskID == taskID {
                            self.activeHousekeepingTask = nil
                        }
                    }
                    guard !Task.isCancelled else { return }
                    await hook()
                }
                activeHousekeepingTaskID = taskID
                activeHousekeepingTask = task
            }
            return .runNow
        case let .deferBy(delay):
            activeHousekeepingTask?.cancel()
            let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
            let sleepFn = self.sleep
            let taskID = UUID()
            let task = Task { @MainActor [weak self] in
                defer {
                    if let self, self.activeHousekeepingTaskID == taskID {
                        self.activeHousekeepingTask = nil
                    }
                }
                do {
                    try await sleepFn(max(0, seconds))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, !self.isStopped, self.phase != .suspended else { return }
                self.foregroundGate.markRan(at: self.monotonicClock())
                if let hook = self.onForegroundHousekeeping {
                    await hook()
                }
            }
            activeHousekeepingTaskID = taskID
            activeHousekeepingTask = task
            return .deferBy(delay)
        }
    }

    /// Evaluates `trigger` via `HCReconnectPlan` and executes the resulting actions in order.
    @discardableResult
    public func handle(
        _ trigger: HCReconnectTrigger,
        visibleSessionKeys: Set<String>? = nil
    ) -> Task<Void, Never>? {
        guard !isStopped, let executor else { return nil }
        if let visibleSessionKeys {
            latestVisibleSessionKeys = visibleSessionKeys
        }

        let context = HCReconnectContext(
            isSignedIn: executor.isSignedIn,
            socket: executor.socketState,
            liveBootstrapPending: executor.liveBootstrapPending,
            wasSuspended: wasSuspended,
            awaitingResumeAck: awaitingResumeAck,
            lastResyncAt: lastResyncAt,
            now: clock()
        )
        let actions = HCReconnectPlan.actions(for: trigger, in: context)
        HCDiagnosticSink.record(
            category: .websocket,
            level: .info,
            title: "sync: \(trigger) → \(actions.isEmpty ? "无动作" : actions.map { "\($0)" }.joined(separator: ", "))"
        )

        if trigger == .resumeAckTimeout {
            awaitingResumeAck = false
        }

        var work: Task<Void, Never>?
        let hasResyncAction = actions.contains { action in
            if case .resync = action { return true }
            return false
        }

        for action in actions {
            switch action {
            case .completeBootstrap:
                work = startBootstrap(executor: executor)

            case .probeSocket:
                work = startSocketProbe(executor: executor)

            case .resumeSocket:
                work = startSocketResume(executor: executor)

            case .armResumeAckTimer:
                if resumeID == nil {
                    resumeID = UUID()
                }
                phase = .resuming
                armAckTimer()

            case .cancelResumeAckTimer:
                ackTimer?.cancel()
                ackTimer = nil
                awaitingResumeAck = false
                if !hasResyncAction && activeResyncTask == nil && phase != .suspended {
                    phase = .live
                }

            case let .resync(domains):
                let keys = effectiveVisibleSessionKeys(explicit: visibleSessionKeys, executor: executor)
                work = startResync(domains: domains, visibleSessionKeys: keys, executor: executor)
            }
        }

        return work
    }

    /// Explicit user or UI reconnect trigger (e.g., `reconnectChat()`). Routes through
    /// `SyncCoordinator` / `HCReconnectPlan` instead of bypassing the state machine.
    @discardableResult
    public func requestReconnect(visibleSessionKeys: Set<String>? = nil) -> Task<Void, Never>? {
        guard !isStopped, let executor, executor.isSignedIn else { return nil }
        if let visibleSessionKeys {
            latestVisibleSessionKeys = visibleSessionKeys
        }
        if executor.liveBootstrapPending {
            return handle(.networkRestored, visibleSessionKeys: visibleSessionKeys)
        }
        switch executor.socketState {
        case .connected, .backoff, .disconnected:
            return startSocketResume(executor: executor)
        case .connecting:
            phase = .resuming
            return socketResumeTask
        case .unavailable:
            return handle(.networkRestored, visibleSessionKeys: visibleSessionKeys)
        }
    }

    /// Synchronously cancels all in-flight timers and tasks and clears transient resume state.
    public func reset() {
        cancelInFlightTasks()
        wasSuspended = false
        lastResyncAt = nil
        resumeID = nil
        latestVisibleSessionKeys = []
        foregroundGate.reset()
        phase = .live
    }

    /// Permanently stops this coordinator during `AccountSession.close(reason:)` and awaits all
    /// owned tasks so zero sync tasks survive teardown.
    public func stop() async {
        isStopped = true
        let tasks: [Task<Void, Never>] = [
            ackTimer,
            socketResumeTask,
            bootstrapTask,
            activeResyncTask,
            activeHousekeepingTask,
        ].compactMap { $0 }
        cancelInFlightTasks()
        for task in tasks {
            await task.value
        }
        wasSuspended = false
        resumeID = nil
        latestVisibleSessionKeys = []
        foregroundGate.reset()
        phase = .live
    }

    // MARK: - Private Helpers

    private func cancelInFlightTasks() {
        ackTimer?.cancel()
        ackTimer = nil
        awaitingResumeAck = false

        socketResumeTask?.cancel()
        socketResumeTask = nil

        bootstrapTask?.cancel()
        bootstrapTask = nil

        activeResyncTask?.cancel()
        activeResyncTask = nil
        activeResyncMessageSessionKeys.removeAll()

        activeHousekeepingTask?.cancel()
        activeHousekeepingTask = nil
    }

    private func armAckTimer() {
        ackTimer?.cancel()
        awaitingResumeAck = true
        let sleepFn = self.sleep
        ackTimer = Task { @MainActor [weak self] in
            do {
                try await sleepFn(HCReconnectPlan.resumeAckGrace)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, !self.isStopped else { return }
            self.ackTimer = nil
            self.handle(.resumeAckTimeout)
        }
    }

    private func startBootstrap(executor: any SyncExecuting) -> Task<Void, Never> {
        bootstrapTask?.cancel()
        if resumeID == nil {
            resumeID = UUID()
        }
        phase = .resuming
        let taskID = UUID()
        let task = Task { @MainActor [weak self, weak executor] in
            defer {
                if let self, self.bootstrapTask != nil, self.bootstrapTaskID == taskID {
                    self.bootstrapTask = nil
                    self.settlePhaseIfIdle()
                }
            }
            guard let executor, !Task.isCancelled else { return }
            await executor.completeBootstrap()
        }
        bootstrapTaskID = taskID
        bootstrapTask = task
        return task
    }

    private func startSocketProbe(executor: any SyncExecuting) -> Task<Void, Never> {
        socketResumeTask?.cancel()
        if resumeID == nil {
            resumeID = UUID()
        }
        phase = .resuming
        let taskID = UUID()
        let task = Task { @MainActor [weak self, weak executor] in
            defer {
                if let self, self.socketResumeTask != nil, self.socketResumeTaskID == taskID {
                    self.socketResumeTask = nil
                    // When the probe succeeds, no socket reconnect event arrives: settle back to `.live`.
                    self.settlePhaseIfIdle()
                }
            }
            guard let executor, !Task.isCancelled else { return }
            let stayedAlive = await executor.probeSocket()
            guard stayedAlive, let self, !Task.isCancelled, !self.isStopped, self.phase != .suspended else { return }
            _ = self.handle(.socketProbeAlive, visibleSessionKeys: self.latestVisibleSessionKeys)
        }
        socketResumeTaskID = taskID
        socketResumeTask = task
        return task
    }

    private func startSocketResume(executor: any SyncExecuting) -> Task<Void, Never> {
        socketResumeTask?.cancel()
        if resumeID == nil {
            resumeID = UUID()
        }
        phase = .resuming
        let taskID = UUID()
        let task = Task { @MainActor [weak self, weak executor] in
            defer {
                if let self, self.socketResumeTask != nil, self.socketResumeTaskID == taskID {
                    self.socketResumeTask = nil
                    // No later socket event may arrive: don't leave `phase` stuck in `.resuming`.
                    self.settlePhaseIfIdle()
                }
            }
            guard let executor, !Task.isCancelled else { return }
            await executor.resumeSocket()
        }
        socketResumeTaskID = taskID
        socketResumeTask = task
        return task
    }

    private func startResync(
        domains: Set<HCSyncDomain>,
        visibleSessionKeys: Set<String>,
        executor: any SyncExecuting
    ) -> Task<Void, Never> {
        activeResyncTask?.cancel()
        lastResyncAt = clock()
        resyncCount += 1
        let activeResumeID = resumeID ?? UUID()
        resumeID = activeResumeID
        phase = .syncing

        let taskID = UUID()
        activeResyncTaskID = taskID
        activeResyncMessageSessionKeys = domains.contains(.messages) ? visibleSessionKeys : []
        let task = Task { @MainActor [weak self, weak executor] in
            defer {
                if let self, self.activeResyncTaskID == taskID {
                    self.activeResyncTask = nil
                    self.activeResyncMessageSessionKeys.removeAll()
                    self.settlePhaseIfIdle()
                }
            }
            guard !Task.isCancelled, let self, self.activeResyncTaskID == taskID, let executor else { return }
            await executor.resync(
                domains: domains,
                visibleSessionKeys: visibleSessionKeys,
                resumeID: activeResumeID
            )
        }
        activeResyncTask = task
        return task
    }

    private func effectiveVisibleSessionKeys(
        explicit: Set<String>?,
        executor: any SyncExecuting
    ) -> Set<String> {
        let fromExecutor = executor.visibleSessionKeys
        if !fromExecutor.isEmpty {
            return fromExecutor
        }
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        return latestVisibleSessionKeys
    }

    private func settlePhaseIfIdle() {
        guard phase != .suspended else { return }
        if activeResyncTask == nil
            && bootstrapTask == nil
            && socketResumeTask == nil
            && !awaitingResumeAck {
            phase = .live
        }
    }

    @ObservationIgnored private var activeResyncTaskID: UUID?
    @ObservationIgnored private var activeHousekeepingTaskID: UUID?
    @ObservationIgnored private var bootstrapTaskID: UUID?
    @ObservationIgnored private var socketResumeTaskID: UUID?
}
