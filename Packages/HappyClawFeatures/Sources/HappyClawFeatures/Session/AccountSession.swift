import Foundation
import Observation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

/// Single-account runtime scope shared by all windows of the process (RFC-0001 §3.2 / #82).
///
/// Ownership rules:
/// - Created when restoring saved credentials (`state == .restoring`) or committing an interactive
///   login / Demo session (`state == .live`).
/// - Owns one `AccountTaskScope`, one transport pair (`HappyClawTransports`), and during Stage 1–2
///   migration, one non-cloned `AppStore` facade.
/// - `close(reason:)` is the sole, idempotent teardown entry point: stops sync, cancels and drains
///   `taskScope` until `activeTaskCount == 0`, closes the WebSocket, finalizes any mounted `LocalStore`
///   per `AccountCloseReason`, and revokes server session / APNs tokens when required.
/// - Exposes clean mount points for `#111` (`eventRouter`), `#80` (`syncCoordinator`),
///   `#113` (`localStore`), and `#98` (`authController`).
@MainActor
@Observable
public final class AccountSession: Identifiable {
    public let id: AccountSessionID
    public let taskScope: AccountTaskScope
    public let transports: HappyClawTransports
    public let store: AppStore

    public private(set) var state: AccountSessionState
    public private(set) var serverURL: String
    public private(set) var username: String?
    /// Live reactive snapshot of persisted sessions observed via `LocalStoreReader.observeSessions()` (D10).
    public internal(set) var observedSessions: [LocalSessionRow] = []
    /// Live reactive count of pending outbox entries observed via `LocalStoreReader.observeOutbox()` (D10).
    public internal(set) var observedOutboxCount: Int = 0
    public private(set) var voiceTranscriptionStatus = AudioTranscribeStatus(configured: false)
    let agentDirectory = AgentDirectory()
    public let workspaceSidebarPrefs: WorkspaceSidebarPrefsStore
    @ObservationIgnored var iconEdits: [String: WorkspaceIconEditState] = [:]
    @ObservationIgnored var iconEditEpoch: UInt64 = 0
    public let automationsStore: AutomationsStore
    let workItemsStore: WorkItemsStore
    public let backgroundTasksStore = BackgroundTasksStore()
    /// Markdown image bytes for this account only; dropped with the session.
    @ObservationIgnored var fileCacheBinding: (String, FileETagDiskCache)?
    @ObservationIgnored var fileCacheBaseDirectory = URL.cachesDirectory
    @ObservationIgnored var transportChatJid: String?
    @ObservationIgnored let markdownImageStore = MarkdownImageStore()
    /// Account-scoped Stop ↔ Send anti-mistap & 10s stop-patience controller shared across all open windows.
    @ObservationIgnored public internal(set) var stopSendGuard = HCStopSendGuardController()
    /// Touch-down session prefetch coordinator scoped to this account's taskScope (PM-487).
    @ObservationIgnored let sessionPressPrefetcher = SessionPressPrefetchCoordinator()

    // MARK: - Next-Baton Mount Points (#113 / #111 / #80 / #98)

    // Only HappyClawFeatures internals may replace these mounts.
    /// Account-scoped SQLite store mounted by `#113`.
    @ObservationIgnored public internal(set) var localStore: LocalStore?
    /// Single-writer event router mounted by `#111` (sole gateway to `LocalStore` writes).
    @ObservationIgnored public internal(set) var eventRouter: (any AccountSessionEventRouterHook)?
    /// Unified sync coordinator mounted by `#80`.
    @ObservationIgnored public internal(set) var syncCoordinator: (any AccountSessionSyncCoordinatorHook)?
    /// Account-scoped auth & AppLock controller mounted by `#98`.
    @ObservationIgnored public internal(set) var authController: (any AccountSessionAuthControllerHook)?
    var liveActivityCoordinator: LiveActivityController? { store.sharedData.pushController }

    /// Concrete `EventRouter` instance mounted on this session (`#111`).
    @ObservationIgnored public let mountedEventRouter: EventRouter
    /// Concrete `SyncCoordinator` instance mounted on this session (`#80`).
    @ObservationIgnored public let mountedSyncCoordinator: SyncCoordinator

    struct PendingDiskLocalStoreResetTarget: Sendable {
        let account: AccountIdentityKey
        let rootDirectory: URL?
    }

    @ObservationIgnored var pendingDiskResetTarget: PendingDiskLocalStoreResetTarget?
    @ObservationIgnored var pendingPreMountDiskWipe = false
    @ObservationIgnored var pendingPreMountQuarantineOutbox = false
    @ObservationIgnored var isMountingLocalStore = false
    @ObservationIgnored var localStoreMountFailed = false
    @ObservationIgnored var quarantinedLegacyOutbox = false
    @ObservationIgnored var userChangeLocalStoreResetTask: Task<Void, Never>?
    #if DEBUG
    /// Debug-only deterministic synchronization hooks for unit-testing in-flight `user.id` reset
    /// races and fail-closed disk-wipe error handling without widening Release mutable state.
    @ObservationIgnored var userChangeLocalStoreResetBeforeReopenHook: (@Sendable () async -> Void)?
    @ObservationIgnored var localStoreOpenBeforeReturnHook: (@Sendable () async -> Void)?
    @ObservationIgnored var localStoreWipeOverride: (@Sendable (LocalStore) async throws -> Void)?
    @ObservationIgnored var inMemoryLocalStoreOpenOverride: ((AccountIdentityKey) throws -> LocalStore)?
    #endif

    @ObservationIgnored private var closeTask: Task<Void, Never>?

    public init(
        id: AccountSessionID = AccountSessionID(),
        state: AccountSessionState = .live,
        serverURL: String = "",
        username: String? = nil,
        transports: HappyClawTransports,
        store: AppStore,
        taskScope: AccountTaskScope? = nil,
        localStore: LocalStore? = nil
    ) {
        self.id = id
        self.state = state
        self.serverURL = serverURL
        self.username = username
        self.transports = transports
        self.taskScope = taskScope ?? store.taskScope
        self.store = store
        self.workspaceSidebarPrefs = WorkspaceSidebarPrefsStore(
            userDefaults: store.userDefaults, namespace: store.identityNamespace,
            userId: store.sharedData.cachedAccountUserId ?? store.currentUser?.id,
            isPersistent: transports.persistsState
        )
        self.automationsStore = store.sharedData.automationsStore
        self.workItemsStore = store.sharedData.workItemsStore
        self.localStore = localStore

        let router = store.sharedData.eventRouter
        router.projectionSink = store
        router.onBeforeSessionRemovalPersist = { [weak store] in
            store?.apiClient?.invalidateResponseCacheSoon(forMutationPath: "/api/groups")
        }
        self.mountedEventRouter = router
        self.eventRouter = router

        let coordinator = store.resume.coordinator
        self.mountedSyncCoordinator = coordinator
        self.syncCoordinator = coordinator
        router.onTransportCursorMutation = { [weak self] seq, streamId, generation in
            guard let self, !self.isClosed, let ws = self.store.wsClient else { return }
            if let seq {
                await ws.acknowledgeCommittedCursor(seq: seq, streamId: streamId, generation: generation)
            } else {
                await ws.invalidateResumeCursor(generation: generation)
            }
        }
        coordinator.onForegroundHousekeeping = { [weak self] in
            guard let self, !self.isClosed, self.taskScope.isActive else { return }
            guard case .connected = self.store.connectionState, self.apiClient != nil else { return }
            await self.refreshVoiceTranscriptionStatus()
        }

        store.bind(to: self)
        store.sharedData.socketInstalled = { [weak self] in
            guard let self, self.transportChatJid != nil else { return }
            self.syncChatSelection()
        }
        // Interactive sign-in creates the account before activating the store identity.
        rebindWorkspacePreferences()
        if let localStore {
            router.bind(localStore: localStore)
            self.taskScope.spawnKeyed("localstore-initial-attach") { [weak self, weak router] in
                guard let self, let router, !self.isClosed, self.localStore === localStore else { return }
                await router.attach(localStore: localStore)
            }
        }
    }

    /// Concrete single-writer `EventRouter` owned by this `AccountSession`.
    public var activeEventRouter: EventRouter {
        mountedEventRouter
    }

    public var isResyncInFlight: Bool {
        mountedSyncCoordinator.isResyncInFlight
    }

    public func isSessionContentLoadOrResyncInFlight(for sessionKey: String) -> Bool {
        store.sessionContentLoadsInFlight.contains(sessionKey)
            || store.resume.isSessionMessageResyncInFlight(for: sessionKey)
    }

    public var isClosed: Bool {
        state == .closing || state == .closed
    }

    public var isEphemeral: Bool {
        !transports.persistsState
    }

    public var apiClient: HappyClawAPIClient? {
        store.apiClient
    }

    public var wsClient: HappyClawWebSocketClient? {
        store.wsClient
    }

    /// 能力探测与上传都绑定发起请求的账号和客户端；旧账号结果不得写回。
    func refreshVoiceTranscriptionStatus() async {
        guard taskScope.isActive, !isClosed else { return }
        guard let client = apiClient else {
            voiceTranscriptionStatus = AudioTranscribeStatus(configured: false)
            return
        }
        let status = await client.fetchAudioTranscribeStatus()
        guard taskScope.isActive, !isClosed, apiClient === client else { return }
        voiceTranscriptionStatus = status
    }

    func scheduleVoiceTranscriptionProbe() {
        guard !isClosed, taskScope.isActive else { return }
        _ = mountedSyncCoordinator.triggerForegroundHousekeeping(isInitial: true)
        _ = store.appEnvironment?.scheduleNotificationBootstrapIfNeeded(for: self)
    }

    func seedVoiceTranscriptionStatus(_ status: AudioTranscribeStatus) {
        guard taskScope.isActive, !isClosed else { return }
        voiceTranscriptionStatus = status
    }

    func transcribeVoiceAudio(wavData: Data, language: String?, prompt: String?) async throws -> String {
        guard taskScope.isActive, !isClosed else { throw CancellationError() }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let transcript = try await client.transcribeAudioOnServer(wavData: wavData, language: language, prompt: prompt)
        guard taskScope.isActive, !isClosed, apiClient === client else { throw CancellationError() }
        return transcript.text
    }

    public var resume: AppResumeController {
        store.resume
    }

    public var localStoreReader: LocalStoreReader? {
        localStore?.reader
    }

    public var descriptor: AccountSessionDescriptor {
        let resolvedServer = serverURL.isEmpty ? store.serverURLString : serverURL
        let resolvedUser = username ?? store.currentUser?.username
        let identity: AccountIdentityKey?
        if let resolvedUser, !resolvedServer.isEmpty {
            identity = try? AccountIdentityKey(serverURL: resolvedServer, userId: resolvedUser)
        } else {
            identity = nil
        }
        return AccountSessionDescriptor(
            id: id,
            identity: identity,
            serverURL: resolvedServer,
            username: resolvedUser,
            isEphemeral: isEphemeral
        )
    }

    /// Transitions a cold-start `.restoring` session to `.live` in place without changing `id`
    /// (zero `.id` view-tree remounts during cold launch — RFC-0001 Amendment 1 §3 / 6.10).
    public func markLive(serverURL: String? = nil, username: String? = nil) {
        guard !isClosed else { return }
        let wasRestoring = (state == .restoring)
        if let serverURL, !serverURL.isEmpty { self.serverURL = serverURL }
        if let username, !username.isEmpty { self.username = username }
        rebindWorkspacePreferences()
        state = .live
        if wasRestoring { liveActivityCoordinator?.resume() }
    }

    func rebindWorkspacePreferences(userId: String? = nil) {
        let namespace = if let username, !username.isEmpty, !serverURL.isEmpty {
            AppStore.namespace(serverURL: serverURL, username: username)
        } else {
            store.identityNamespace
        }
        workspaceSidebarPrefs.rebindNamespace(
            namespace, userId: userId ?? store.sharedData.cachedAccountUserId ?? store.currentUser?.id
        )
        syncMarkdownRemoteDiskCache(userId: userId ?? store.sharedData.cachedAccountUserId ?? store.currentUser?.id)
    }

    public func markLocked() {
        guard !isClosed else { return }
        state = .locked
    }

    /// Forwards an app-level phase transition from `SceneRegistry` to the active sync controller.
    public func handleAppPhaseTransition(
        _ transition: HCAppPhaseTransition,
        visibleSessionKeys: Set<String>
    ) {
        guard !isClosed else { return }
        if let syncCoordinator {
            syncCoordinator.handleAppPhaseTransition(transition, visibleSessionKeys: visibleSessionKeys)
        } else {
            store.resume.applyTransition(transition, visibleSessionKeys: visibleSessionKeys)
        }
    }

    /// Sole, idempotent teardown entry point for this account scope (RFC-0001 Amendment 1 §3 / #82).
    ///
    /// Order:
    /// 1. Mark `.closing` and stop sync/resume convergence.
    /// 2. Synchronously cancel `taskScope` and capture live socket/client/store teardown context.
    /// 3. Asynchronously await all owned tasks (`taskScope.cancelAllAndWait()` → `activeTaskCount == 0`),
    ///    stop mounted hooks (`syncCoordinator`, `eventRouter`, `authController`), disconnect WebSocket,
    ///    finalize `localStore` per `reason.localStoreEndReason`, and revoke server session if required.
    @discardableResult
    public func close(reason: AccountCloseReason) -> Task<Void, Never> {
        if let existing = closeTask {
            return existing
        }
        state = .closing
        sessionPressPrefetcher.reset()
        stopSendGuard.reset()
        voiceTranscriptionStatus = AudioTranscribeStatus(configured: false)
        backgroundTasksStore.reset()
        workspaceSidebarPrefs.clearInMemory()
        if store.appEnvironment?.currentSession === self {
            APNsPushCenter.shared.clearServerRegistration()
        }
        let scope = taskScope
        let mountedLocalStore = localStore
        let routerHook = eventRouter
        let mountedSync = syncCoordinator
        let mountedAuth = authController
        self.mountedEventRouter.beginStopping()
        localStore = nil
        eventRouter = nil
        syncCoordinator = nil
        authController = nil
        let pendingDiskResetRoot = pendingDiskResetTarget?.rootDirectory
        pendingDiskResetTarget = nil
        pendingPreMountDiskWipe = false
        pendingPreMountQuarantineOutbox = false
        isMountingLocalStore = false
        userChangeLocalStoreResetTask = nil
        #if DEBUG
        userChangeLocalStoreResetBeforeReopenHook = nil
        localStoreOpenBeforeReturnHook = nil
        localStoreWipeOverride = nil
        inMemoryLocalStoreOpenOverride = nil
        #endif

        let pendingWipeDefaultsKey = (store.persistsSessionState && store.identityNamespace != "signed-out")
            ? store.scopedDefaultsKey(AppStore.pendingLocalStoreDiskWipeDefaultsKey)
            : nil
        let pendingQuarantineDefaultsKey = (store.persistsSessionState && store.identityNamespace != "signed-out")
            ? store.scopedDefaultsKey(AccountOwnershipGuard.pendingLocalStoreQuarantineDefaultsKey)
            : nil
        let ownerKey = store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey)
        let verifiedOwner = store.ownership.verifiedUserId
        let outbox = store.outboxDirectory
        let allowsDiskLocalStore = store.appEnvironment?.allowsDiskLocalStore ?? true
        let localStoreRootDirectory = pendingDiskResetRoot ?? store.appEnvironment?.localStoreRootDirectory
        let resolvedServer = serverURL.isEmpty ? store.serverURLString : serverURL
        let resolvedUser = username ?? store.currentUser?.username
        let userDefaults = store.userDefaults
        let fileCache = fileETagCache
        let remoteImageDiskCache = markdownImageStore.boundRemoteDiskCache
        let shouldClearRemoteImageDisk: Bool = switch reason {
        case .signOut, .switchAccount: true
        case .enterDemo, .expired, .cancelled: false
        }
        markdownImageStore.resetAll()
        let teardown = store.prepareForSessionClose(reason: reason)
        scope.cancelAll()

        let task = Task { @MainActor [weak self] in
            // Disconnect WebSocket first so `wsListenerTask`'s `for await event in stream` exits
            // cleanly instead of deadlocking `scope.cancelAllAndWait()`.
            await teardown.disconnectSocket()
            await scope.cancelAllAndWait()
            await teardown.clearFileCacheIfNeeded(fileCache)
            if shouldClearRemoteImageDisk, let remoteImageDiskCache {
                await OffMainWork.run(priority: .utility) {
                    remoteImageDiskCache.removeAll()
                }
            }
            await mountedSync?.stop()
            await routerHook?.stop()
            await mountedAuth?.stop()
            await teardown.finishNetworkRevocation()
            var sqliteConfirmedAbsent = false
            if let mountedLocalStore, !mountedLocalStore.isClosed, let endReason = reason.localStoreEndReason {
                do {
                    let outcome: SessionEndOutcome
                    if endReason == .signOut(forceDiscardOutbox: true) {
                        outcome = try await mountedLocalStore.retireAccountDirectory(
                            quarantinePendingOutbox: verifiedOwner == nil
                        )
                    } else {
                        outcome = try await mountedLocalStore.end(endReason)
                    }
                    if mountedLocalStore.databaseURL != nil {
                        if case .deletedDirectory = outcome {
                            sqliteConfirmedAbsent = true
                        }
                    } else {
                        sqliteConfirmedAbsent = AccountOwnershipGuard.isDiskLocalStoreAbsent(
                            allowsDiskLocalStore: allowsDiskLocalStore,
                            serverURL: resolvedServer,
                            username: resolvedUser,
                            rootDirectory: localStoreRootDirectory
                        )
                    }
                    if case .signOut = reason, sqliteConfirmedAbsent, let pendingWipeDefaultsKey {
                        userDefaults.removeObject(forKey: pendingWipeDefaultsKey)
                        if let pendingQuarantineDefaultsKey {
                            userDefaults.removeObject(forKey: pendingQuarantineDefaultsKey)
                        }
                    }
                    if case let .signOutBlockedByPendingOutbox(pendingCount) = outcome {
                        HCDiagnosticSink.record(
                            category: .app,
                            level: .warning,
                            title: "LocalStore sign-out preserved directory due to pending outbox",
                            detail: "session=\(self?.id.description ?? "nil") pendingCount=\(pendingCount)"
                        )
                    }
                } catch {
                    AccountSession.closeLocalStoreLoggingFailure(mountedLocalStore, context: "session finalization")
                    HCDiagnosticSink.record(
                        category: .app,
                        level: .error,
                        title: "LocalStore finalization failed during AccountSession.close",
                        detail: "session=\(self?.id.description ?? "nil") reason=\(reason) error=\(error.localizedDescription)"
                    )
                }
            } else if let mountedLocalStore, !mountedLocalStore.isClosed {
                do {
                    try mountedLocalStore.close()
                } catch {
                    HCDiagnosticSink.record(
                        category: .app,
                        level: .error,
                        title: "LocalStore close failed during AccountSession.close",
                        detail: "session=\(self?.id.description ?? "nil") reason=\(reason) error=\(error.localizedDescription)"
                    )
                }
            } else if case .signOut = reason {
                sqliteConfirmedAbsent = AccountOwnershipGuard.isDiskLocalStoreAbsent(
                    allowsDiskLocalStore: allowsDiskLocalStore,
                    serverURL: resolvedServer,
                    username: resolvedUser,
                    rootDirectory: localStoreRootDirectory
                )
                if sqliteConfirmedAbsent, let pendingWipeDefaultsKey {
                    userDefaults.removeObject(forKey: pendingWipeDefaultsKey)
                    if let pendingQuarantineDefaultsKey {
                        userDefaults.removeObject(forKey: pendingQuarantineDefaultsKey)
                    }
                }
            }
            if case .signOut = reason,
               sqliteConfirmedAbsent,
               pendingWipeDefaultsKey != nil,
               outbox.map(OwnedOutbox.confirmedAbsent) ?? true {
                userDefaults.removeObject(forKey: ownerKey)
            }
            self?.state = .closed
        }
        closeTask = task
        return task
    }

    public func closeAndWait(reason: AccountCloseReason) async {
        await close(reason: reason).value
    }

    var hasPendingLocalStoreDiskWipe: Bool {
        pendingPreMountDiskWipe || store.hasPersistedPendingLocalStoreDiskWipe()
    }

    var shouldQuarantinePendingLocalStoreOutbox: Bool {
        pendingPreMountQuarantineOutbox || store.hasPersistedPendingLocalStoreQuarantine()
    }

    var shouldAbortLocalStoreMount: Bool {
        isClosed || activeEventRouter.isStopped || Task.isCancelled || !taskScope.isActive
    }

    /// Drainers must already be detached. An ownerless queue retires with its
    /// whole database directory, including any WAL files.
    func retireStaleDiskLocalStore(_ staleStore: LocalStore, quarantinePendingOutbox: Bool = false) async throws -> Int {
        do {
            let discardedOutbox = try await staleStore.reader.pendingOutboxCount()
            #if DEBUG
            if let override = localStoreWipeOverride {
                try await override(staleStore)
                return discardedOutbox
            }
            #endif
            if case .preservedDirectory = try await staleStore.retireAccountDirectory(
                quarantinePendingOutbox: quarantinePendingOutbox
            ) {
                quarantinedLegacyOutbox = true
                return 0
            }
            return discardedOutbox
        } catch {
            localStoreMountFailed = true
            Self.closeLocalStoreLoggingFailure(staleStore, context: "retireStaleDiskLocalStore end failure")
            throw error
        }
    }

    func openInMemoryLocalStore(account: AccountIdentityKey) throws -> LocalStore {
        #if DEBUG
        if let override = inMemoryLocalStoreOpenOverride {
            return try override(account)
        }
        #endif
        return try LocalStore.openInMemory(account: account)
    }

    func sendTestAPNsPush() async {
        guard !isClosed, let client = store.apiClient else { return }
        let result = await client.sendTestAPNsPush()
        guard !isClosed else { return }
        APNsPushCenter.shared.updateServerRegistrationMessage(result.message)
        store.showToast(result.message)
    }

    nonisolated static func closeLocalStoreLoggingFailure(_ store: LocalStore?, context: String) {
        guard let store, !store.isClosed else { return }
        do {
            try store.close()
        } catch {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Failed to close LocalStore (\(context))",
                detail: error.localizedDescription
            )
        }
    }
}
