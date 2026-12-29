import Foundation
import Observation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

/// What the resume facade asks the app to do. Backed by `AppStoreSyncExecutor` in production;
/// unit tests inject deterministic counting fakes.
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

/// Thin `HappyClawFeatures` facade over `HappyClawSession.SyncCoordinator` (`#80`).
///
/// Mounted onto `AccountSession.syncCoordinator` so foreground/reconnect orchestration,
/// multi-window phase folding (`SceneRegistry`), and `ResumeCountProbe` share one state machine
/// (`live → suspended → resuming → syncing → live`) with zero legacy fallback paths.
@MainActor
@Observable
public final class AppResumeController {
    /// Underlying `HappyClawSession` sync state machine mounted on `AccountSession.syncCoordinator`.
    public let coordinator: SyncCoordinator

    /// Number of resyncs executed (demo included). DEBUG builds expose it to UI tests as the
    /// root view's `resume-count` accessibility value: one background trip must add at most one.
    public var resyncCount: Int { coordinator.resyncCount }
    public var phase: SyncPhase { coordinator.phase }
    public var resumeID: UUID? { coordinator.resumeID }

    @ObservationIgnored private var retainedExecutor: (any SyncExecuting)?
    @ObservationIgnored var now: @Sendable () -> Date {
        get { coordinator.clock }
        set { coordinator.clock = newValue }
    }
    @ObservationIgnored var sleep: @Sendable (TimeInterval) async throws -> Void {
        get { coordinator.sleep }
        set { coordinator.sleep = newValue }
    }

    @ObservationIgnored private var aggregator = HCAppPhaseAggregator()
    @ObservationIgnored weak var sceneRegistry: SceneRegistry?
    @ObservationIgnored private var unlockObserver: (any NSObjectProtocol)?

    var wasSuspended: Bool { coordinator.wasSuspended }
    var awaitingResumeAck: Bool { coordinator.awaitingResumeAck }
    var lastResyncAt: Date? { coordinator.lastResyncAt }
    var resyncTask: Task<Void, Never>? { coordinator.activeResyncTask }

    init(coordinator: SyncCoordinator = SyncCoordinator()) {
        self.coordinator = coordinator
    }

    /// Called once by the owning `AppStore` to bind the production `AppStoreSyncExecutor`.
    func attach(owner store: AppStore) {
        let executor = AppStoreSyncExecutor(store: store)
        attach(syncExecutor: executor, now: store.now)
    }

    func attach(executor: any AppResumeExecuting, now: @escaping @Sendable () -> Date) {
        let adapter = LegacyExecutorAdapter(executor: executor)
        attach(syncExecutor: adapter, now: now)
    }

    func attach(syncExecutor: any SyncExecuting, now: @escaping @Sendable () -> Date) {
        self.retainedExecutor = syncExecutor
        coordinator.executor = syncExecutor
        coordinator.clock = now
        observeUnlock()
    }

    /// App Lock stays an overlay gate (it never syncs). Its unlock is fed in only so the trace
    /// shows it; `HCReconnectPlan` answers `.unlock` with no actions (0 REST).
    private func observeUnlock() {
        guard unlockObserver == nil else { return }
        unlockObserver = NotificationCenter.default.addObserver(
            forName: AppLockCoordinator.didUnlockNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.handle(.unlock) }
        }
    }

    // MARK: - Scene phases (the only scenePhase consumer is HappyClawSceneView)

    public func update(scene: UUID, phase: HCScenePhase, window _: AppStore) {
        if let transition = aggregator.update(scene: scene, phase: phase) {
            applyTransition(transition)
        }
    }

    public func remove(scene: UUID) {
        if let transition = aggregator.remove(scene: scene) {
            applyTransition(transition)
        }
    }

    /// Consumes an app-level phase transition already folded across windows by `SceneRegistry`.
    public func applyTransition(_ transition: HCAppPhaseTransition, visibleSessionKeys: Set<String>? = nil) {
        let keys = visibleSessionKeys ?? sceneRegistry?.visibleSessionKeys ?? []
        coordinator.handleAppPhaseTransition(transition, visibleSessionKeys: keys)
    }

    // MARK: - Triggers

    @discardableResult
    func handle(_ trigger: HCReconnectTrigger) -> Task<Void, Never>? {
        coordinator.handle(trigger, visibleSessionKeys: sceneRegistry?.visibleSessionKeys)
    }

    @discardableResult
    func requestReconnect() -> Task<Void, Never>? {
        coordinator.requestReconnect(visibleSessionKeys: sceneRegistry?.visibleSessionKeys)
    }

    /// Identity change or sign-out: drop every pending wait and pull.
    func reset() {
        coordinator.reset()
    }
}

extension AppStore {
    /// The one resume/reconnect controller, shared by every window of this `AccountSession`.
    public var resume: AppResumeController { sharedData.resume }
}

@MainActor
private final class LegacyExecutorAdapter: SyncExecuting {
    private let executor: any AppResumeExecuting

    init(executor: any AppResumeExecuting) {
        self.executor = executor
    }

    var isSignedIn: Bool { executor.isSignedIn }
    var socketState: HCReconnectSocketState { executor.socketState }
    var liveBootstrapPending: Bool { executor.liveBootstrapPending }
    var visibleSessionKeys: Set<String> { [] }

    func completeBootstrap() async { await executor.completeBootstrap() }
    func resumeSocket() async { await executor.resumeSocket() }
    func resync(domains: Set<HCSyncDomain>, visibleSessionKeys _: Set<String>, resumeID _: UUID) async {
        await executor.resync(domains: domains)
    }
    func didSuspend() { executor.didSuspend() }
    func didResume() { executor.didResume() }
}

/// Production `SyncExecuting` implementation backed by the `AccountSession`'s `AppStore` and
/// single-writer `EventRouter` (`#80` / `#111` / `#113`).
@MainActor
final class AppStoreSyncExecutor: SyncExecuting {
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

    /// Union of sessions visible across all active/inactive windows registered in `SceneRegistry`,
    /// falling back to the single store's active session when running standalone in unit tests.
    var visibleSessionKeys: Set<String> {
        guard let store else { return [] }
        if let registry = store.sharedData.resume.sceneRegistry {
            let registered = registry.visibleSessionKeys
            if !registered.isEmpty {
                return registered
            }
        }
        return store.activeSessionKey.map { [$0] } ?? []
    }

    func completeBootstrap() async {
        _ = await store?.completePendingLiveBootstrapIfNeeded()
    }

    func probeSocket() async -> Bool {
        await store?.wsClient?.probeOrResume() ?? false
    }

    func resumeSocket() async {
        await store?.wsClient?.resume()
    }

    func didResume() {
        store?.accountSession?.backgroundTasksStore.markForegroundReturn()
        store?.schedulePendingOutboxDrain(resetRetryBudget: true)
        store?.sharedData.pushController?.resume()
    }

    func didSuspend() {
        guard let store else { return }
        store.appEnvironment?.cancelVoiceDictationInScenes(matching: store.accountSession)
        store.handleAppDidEnterBackground()
    }

    func resync(domains: Set<HCSyncDomain>, visibleSessionKeys explicitKeys: Set<String>, resumeID _: UUID) async {
        guard !Task.isCancelled, let store, let client = store.apiClient else {
            // Never leave the router buffering live frames when no backfill can follow.
            store?.activeEventRouter.abortResyncBuffering()
            return
        }
        let keys = explicitKeys.isEmpty ? self.visibleSessionKeys : explicitKeys
        // Tell the router a resync owns its buffer, so a slow pull neither trips the watchdog
        // nor lets an in-sync ack re-signal the gap and cancel this resync.
        let router = store.activeEventRouter
        router.resyncDidStart()
        defer { router.resyncDidFinish() }
        let startUserEpoch = store.sharedData.messageCacheUserEpoch
        let generation = router.resyncGeneration
        let pages = await Self.pull(domains: domains, keys: keys, store: store, client: client)
        guard store.sharedData.messageCacheUserEpoch == startUserEpoch,
              store.apiClient === client, store.activeEventRouter === router else { return }
        // A gap that opened during the pull needs its own snapshot.
        await Self.backfillSequenceGap(
            keys: keys, router: router, client: client, store: store,
            startUserEpoch: startUserEpoch, latestPages: generation == router.resyncGeneration ? pages : [:]
        )
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--demo-live-resume-double"),
           !Task.isCancelled, store.apiClient === client {
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return
            }
            guard !Task.isCancelled, store.apiClient === client else { return }
            _ = await Self.pull(domains: domains, keys: keys, store: store, client: client)
        }
        #endif
        guard !Task.isCancelled, store.apiClient === client else { return }
        if domains.contains(.messages) { store.accountSession?.handleWebSocketSequenceGap() }
        if domains.contains(.outbox) { store.schedulePendingOutboxDrain(resetRetryBudget: true) }
    }

    /// A sequence gap detected by `EventRouter` (live frame or `ws_resume_ack`) holds live frames
    /// in its resync buffer. Drive the budgeted backfill for the visible sessions, which replays
    /// the buffer with dedup and commits `meta.ws_cursor` in the same transaction (#111).
    private static func backfillSequenceGap(
        keys: Set<String>, router: EventRouter, client: HappyClawAPIClient,
        store: AppStore, startUserEpoch: UInt64, latestPages: [String: PulledPage]
    ) async {
        guard !Task.isCancelled, router.isBufferingForResync else { return }
        do {
            _ = try await router.performResyncBackfill(sessions: keys.sorted()) { @MainActor key, beforeSequence in
                // A reset can reuse the same applied sequence in a different user's ledger.
                guard store.sharedData.messageCacheUserEpoch == startUserEpoch else { throw CancellationError() }
                if beforeSequence == nil, let latest = latestPages[key], latest.isCurrent(in: store) {
                    let persisted = latest.page.messages.filter { !store.sharedData.threadLedger.isTombstoned($0.id, for: key) }
                    return ResyncBackfillPage(
                        sessionKey: latest.page.sessionKey,
                        messages: persisted,
                        hasMore: latest.page.hasMore,
                        coveredRange: latest.page.coveredRange
                    )
                }
                let (workspaceJid, sid) = SessionAddress.split(key)
                guard let sid else { return ResyncBackfillPage(sessionKey: key, messages: [], hasMore: false) }
                let page = try await client.fetchMessagesPage(
                    workspaceJid: workspaceJid,
                    sessionId: sid,
                    beforeSequence: beforeSequence
                )
                guard store.sharedData.messageCacheUserEpoch == startUserEpoch else { throw CancellationError() }
                let persisted = page.messages.filter { !store.sharedData.threadLedger.isTombstoned($0.id, for: key) }
                return ResyncBackfillPage(
                    sessionKey: key,
                    messages: persisted,
                    hasMore: page.hasMore,
                    coveredRange: EventRouter.inferCoverageInterval(from: page.messages)
                )
            }
        } catch is CancellationError {
            return
        } catch {
            HCDiagnosticSink.record(
                category: .websocket,
                level: .warning,
                title: "SyncCoordinator sequence-gap backfill failed",
                detail: error.localizedDescription
            )
        }
    }

    private struct PulledPage: Sendable {
        let page: ResyncBackfillPage
        let appliedSeq: UInt64

        // Another session's backfill can suspend long enough for a clear or a newer fetch.
        @MainActor func isCurrent(in store: AppStore) -> Bool {
            store.sharedData.threadLedger.appliedFetchSeq(for: page.sessionKey) == appliedSeq
        }
    }

    private enum PullOutcome: Sendable {
        case status(HCRefreshOutcome)
        case activity(HCRefreshOutcome)
        case latest(PulledPage)
    }

    /// One structured fan-out: cancelling the caller cancels every fetch and aggregates
    /// dual-domain freshness outcomes (`statusUpdatedAt` vs `activityUpdatedAt`) faithfully.
    private static func pull(
        domains: Set<HCSyncDomain>,
        keys: Set<String>,
        store: AppStore,
        client: HappyClawAPIClient
    ) async -> [String: PulledPage] {
        var latest: [String: PulledPage] = [:]
        var statusOutcomes: [HCRefreshOutcome] = []
        var activityOutcomes: [HCRefreshOutcome] = []

        await withTaskGroup(of: [PullOutcome].self) { group in
            let refreshDirectory = domains.contains(.workspaces) || domains.contains(.sessions)
            let refreshInbox = domains.contains(.inbox)
            let refreshVisibleWorkItems = refreshDirectory || refreshInbox || domains.contains(.messages)
            if refreshVisibleWorkItems {
                // Coalesced 1-RTT directory refresh (audit S6) followed by inbox sweep (directly calling
                // `InboxWorkflowCoordinator.refreshInboxWithOutcome`, bypassing the Void `AppStore` wrapper)
                // and deduplicated work-item refresh for visible multi-task workspaces.
                group.addTask {
                    var branchOutcomes: [PullOutcome] = []
                    if refreshDirectory {
                        let dirOutcome = await resyncWorkspacesAndSessions(keys: keys, store: store, client: client)
                        branchOutcomes.append(.status(dirOutcome))
                    }
                    guard !Task.isCancelled else {
                        branchOutcomes.append(.status(.cancelled))
                        return branchOutcomes
                    }
                    await withTaskGroup(of: PullOutcome.self) { followUp in
                        if refreshInbox {
                            followUp.addTask {
                                let inboxOutcome = await InboxWorkflowCoordinator.refreshInboxWithOutcome(
                                    skipWorkspacesRefresh: refreshDirectory,
                                    skipMessageSessionKeys: domains.contains(.messages) ? keys : [],
                                    store: store
                                )
                                return .status(inboxOutcome)
                            }
                        }
                        if refreshVisibleWorkItems {
                            followUp.addTask {
                                let workItemsOutcome = await resyncVisibleWorkspaceWorkItems(keys: keys, store: store, client: client)
                                return .activity(workItemsOutcome)
                            }
                        }
                        for await item in followUp {
                            branchOutcomes.append(item)
                        }
                    }
                    return branchOutcomes
                }
            }
            for key in keys {
                group.addTask {
                    await resyncSession(key: key, domains: domains, store: store, client: client)
                }
            }
            if let account = store.accountSession,
               !account.isClosed,
               store.apiClient === client,
               domains.contains(.messages) || domains.contains(.sessions) {
                group.addTask {
                    let outcome = await account.refreshVisibleBackgroundTasksWithOutcome(keys: keys, force: true)
                    return [.activity(outcome)]
                }
            }
            for await batch in group {
                for item in batch {
                    switch item {
                    case let .status(outcome): statusOutcomes.append(outcome)
                    case let .activity(outcome): activityOutcomes.append(outcome)
                    case let .latest(entry): latest[entry.page.sessionKey] = entry
                    }
                }
            }
        }

        guard !Task.isCancelled, store.apiClient === client else { return [:] }
        let statusFresh = !statusOutcomes.isEmpty
            && statusOutcomes.contains(where: \.isFreshSuccess)
            && !statusOutcomes.contains(where: { $0 == .partialFailure || $0 == .failed || $0 == .cancelled })
        let activityFresh = !activityOutcomes.isEmpty
            && activityOutcomes.contains(where: \.isFreshSuccess)
            && !activityOutcomes.contains(where: { $0 == .partialFailure || $0 == .failed || $0 == .cancelled })
        if statusFresh || activityFresh {
            SystemIntegrationCoordinator.refreshSnapshotFreshness(
                for: store,
                statusFresh: statusFresh,
                activityFresh: activityFresh,
                at: store.now()
            )
        }
        return latest
    }

    private static func resyncVisibleWorkspaceWorkItems(
        keys: Set<String>,
        store: AppStore,
        client: HappyClawAPIClient
    ) async -> HCRefreshOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard store.apiClient === client,
              store.currentUser?.role != "guest" else { return .reusedCache }
        let visibleMultiWorkspaces = Set(keys.map { SessionAddress.split($0).workspaceJid })
            .filter { jid in
                !jid.isEmpty && store.workspaces.first(where: { $0.jid == jid })?.workMode == "multi"
            }
            .sorted()
        guard !visibleMultiWorkspaces.isEmpty else { return .reusedCache }
        var hadFailure = false
        var hadSuccess = false
        await withTaskGroup(of: Bool.self) { group in
            for jid in visibleMultiWorkspaces {
                group.addTask {
                    await resyncWorkspaceWorkItems(workspaceJid: jid, store: store, client: client)
                    return await MainActor.run { store.sharedData.workItemsStore.workspaceErrors[jid] == nil }
                }
            }
            for await ok in group {
                if ok { hadSuccess = true } else { hadFailure = true }
            }
        }
        guard !Task.isCancelled else { return .cancelled }
        if hadFailure { return hadSuccess ? .partialFailure : .failed }
        return hadSuccess ? .fetchedFresh : .reusedCache
    }

    private static func resyncWorkspaceWorkItems(
        workspaceJid jid: String,
        store: AppStore,
        client: HappyClawAPIClient
    ) async {
        guard !Task.isCancelled else { return }
        if let account = store.accountSession, !account.isClosed {
            await account.loadWorkspaceWorkItems(workspaceJid: jid, force: true)
        } else {
            await store.sharedData.workItemsStore.loadWorkspace(
                jid,
                force: true,
                scope: store.taskScope,
                client: client,
                canLoad: { [weak store] in
                    guard let store, store.taskScope.isActive else { return false }
                    return store.apiClient === client
                        && store.currentUser?.role != "guest"
                        && store.workspaces.first(where: { $0.jid == jid })?.workMode == "multi"
                },
                onUnauthorized: { [weak store] in
                    _ = store?.closeAccountSession(reason: .expired, authError: "登录已失效，请重新登录。")
                }
            )
        }
    }

    private static func resyncWorkspacesAndSessions(
        keys: Set<String>,
        store: AppStore,
        client: HappyClawAPIClient
    ) async -> HCRefreshOutcome {
        let scope = store.taskScope
        return await store.refreshCoalescer.runWithOutcome(key: "resync-workspaces-sessions", ttl: 5, force: false, now: store.now()) {
            do {
                let bulkFetch = SessionPagingCoordinator.beginBulkSessionFetch(store: store)
                let syncRev = store.activeEventRouter.beginSessionSyncRevision()
                defer {
                    SessionPagingCoordinator.endBulkSessionFetch(store: store, token: bulkFetch.token)
                    store.activeEventRouter.endSessionSyncRevision(syncRev.token)
                }
                let iconRevs = store.accountSession?.captureWorkspaceIconRevisions() ?? [:]
                let snapshot = try await client.fetchWorkspacesWithSessions(
                    includeSessions: true,
                    sessionsLimit: SessionListPaging.pageSize
                )
                guard scope.isActive, !Task.isCancelled, store.apiClient === client else { return .cancelled }

                let list = store.accountSession?.reconcileRefreshedWorkspaces(snapshot.workspaces, sinceIconRevisions: iconRevs) ?? snapshot.workspaces
                let confirmedList = store.accountSession?.confirmedWorkspacesSnapshot(from: list) ?? list
                // Stale-while-revalidate: never wipe existing workspaces if a partial/stub server
                // returned an empty envelope; still persist non-empty refreshes cleanly.
                if !list.isEmpty || store.workspaces.isEmpty {
                    store.workspaces = list
                    store.saveStateCacheIfChanged("workspaces", value: confirmedList)
                }

                var unbundledHadError = false
                if let bundled = snapshot.sessionsByWorkspace {
                    var pinsMutated = false
                    var rowsToCommit: [LocalSessionRow] = []
                    var replacedWorkspaceJids: Set<String> = []
                    var deletedSessionKeys: [String] = []
                    let commitNow = store.now()
                    for (jid, sessions) in bundled {
                        let rawPage = snapshot.sessionPagesByWorkspace?[jid]
                        let pageState = SessionListPaging.interpretBundled(
                            sessions: sessions,
                            page: rawPage
                        )
                        let isAuth = snapshot.authoritativeSessionWorkspaces.contains(jid) && !(pageState == nil && rawPage?.hasMore == true)
                        let startedRev = bulkFetch.revisions[jid] ?? 0
                        guard store.applyRefreshedSessionHead(
                            workspaceJid: jid,
                            head: sessions,
                            state: pageState,
                            sinceAgentStatusRevision: startedRev,
                            headSequence: bulkFetch.headSequence,
                            isAuthoritative: isAuth
                        ) else { continue }
                        let pinsBefore = store.pinnedSessionsByKey
                        let accepted = SessionPagingCoordinator.acceptedServerSessionsForPinReconciliation(
                            store: store, workspaceJid: jid, rawServerSessions: sessions, sinceAgentStatusRevision: startedRev
                        )
                        store.reconcileServerSessionPins(workspaceJid: jid, sessions: accepted)
                        if store.pinnedSessionsByKey != pinsBefore { pinsMutated = true }
                        let reconciled = store.sessionsByWorkspace[jid] ?? []
                        let reconciledIds = Set(reconciled.map(\.id))
                        for stale in sessions where !reconciledIds.contains(stale.id) {
                            deletedSessionKeys.append(SessionAddress.runtimeJid(workspaceJid: jid, sessionId: stale.id))
                        }
                        if isAuth && pageState == nil && rawPage?.hasMore != true {
                            replacedWorkspaceJids.insert(jid)
                        }
                        rowsToCommit.append(contentsOf: reconciled.map {
                            LocalSessionRow(workspaceJid: jid, session: $0, updatedAt: commitNow)
                        })
                    }
                    if pinsMutated {
                        store.pushCloudSnapshotIfEnabled()
                    }
                    store.saveStateCacheIfChanged("sessions_by_workspace", value: store.sessionsByWorkspace)
                    store.activeEventRouter.enqueueWorkspacesAndSessionsCommit(
                        workspaces: confirmedList.isEmpty ? nil : confirmedList,
                        sessions: rowsToCommit,
                        replacedWorkspaceJids: replacedWorkspaceJids,
                        deletedSessionKeys: deletedSessionKeys,
                        sinceSessionMutationRevision: syncRev.revision
                    )
                } else {
                    // Older server without bundled sessions: refresh only workspaces visible in scenes.
                    let visibleWorkspaces = Set(keys.map { SessionAddress.split($0).workspaceJid })
                    for jid in visibleWorkspaces.sorted() where !jid.isEmpty {
                        guard scope.isActive, !Task.isCancelled, store.apiClient === client else { return .cancelled }
                        do {
                            let fetch = SessionPagingCoordinator.beginWorkspaceSessionFetch(store: store, workspaceJid: jid)
                            let wsSyncRev = store.activeEventRouter.beginSessionSyncRevision()
                            defer {
                                SessionPagingCoordinator.endWorkspaceSessionFetch(store: store, workspaceJid: jid, token: fetch.token)
                                store.activeEventRouter.endSessionSyncRevision(wsSyncRev.token)
                            }
                            let window = try await AppStore.fetchSessionWindow(
                                client: client,
                                workspaceJid: jid,
                                minimumCount: store.sessionRefreshTarget(in: jid)
                            )
                            guard scope.isActive, !Task.isCancelled, store.apiClient === client else { return .cancelled }
                            guard store.applyRefreshedSessionHead(
                                workspaceJid: jid,
                                head: window.sessions,
                                state: window.state,
                                sinceAgentStatusRevision: fetch.revision,
                                headSequence: fetch.headSequence,
                                isAuthoritative: window.isAuthoritative
                            ) else { continue }
                            let accepted = SessionPagingCoordinator.acceptedServerSessionsForPinReconciliation(
                                store: store, workspaceJid: jid, rawServerSessions: window.sessions, sinceAgentStatusRevision: fetch.revision
                            )
                            store.reconcileServerSessionPins(workspaceJid: jid, sessions: accepted)
                            let reconciled = store.sessionsByWorkspace[jid] ?? []
                            let reconciledIds = Set(reconciled.map(\.id))
                            let deleted = window.sessions
                                .filter { !reconciledIds.contains($0.id) }
                                .map { SessionAddress.runtimeJid(workspaceJid: jid, sessionId: $0.id) }
                            let commitNow = store.now()
                            let replaced: Set<String> = (window.isAuthoritative && window.state == nil) ? [jid] : []
                            let latestConfirmed = store.accountSession?.confirmedWorkspacesSnapshot() ?? confirmedList
                            store.activeEventRouter.enqueueWorkspacesAndSessionsCommit(
                                workspaces: latestConfirmed.isEmpty ? nil : latestConfirmed,
                                sessions: reconciled.map {
                                    LocalSessionRow(workspaceJid: jid, session: $0, updatedAt: commitNow)
                                },
                                replacedWorkspaceJids: replaced,
                                deletedSessionKeys: deleted,
                                sinceSessionMutationRevision: wsSyncRev.revision
                            )
                        } catch {
                            unbundledHadError = true
                            HCDiagnosticSink.record(
                                category: .websocket,
                                level: .warning,
                                title: "SyncCoordinator unbundled session resync failed",
                                detail: "workspace=\(jid) error=\(error.localizedDescription)"
                            )
                        }
                    }
                    let finalConfirmed = store.accountSession?.confirmedWorkspacesSnapshot() ?? confirmedList
                    if !finalConfirmed.isEmpty {
                        store.activeEventRouter.enqueueWorkspacesAndSessionsCommit(
                            workspaces: finalConfirmed,
                            sessions: []
                        )
                    }
                }
                return unbundledHadError ? .partialFailure : .fetchedFresh
            } catch is CancellationError {
                return .cancelled
            } catch {
                HCDiagnosticSink.record(
                    category: .websocket,
                    level: .warning,
                    title: "SyncCoordinator workspace/session resync failed",
                    detail: error.localizedDescription
                )
                return .failed
            }
        }
    }

    /// Delta resync only appends rows past the cursor, so rows edited or retracted below it are corrected
    /// only by a latest page. Each session gets a latest page at least this often.
    nonisolated static let fullPageRefreshInterval: TimeInterval = 600

    nonisolated static func allowsDelta(lastFullPageAt: Date?, now: Date) -> Bool {
        guard let lastFullPageAt else { return false }
        return now.timeIntervalSince(lastFullPageAt) < fullPageRefreshInterval
    }

    /// Match the web client's MAX_REFRESH_PAGES budget (up to 200 messages).
    nonisolated static let deltaPageLimit = 50
    nonisolated static let maxDeltaPages = 4

    /// The newest confirmed `ingest_sequence` to resync after, or nil when only a latest page is safe
    /// (disk-cache placeholders still need replacing, or nothing confirmed is loaded).
    nonisolated static func deltaCursor(existing: [ChatMessage], hasPlaceholders: Bool) -> Int? {
        guard !hasPlaceholders else { return nil }
        return existing.lazy.filter { !SessionMessageDiskCachePolicy.isEphemeralMessage($0) }.compactMap(\.ingestSequence).max()
    }

    /// Confirmed rows already loaded plus the delta, oldest first; reconciled like a latest page that overlaps them.
    nonisolated static func mergeDelta(existing: [ChatMessage], delta: [ChatMessage]) -> [ChatMessage] {
        let deltaIds = Set(delta.map(\.id))
        let confirmed = existing.filter {
            !SessionMessageDiskCachePolicy.isEphemeralMessage($0) && $0.ingestSequence != nil && !deltaIds.contains($0.id)
        }
        return (confirmed + delta).sorted { ($0.ingestSequence ?? 0) < ($1.ingestSequence ?? 0) }
    }

    private static func resyncSession(
        key: String,
        domains: Set<HCSyncDomain>,
        store: AppStore,
        client: HappyClawAPIClient
    ) async -> [PullOutcome] {
        let (workspaceJid, sid) = SessionAddress.split(key)
        guard let sid else {
            if domains.contains(.followUps) { await store.loadFollowUps(for: key) }
            return []
        }
        let startUserEpoch = store.sharedData.messageCacheUserEpoch
        let sessionEpoch = store.sessionPaging.sessionIdentityEpochByKey[key] ?? 0
        let live = {
            !Task.isCancelled
                && store.apiClient === client
                && store.sharedData.messageCacheUserEpoch == startUserEpoch
                && (store.sessionPaging.sessionIdentityEpochByKey[key] ?? 0) == sessionEpoch
        }
        let liveGen = store.currentLiveMessageGen(for: key)
        let fetchTicket = store.sharedData.threadLedger.beginFetch(for: key, at: store.now())
        let followUpTicket = domains.contains(.followUps)
            ? store.sharedData.threadLedger.beginFollowUpFetch(for: key)
            : nil

        let refresh = MessagePageRefresh(store: store, key: key)
        async let pageResult: MessagePageRefresh.Result? = {
            guard domains.contains(.messages) else { return nil }
            do {
                return try await refresh.fetch(client: client, workspaceJid: workspaceJid, sessionId: sid)
            } catch {
                HCDiagnosticSink.record(
                    category: .websocket,
                    level: .warning,
                    title: "SyncCoordinator message resync failed",
                    detail: "session=\(key) error=\(error.localizedDescription)"
                )
                return nil
            }
        }()
        async let followUpsResult: [QueuedFollowUp]? = {
            guard domains.contains(.followUps) else { return nil }
            do {
                return try await client.fetchFollowUps(chatJid: key)
            } catch {
                HCDiagnosticSink.record(
                    category: .websocket,
                    level: .warning,
                    title: "SyncCoordinator follow-ups resync failed",
                    detail: "session=\(key) error=\(error.localizedDescription)"
                )
                return nil
            }
        }()
        async let contextResult: ContextUsage? = {
            guard domains.contains(.contextUsage) else { return nil }
            do {
                return try await client.fetchContextUsage(workspaceJid: workspaceJid, sessionId: sid)
            } catch {
                HCDiagnosticSink.record(
                    category: .websocket,
                    level: .warning,
                    title: "SyncCoordinator context-usage resync failed",
                    detail: "session=\(key) error=\(error.localizedDescription)"
                )
                return nil
            }
        }()

        var outcomes: [PullOutcome] = []
        if let page = await pageResult, live() {
            applyResyncPage(page, for: key, store: store, liveGen: liveGen, ticket: fetchTicket)
            // Pass the unmerged REST rows through the router's normal coverage and replay path.
            let appliedSeq = store.sharedData.threadLedger.appliedFetchSeq(for: key)
            if page.isLatestPage, appliedSeq <= fetchTicket.seq, store.activeEventRouter.isBufferingForResync {
                let backfill = ResyncBackfillPage(
                    sessionKey: key, messages: page.messages, hasMore: page.hasMore,
                    coveredRange: EventRouter.inferCoverageInterval(from: page.messages)
                )
                outcomes.append(.latest(PulledPage(page: backfill, appliedSeq: appliedSeq)))
            }
        }
        if let items = await followUpsResult, let followUpTicket, live() {
            SocketEventProjector(store: store).applyFetchedFollowUps(items, ticket: followUpTicket, for: key)
        }
        if let usage = await contextResult, live() {
            store.contextUsageBySessionKey[key] = usage
        }
        return live() ? outcomes : []
    }

    static func applyResyncPage(
        _ page: MessagePageRefresh.Result,
        for key: String, store: AppStore, liveGen: UInt64,
        ticket: ThreadStateLedger.FetchTicket
    ) {
        // An empty page never wipes confirmed live messages, but replaces disk-cache placeholders.
        guard !page.messages.isEmpty || !(store.cachePlaceholderIdsBySessionKey[key]?.isEmpty ?? true) else { return }
        _ = SocketEventProjector(store: store).applyMessagesPage(
            fresh: page.messages, hasMore: page.hasMore, for: key, startedAtLiveGen: liveGen, ticket: ticket, delta: page.delta
        )
    }
}
