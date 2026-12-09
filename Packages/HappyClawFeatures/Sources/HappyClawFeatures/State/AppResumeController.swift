import Foundation
import Observation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession

/// What the resume controller asks the app to do. The production executor is backed by the
/// window owner `AppStore`; tests inject a counting fake.
@MainActor
protocol AppResumeExecuting: AnyObject {
    var isSignedIn: Bool { get }
    var socketState: HCReconnectSocketState { get }
    var liveBootstrapPending: Bool { get }
    func completeBootstrap() async
    func resumeSocket() async
    /// One coalesced pull of `domains` for every session visible in any window.
    func resync(domains: Set<HCSyncDomain>) async
    /// Every scene reached the background.
    func didSuspend()
    /// The app came back from the background. Retries queued sends (local work: no request
    /// unless the outbox holds something); catch-up pulls stay with the handshake.
    func didResume()
}

/// The single place that turns resume triggers (scene phases aggregated across windows, the
/// network path, the socket handshake) into sync work. Shared by every window store through
/// `HCSharedAppData`, so one foreground trip is handled once however many windows are open.
///
/// The decisions live in `HCReconnectPlan` (pure); this class owns the state that plan reads
/// (`wasSuspended`, `awaitingResumeAck`, `lastResyncAt`), the ack timer, and the one running
/// resync task. Cancellation, not generation checks, retires stale work: suspension, a newer
/// resync, and an identity change (`reset()`) cancel what is in flight.
@MainActor @Observable
public final class AppResumeController {
    /// `UserDefaults` switch back to the pre-#109 resume handlers (`LegacyResumeHandlers`).
    /// Read once at launch. It ships in exactly one TestFlight build as a rollback switch and
    /// is deleted, together with the legacy handlers, in the build after that.
    public static let legacyResumeDefaultsKey = "hc.sync.legacyResume"

    /// Number of resyncs executed (demo included). DEBUG builds expose it to UI tests as the
    /// root view's `resume-count` accessibility value: one background trip must add exactly one.
    public private(set) var resyncCount = 0

    @ObservationIgnored private(set) var isLegacy = false
    @ObservationIgnored var executor: (any AppResumeExecuting)?
    @ObservationIgnored var now: @Sendable () -> Date = Date.init
    @ObservationIgnored var sleep: @Sendable (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(for: .seconds(seconds))
    }

    @ObservationIgnored private var aggregator = HCAppPhaseAggregator()
    @ObservationIgnored weak var sceneRegistry: SceneRegistry?
    @ObservationIgnored private(set) var wasSuspended = false
    @ObservationIgnored private(set) var awaitingResumeAck = false
    @ObservationIgnored private(set) var lastResyncAt: Date?
    @ObservationIgnored private var ackTimer: Task<Void, Never>?
    @ObservationIgnored private(set) var resyncTask: Task<Void, Never>?
    /// Legacy mode only: per-scene "moved away from active" flag of the old root view observer.
    @ObservationIgnored private var legacyAwayFromActive: Set<UUID> = []
    @ObservationIgnored var legacyLastActiveRefreshAt: ContinuousClock.Instant?
    @ObservationIgnored private var unlockObserver: (any NSObjectProtocol)?

    init() {}

    /// Called once by the window owner store.
    func attach(owner store: AppStore) {
        attach(
            executor: AppStoreResumeExecutor(store: store), now: store.now,
            legacy: store.userDefaults.bool(forKey: Self.legacyResumeDefaultsKey)
        )
    }

    func attach(executor: any AppResumeExecuting, now: @escaping @Sendable () -> Date, legacy: Bool) {
        self.executor = executor
        self.now = now
        self.isLegacy = legacy
        observeUnlock()
    }

    /// App Lock stays an overlay gate (it never syncs). Its unlock is fed in only so the trace
    /// shows it; `HCReconnectPlan` answers `.unlock` with no actions.
    private func observeUnlock() {
        guard unlockObserver == nil else { return }
        unlockObserver = NotificationCenter.default.addObserver(
            forName: AppLockCoordinator.didUnlockNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.handle(.unlock) }
        }
    }

    // MARK: - Scene phases (the only scenePhase consumer is HappyClawSceneView)

    public func update(scene: UUID, phase: HCScenePhase, window: AppStore) {
        if isLegacy { return legacyUpdate(scene: scene, phase: phase, window: window) }
        apply(aggregator.update(scene: scene, phase: phase))
    }

    public func remove(scene: UUID) {
        legacyAwayFromActive.remove(scene)
        if isLegacy { return }
        apply(aggregator.remove(scene: scene))
    }

    /// Consumes an app-level phase transition already folded across windows by `SceneRegistry`.
    public func applyTransition(_ transition: HCAppPhaseTransition) {
        guard !isLegacy else { return }
        apply(transition)
    }

    func applyLegacySceneUpdate(scene: UUID, phase: HCScenePhase, window: AppStore) {
        guard isLegacy else { return }
        legacyUpdate(scene: scene, phase: phase, window: window)
    }

    func applyLegacySceneRemove(scene: UUID) {
        legacyAwayFromActive.remove(scene)
    }

    private func apply(_ transition: HCAppPhaseTransition?) {
        switch transition {
        case .suspended:
            wasSuspended = true
            cancelInFlight()
            executor?.didSuspend()
        case .resumed:
            handle(.foreground)
            wasSuspended = false
            executor?.didResume()
        case nil:
            break
        }
    }

    // MARK: - Triggers

    /// Plans `trigger` and executes the actions in order. State changes (ack wait, timers) take
    /// effect before this returns, so socket events are handled in arrival order; the returned
    /// task (if any) is the asynchronous work, for callers that want to await it.
    @discardableResult
    func handle(_ trigger: HCReconnectTrigger) -> Task<Void, Never>? {
        guard let executor else { return nil }
        let context = HCReconnectContext(
            isSignedIn: executor.isSignedIn,
            socket: executor.socketState,
            liveBootstrapPending: executor.liveBootstrapPending,
            wasSuspended: wasSuspended,
            awaitingResumeAck: awaitingResumeAck,
            lastResyncAt: lastResyncAt,
            now: now()
        )
        let actions = HCReconnectPlan.actions(for: trigger, in: context)
        HCDiagnosticsLog.shared.record(
            category: .websocket,
            level: .info,
            title: "sync: \(trigger) → \(actions.isEmpty ? "无动作" : actions.map { "\($0)" }.joined(separator: ", "))"
        )
        if trigger == .resumeAckTimeout { awaitingResumeAck = false }
        var work: Task<Void, Never>?
        for action in actions {
            switch action {
            case .completeBootstrap:
                work = Task { [weak executor] in guard let executor else { return }; await executor.completeBootstrap() }
            case .resumeSocket:
                work = Task { [weak executor] in guard let executor else { return }; await executor.resumeSocket() }
            case .armResumeAckTimer:
                armAckTimer()
            case .cancelResumeAckTimer:
                ackTimer?.cancel()
                ackTimer = nil
                awaitingResumeAck = false
            case let .resync(domains):
                work = startResync(domains, executor: executor)
            }
        }
        return work
    }

    /// Identity change or sign-out: drop every pending wait and pull.
    func reset() {
        cancelInFlight()
        wasSuspended = false
        lastResyncAt = nil
        legacyLastActiveRefreshAt = nil
    }

    private func cancelInFlight() {
        ackTimer?.cancel()
        ackTimer = nil
        awaitingResumeAck = false
        resyncTask?.cancel()
        resyncTask = nil
    }

    private func armAckTimer() {
        ackTimer?.cancel()
        awaitingResumeAck = true
        let sleep = self.sleep
        ackTimer = Task { [weak self] in
            do { try await sleep(HCReconnectPlan.resumeAckGrace) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.ackTimer = nil
            self.handle(.resumeAckTimeout)
        }
    }

    private func startResync(_ domains: Set<HCSyncDomain>, executor: any AppResumeExecuting) -> Task<Void, Never> {
        resyncTask?.cancel()
        lastResyncAt = now()
        resyncCount += 1
        let task = Task { [weak executor] in
            guard let executor else { return }
            await executor.resync(domains: domains)
        }
        resyncTask = task
        return task
    }

    // MARK: - Legacy (hc.sync.legacyResume, one TestFlight build only)

    /// The old `HappyClawRootView` observer, per window: `.inactive` counts as moving away.
    private func legacyUpdate(scene: UUID, phase: HCScenePhase, window: AppStore) {
        switch phase {
        case .background:
            legacyAwayFromActive.insert(scene)
            window.voiceDictation.cancel()
            window.handleAppDidEnterBackground()
        case .inactive:
            legacyAwayFromActive.insert(scene)
        case .active:
            guard legacyAwayFromActive.remove(scene) != nil else { return }
            Task { await window.legacyHandleAppDidBecomeActive() }
        }
    }
}

extension AppStore {
    /// The one resume/reconnect controller, shared by every window store.
    public var resume: AppResumeController { sharedData.resume }
}

/// Production executor: pulls through the window owner store's existing state and API client.
/// Kept outside the `AppStore` files so the frozen store gains no members.
@MainActor
final class AppStoreResumeExecutor: AppResumeExecuting {
    private weak var store: AppStore?

    init(store: AppStore) { self.store = store }

    var isSignedIn: Bool {
        guard let store, case .connected = store.connectionState else { return false }
        return true
    }

    var socketState: HCReconnectSocketState {
        guard let store, store.wsClient != nil else { return .unavailable }
        return store.wsConnected ? .connected : .disconnected
    }

    var liveBootstrapPending: Bool { store?.isLiveBootstrapPending ?? false }

    func completeBootstrap() async {
        _ = await store?.completePendingLiveBootstrapIfNeeded()
    }

    func resumeSocket() async {
        await store?.wsClient?.resume()
    }

    func didResume() {
        store?.schedulePendingOutboxDrain(resetRetryBudget: true)
    }

    func didSuspend() {
        guard let store else { return }
        store.voiceDictation.cancel()
        store.appEnvironment?.cancelVoiceDictationInScenes(matching: store.accountSession)
        store.handleAppDidEnterBackground()
    }

    /// Union of sessions visible across all active/inactive windows registered in `SceneRegistry`,
    /// falling back to the single store's active session when running standalone in unit tests.
    private var visibleSessionKeys: Set<String> {
        guard let store else { return [] }
        if let registry = store.sharedData.resume.sceneRegistry {
            let registered = registry.visibleSessionKeys
            if !registered.isEmpty {
                return registered
            }
        }
        return store.activeSessionKey.map { [$0] } ?? []
    }

    func resync(domains: Set<HCSyncDomain>) async {
        guard let store, let client = store.apiClient else { return }
        await Self.pull(domains: domains, keys: visibleSessionKeys, store: store, client: client)
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--demo-live-resume-double"),
           !Task.isCancelled, store.apiClient === client {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, store.apiClient === client else { return }
            await Self.pull(domains: domains, keys: visibleSessionKeys, store: store, client: client)
        }
        #endif
        guard !Task.isCancelled, store.apiClient === client else { return }
        if domains.contains(.outbox) { store.schedulePendingOutboxDrain(resetRetryBudget: true) }
    }

    /// One structured fan-out: cancelling the caller cancels every fetch.
    private static func pull(
        domains: Set<HCSyncDomain>,
        keys: Set<String>,
        store: AppStore,
        client: HappyClawAPIClient
    ) async {
        await withTaskGroup(of: Void.self) { group in
            if domains.contains(.inbox) {
                // The inbox sweeps every workspace; it runs beside the visible sessions, never before them.
                group.addTask { await store.refreshInbox() }
            }
            for key in keys {
                group.addTask { await resync(key: key, domains: domains, store: store, client: client) }
            }
        }
    }

    private static func resync(
        key: String,
        domains: Set<HCSyncDomain>,
        store: AppStore,
        client: HappyClawAPIClient
    ) async {
        let (workspaceJid, sid) = SessionAddress.split(key)
        guard let sid else {
            if domains.contains(.followUps) { await store.loadFollowUps(for: key) }
            return
        }
        let live = { !Task.isCancelled && store.apiClient === client }
        let liveGen = store.currentLiveMessageGen(for: key)
        async let page = domains.contains(.messages)
            ? try? await client.fetchMessagesPage(workspaceJid: workspaceJid, sessionId: sid) : nil
        async let followUps = domains.contains(.followUps)
            ? try? await client.fetchFollowUps(chatJid: key) : nil
        async let context = domains.contains(.contextUsage)
            ? try? await client.fetchContextUsage(workspaceJid: workspaceJid, sessionId: sid) : nil

        if let page = await page, live() {
            // An empty page never wipes confirmed live messages; it still replaces disk-cache placeholders.
            if !page.messages.isEmpty || !(store.cachePlaceholderIdsBySessionKey[key]?.isEmpty ?? true) {
                store.reconcileLatestMessagesPage(fresh: page.messages, hasMore: page.hasMore, for: key, startedAtLiveGen: liveGen)
            }
        }
        if let items = await followUps, live() {
            store.followUpsBySessionKey[key] = items
            store.syncFollowUpContentIntoMessages(chatJid: key, items: items)
        }
        if let usage = await context, live() {
            store.contextUsageBySessionKey[key] = usage
        }
    }
}
