import Foundation
import Observation
import HappyClawCore
import HappyClawDemo
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

/// Process-level, account-independent application environment (RFC-0001 §3.2, Amendment 2 §4.1).
///
/// Owns:
/// - App-wide services & preferences (Keychain, UserDefaults, CloudSync, `HappyClawTransports`,
///   `SceneRegistry`, appearance, haptics, voice preferences, saved server bookmarks).
/// - The single active `AccountSession?` shared by all windows of the process.
/// - Lightweight `SceneSession` registration and deterministic route dispatch across windows.
@MainActor
@Observable
public final class AppEnvironment {
    /// Process-level reference for OS entry points (App Intents, APNs callbacks) so they always
    /// read `currentSession` and route through `sceneRegistry` instead of pinning a static `AppStore`.
    public static weak var active: AppEnvironment?

    public let keychain: any CredentialStoring
    public let userDefaults: UserDefaults
    public let cloudStore: any KeyValueCloudStoring
    public let transports: HappyClawTransports
    public let stateCacheRootDirectory: URL?
    public let localStoreRootDirectory: URL?
    public let outboxRootDirectory: URL?
    public let outboxRetryDelays: [Duration]
    public let isNetworkSatisfied: @MainActor () -> Bool
    public let now: @Sendable () -> Date
    public let enableWebSocket: Bool
    public let enableMessageDiskCache: Bool?
    public let voiceRecordingHost: HCVoiceRecordingHost
    public let preferences: PreferencesStore
    public var voicePreferences: HCVoicePreferences {
        get { preferences.voicePreferences }
        set { preferences.voicePreferences = newValue }
    }

    /// `true` when real persistent accounts should open on-disk SQLite databases (either under an
    /// explicit `localStoreRootDirectory` in tests, or `<Application Support>/HappyClaw/Accounts`
    /// in production when no isolated `stateCacheRootDirectory` test sandbox was supplied).
    var allowsDiskLocalStore: Bool {
        localStoreRootDirectory != nil || stateCacheRootDirectory == nil
    }

    public let sceneRegistry: SceneRegistry

    /// Currently active account session (nil while signed out). All open windows share this instance.
    public private(set) var currentSession: AccountSession?
    /// Fresh unauthenticated store backing `ServerLoginView` whenever `currentSession == nil`.
    public private(set) var signedOutStore: AppStore
    /// Unique identifier bumped whenever transitioning to signed-out so `.id(rootSubtreeID)` tears
    /// down the previous account's view subtree cleanly.
    public private(set) var signedOutSubtreeID: UUID = UUID()

    @ObservationIgnored private var sceneSessionsByID: [SceneID: WeakSceneSession] = [:]
    @ObservationIgnored let wireSystemServices: Bool
    @ObservationIgnored let notificationBootstrap = HCNotificationBootstrapState()
    /// Only a session created from saved credentials may resume a protected-data intent.
    @ObservationIgnored private(set) var restoredAccountSessionID: AccountSessionID?
    /// In-flight cold-start credential restore task so background APNs quick actions can await
    /// `.authenticating → .connected` before falling back.
    @ObservationIgnored var initialRestoreTask: Task<Void, Never>?

    public init(
        keychain: any CredentialStoring = KeychainStore(),
        userDefaults: UserDefaults = .standard,
        cloudStore: any KeyValueCloudStoring = UbiquitousKeyValueStoreAdapter(),
        urlSession: URLSession = HappyClawAPIClient.defaultSession,
        httpTransport: (any HTTPTransport)? = nil,
        eventTransport: (any EventTransport)? = nil,
        transports: HappyClawTransports? = nil,
        stateCacheDirectory: URL? = nil,
        localStoreRootDirectory: URL? = nil,
        outboxDirectory: URL? = nil,
        outboxRetryDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(8)],
        isNetworkSatisfied: (@MainActor () -> Bool)? = nil,
        now: (@Sendable () -> Date)? = nil,
        autoRestore: Bool = true,
        enableWebSocket: Bool = true,
        enableMessageDiskCache: Bool? = nil,
        voiceRecordingHost: HCVoiceRecordingHost = HCVoiceRecordingHost(),
        registerAsActive: Bool = true,
        wireSystemServices: Bool = true
    ) {
        self.keychain = keychain
        self.userDefaults = userDefaults
        self.cloudStore = cloudStore
        if let transports {
            self.transports = transports
        } else {
            self.transports = HappyClawTransports(
                http: httpTransport ?? URLSessionHTTPTransport(session: urlSession),
                events: eventTransport ?? URLSessionEventTransport(),
                enableResponseCacheByDefault: httpTransport == nil && urlSession === HappyClawAPIClient.defaultSession,
                persistsState: true
            )
        }
        self.stateCacheRootDirectory = stateCacheDirectory
        self.localStoreRootDirectory = localStoreRootDirectory
        self.outboxRootDirectory = outboxDirectory
        self.outboxRetryDelays = outboxRetryDelays
        self.isNetworkSatisfied = isNetworkSatisfied ?? { @MainActor in HCNetworkPathMonitor.shared.isSatisfied }
        let clock = now ?? Date.init
        self.now = clock
        self.enableWebSocket = enableWebSocket
        self.enableMessageDiskCache = enableMessageDiskCache
        self.voiceRecordingHost = voiceRecordingHost
        self.preferences = PreferencesStore(userDefaults: userDefaults, now: clock, cloudStore: cloudStore,
                                            defaultKeychainSync: keychain.isSynchronizableStored)
        self.wireSystemServices = wireSystemServices
        self.sceneRegistry = SceneRegistry(now: clock)

        let initialSignedOut = Self.makeStore(
            keychain: keychain,
            userDefaults: userDefaults,
            cloudStore: cloudStore,
            transports: self.transports,
            stateCacheDirectory: stateCacheDirectory,
            outboxDirectory: outboxDirectory,
            outboxRetryDelays: outboxRetryDelays,
            isNetworkSatisfied: self.isNetworkSatisfied,
            now: clock,
            enableWebSocket: enableWebSocket,
            enableMessageDiskCache: enableMessageDiskCache,
            preferences: preferences,
            sceneRegistry: self.sceneRegistry
        )
        self.signedOutStore = initialSignedOut
        initialSignedOut.appEnvironment = self
        preferences.onLocalChange = { [weak self] in self?.activeStore.pushCloudSnapshotIfEnabled() }
        preferences.onCloudSyncRequested = { [weak self] feedback in self?.activeStore.syncWithCloudNow(showFeedback: feedback) }
        preferences.changeKeychainSync = { [weak self] enabled in
            guard let self, self.activeStore.persistsSessionState else {
                throw PreferencesStore.KeychainSyncChangeError.unavailableInCurrentSession
            }
            try self.keychain.setSynchronizable(enabled)
        }
        preferences.onKeychainSyncError = { [weak self] in self?.activeStore.showToast($0) }

        // The hang watchdog is process-level diagnostics, not foreground sync: it lives here rather
        // than in `SyncCoordinator` because HappyClawSession may not import HappyClawDiagnostics.
        // Paused once every scene is in the background (the throttled main thread would answer
        // every ping late); back on at the first active scene, including after a background launch.
        self.sceneRegistry.onActiveSceneChange = { [weak self] active in
            if active {
                HCHangWatchdog.shared.setAppActive(true)
                self?.handleActiveSceneForNotificationBootstrap()
            }
        }
        self.sceneRegistry.onPhaseTransition = { [weak self] transition in
            if transition == .suspended { HCHangWatchdog.shared.setAppActive(false) }
            guard let self else { return }
            self.currentSession?.handleAppPhaseTransition(
                transition,
                visibleSessionKeys: self.sceneRegistry.visibleSessionKeys
            )
            if transition == .resumed, let session = self.currentSession {
                _ = self.scheduleNotificationBootstrapIfNeeded(for: session)
            }
        }

        if registerAsActive {
            Self.active = self
        }

        if wireSystemServices {
            installSystemCallbacks()
        }

        if autoRestore {
            bootstrapInitialSession()
        }
    }

    /// Store backing the root view: the active `AccountSession.store` when signed in / restoring,
    /// or the fresh `signedOutStore` when signed out.
    public var activeStore: AppStore {
        currentSession?.store ?? signedOutStore
    }

    /// Stable subtree identity bound via `.id(environment.rootSubtreeID)` in `HappyClawSceneView`.
    ///
    /// - Cold start: remains constant across `restoring → live` (zero remounts).
    /// - Sign-out / account switch (A → B → A): changes to a brand-new UUID so SwiftUI tears down
    ///   and recreates the entire account subtree.
    public var rootSubtreeID: UUID {
        currentSession?.id.rawValue ?? signedOutSubtreeID
    }

    public var appearance: AppearancePreferences {
        get { preferences.appearance }
        set { preferences.appearance = newValue }
    }

    // MARK: - SceneSession Management

    public func makeSceneSession(id: SceneID = SceneID(), isMainWindow: Bool = true) -> SceneSession {
        pruneDeadScenes()
        let scene = SceneSession(
            id: id,
            environment: self,
            accountSession: currentSession,
            isMainWindow: isMainWindow
        )
        sceneSessionsByID[id] = WeakSceneSession(scene)
        return scene
    }

    public func sceneSession(for id: SceneID) -> SceneSession? {
        pruneDeadScenes()
        return sceneSessionsByID[id]?.value
    }

    public var liveSceneSessions: [SceneSession] {
        pruneDeadScenes()
        return sceneSessionsByID.values.compactMap(\.value)
    }

    func unregisterSceneSession(_ scene: SceneSession) {
        sceneSessionsByID.removeValue(forKey: scene.id)
        sceneRegistry.remove(scene: scene.id)
        syncLaunchGuardWithProcessPhase()
        currentSession?.reconcileTransportVisibility(activatedKey: nil, registry: sceneRegistry)
    }

    @ObservationIgnored public var launchGuard: HCLaunchGuard = .shared

    /// Single entry point invoked by `HappyClawSceneView` whenever a window's `scenePhase` changes.
    public func handleScenePhaseChange(scene: SceneSession, phase: HCScenePhase) {
        if phase == .background {
            scene.voiceDictation.cancel()
        }
        // Fallback for R0-6.5: the protected-data notification does not exist on macOS and may fire
        // before the observer is installed, so a window becoming active retries a deferred restore.
        if phase == .active, awaitingProtectedData {
            _ = protectedDataDidBecomeAvailable()
        }

        // If a push notification or deep link parked a `.session` route while the app was in the
        // background, pre-select that session on the activating main window BEFORE folding `.active`
        // into `SceneRegistry` so the single foreground `AppResumeController` resync includes it
        // with zero duplicate REST fetch (P0-4).
        var deferredEntryForPostResume: PendingSceneRoute?
        var consumedSessionRouteBeforeResume = false
        if phase == .active,
           scene.isMainWindow,
           !AppLockCoordinator.shared.isLocked,
           let session = currentSession,
           !session.isClosed,
           case .connected = session.store.connectionState,
           let pending = sceneRegistry.pendingRouteEntry(
               for: session.id,
               allowSignedOutRoute: !session.isEphemeral
           ) {
            if case let .session(workspace, sessionId) = pending.route {
                _ = sceneRegistry.takePendingRouteEntry(
                    for: session.id,
                    allowSignedOutRoute: !session.isEphemeral
                )
                let key = scene.applySessionSelection(
                    workspaceJid: workspace,
                    sessionId: sessionId,
                    switchToChat: true
                )
                sceneRegistry.updateVisibleSession(scene: scene.id, sessionKey: key, isMainWindow: scene.isMainWindow)
                consumedSessionRouteBeforeResume = true
            } else {
                deferredEntryForPostResume = sceneRegistry.takePendingRouteEntry(
                    for: session.id,
                    allowSignedOutRoute: !session.isEphemeral
                )
            }
        }

        let transition = sceneRegistry.updatePhase(
            scene: scene.id,
            phase: phase,
            isMainWindow: scene.isMainWindow
        )
        syncLaunchGuardWithProcessPhase()
        if phase == .active, notificationBootstrap.deferredForActiveSceneSessionID != nil {
            handleActiveSceneForNotificationBootstrap()
        }
        if phase == .active { scene.acknowledgeVisibleSessionIfForegrounded(isAppLocked: AppLockCoordinator.shared.isLocked) }
        currentSession?.reconcileTransportVisibility(
            activatedKey: phase == .active ? scene.effectiveVisibleSessionKey : nil,
            registry: sceneRegistry
        )

        if consumedSessionRouteBeforeResume, transition != .resumed, let session = currentSession {
            // App was inactive (not suspended), so no foreground resync fired; load normally once.
            if let ws = scene.selectedWorkspaceJid, let sid = scene.selectedSessionId {
                session.taskScope.spawn {
                    await scene.selectSession(
                        workspaceJid: ws,
                        sessionId: sid,
                        switchToChat: true,
                        loadContent: true
                    )
                }
            }
        } else if let entry = deferredEntryForPostResume, let session = currentSession {
            session.taskScope.spawn {
                _ = await scene.applySystemRoute(entry.route, trigger: entry.trigger)
            }
        }
    }

    // MARK: - AccountSession Lifecycle

    /// Synchronously creates an initial `AccountSession` when launching with `--demo` or saved
    /// credentials (`state == .restoring`), avoiding any `.id` remount on cold start.
    private func bootstrapInitialSession() {
        if ProcessInfo.processInfo.arguments.contains("--demo") {
            _ = enterDemoSession()
            return
        }
        restoreSavedAccountSession()
    }

    /// 冷启动或 App Lock 解锁后，先绑定账号与场景，再从该账号的命名空间回填磁盘缓存。
    /// 交互登录走 `commitAuthenticatedSession`，不复用上一账号的页面快照。
    @discardableResult
    func restoreSavedAccountSession(
        authenticationContext: HCAuthContextBox? = nil, appLock: AppLockCoordinator? = nil
    ) -> Task<Void, Never>? {
        guard currentSession == nil, !signedOutStore.isSwitchingServer else { return nil }
        let resolvedAppLock = appLock ?? appLockSecurityRegistration?.coordinator ?? .shared
        let creds: ServerCredentials
        switch AppLockSecurityBridge.readCredentialsForRestore(
            store: signedOutStore, authenticationContext: authenticationContext?.rawValue, appLock: resolvedAppLock
        ) {
        case let .found(found):
            awaitingProtectedData = false
            creds = found
        case .absent:
            awaitingProtectedData = false
            return nil
        case let .unavailable(status):
            // Before the first unlock after boot the Keychain is unreadable: that is not a
            // signed-out device. Stay in restoring and read again once data becomes available.
            awaitingProtectedData = true
            signedOutStore.connectionState = .authenticating
            HCDiagnosticSink.record(
                category: .app, level: .info,
                title: "Credential restore deferred until protected data is available",
                detail: "status=\(status)"
            )
            return nil
        }
        switch ServerURLPolicy.resolveSavedSession(serverURL: creds.serverURL) {
        case .allowed:
            let session = createAccountSession(
                state: .restoring,
                serverURL: creds.serverURL,
                username: creds.username,
                transports: transports
            )
            restoredAccountSessionID = session.id
            currentSession = session
            rebindLiveScenes(to: session)
            session.store.connectionState = .authenticating
            let task = session.taskScope.spawn { [weak session, weak self] in
                defer {
                    if let self, self.currentSession === session {
                        self.initialRestoreTask = nil
                    }
                }
                guard let session, !session.isClosed else { return }
                await session.store.restoreSavedSessionNow(
                    authenticationContext: authenticationContext?.rawValue,
                    preloadedCredentials: creds
                )
            }
            initialRestoreTask = task
            return task
        case let .requiresMigration(prefillURL, message, _):
            signedOutStore.serverURLString = prefillURL
            signedOutStore.loginUsername = creds.username
            signedOutStore.connectionState = .signedOut
            signedOutStore.authError = message
            return nil
        }
    }

    /// True while a restore is waiting for the Keychain to become readable (R0-6.5).
    public internal(set) var awaitingProtectedData = false
    @ObservationIgnored var appLockSecurityRegistration: AppLockSecurityRegistration?
    @ObservationIgnored var protectedDataObserver: (any NSObjectProtocol)?
    /// Retries that still found the Keychain unreadable. Past the cap the login form is shown
    /// instead of an endless "restoring" (e.g. a locked macOS login keychain).
    @ObservationIgnored var protectedDataRetries = 0
    static let maxProtectedDataRetries = 3

    /// Replaces the current `AccountSession` (if any) with a brand-new `AccountSession`.
    @discardableResult
    public func replaceSession(
        reason: AccountCloseReason = .switchAccount,
        state: AccountSessionState = .live,
        serverURL: String = "",
        username: String? = nil,
        transports overrideTransports: HappyClawTransports? = nil,
        localStore: LocalStore? = nil,
        configure: ((AccountSession) -> Void)? = nil
    ) -> (previousClose: Task<Void, Never>?, next: AccountSession) {
        let previous = currentSession
        restoredAccountSessionID = nil
        initialRestoreTask = nil
        if let previous {
            sceneRegistry.clearPendingRoute(matching: previous.id)
        }
        let previousClose = previous?.close(reason: reason)
        HCSpotlightIndexBridge.invalidateIndex()
        let effectiveTransports = overrideTransports ?? transports
        let next = createAccountSession(
            state: state,
            serverURL: serverURL,
            username: username,
            transports: effectiveTransports,
            localStore: localStore
        )
        configure?(next)
        currentSession = next
        sceneRegistry.clearAllVisibleSessions()
        rebindLiveScenes(to: next)
        return (previousClose, next)
    }

    /// Commits a freshly authenticated account by closing any previous `AccountSession` with
    /// `.switchAccount` and activating a brand-new `AccountSession`.
    @discardableResult
    func commitAuthenticatedSession(
        client: HappyClawAPIClient,
        url: URL,
        user: UserPublic,
        token: String
    ) async throws -> Bool {
        // An interactive sign-in supersedes a deferred cold-start restore.
        restoredAccountSessionID = nil
        awaitingProtectedData = false
        protectedDataRetries = 0
        let savedCreds = ServerCredentials(
            serverURL: url.absoluteString,
            username: user.username,
            sessionToken: token
        )
        try keychain.save(
            savedCreds,
            synchronizable: preferences.iCloudKeychainEnabled,
            requireUserPresence: AppLockCoordinator.shared.isEnabled
        )
        let (previousClose, next) = replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: url.absoluteString,
            username: user.username,
            transports: transports
        ) { session in
            let store = session.store
            store.apiClient = client
            store.serverURLString = url.absoluteString
            store.recordServerBookmark(serverURL: url.absoluteString, username: user.username)
            store.activateIdentity(serverURL: url.absoluteString, username: user.username)
            store.connectionState = .authenticating
            store.mirrorExtensionCredentials(credentials: savedCreds)
        }
        await previousClose?.value
        guard currentSession === next, !next.isClosed else { return false }
        _ = await next.mountLocalStoreIfNeeded(
            rootDirectory: localStoreRootDirectory,
            cacheDirectory: next.store.stateCacheDirectory,
            allowDiskOpen: allowsDiskLocalStore
        )
        guard currentSession === next, !next.isClosed else { return false }
        next.store.reconcileAuthenticatedAccountUser(user)
        await next.store.ownership.verification?.value
        guard currentSession === next, !next.isClosed else { return false }
        next.store.connectionState = .connected(demo: false)
        await next.store.bootstrapConnectedState(baseURL: url, token: token)
        guard currentSession === next, !next.isClosed else { return false }
        next.liveActivityCoordinator?.resume()
        await consumePendingRouteIfReady(for: next)
        return currentSession === next && !next.isClosed
    }

    /// Enters interactive Demo mode using an ephemeral `AccountSession` backed by `DemoHub` transports.
    @discardableResult
    public func enterDemoSession(hub customHub: DemoHub? = nil) -> AccountSession {
        let hub: DemoHub
        if let customHub {
            hub = customHub
        } else {
            #if DEBUG
            hub = DemoHub(configuration: DemoHub.Configuration.fromProcessArguments())
            #else
            hub = DemoHub(configuration: .standard)
            #endif
        }
        let closeReason: AccountCloseReason
        if let existing = currentSession, !existing.isEphemeral, existing.store.currentUser != nil {
            // Entering Demo mode from a signed-in real account clears local Keychain and extension
            // credentials, unregisters APNs device tokens, and revokes the server session (preventing
            // orphaned server sessions or real-account pushes while in Demo), while preserving the
            // account's LocalStore directory, durable outbox, drafts, and read anchors.
            closeReason = .enterDemo
        } else {
            closeReason = .switchAccount
        }
        let (_, demoSession) = replaceSession(
            reason: closeReason,
            state: .live,
            serverURL: DemoHub.baseURL.absoluteString,
            username: HappyClawFixtures.demoUser.username,
            transports: hub.transports
        ) { session in
            session.store.populateDemoSessionState(hub: hub)
        }
        demoSession.taskScope.spawnKeyed("demo-localstore-mount") { [weak demoSession] in
            guard let demoSession, !demoSession.isClosed else { return }
            _ = await demoSession.mountLocalStoreIfNeeded(
                rootDirectory: nil,
                cacheDirectory: nil,
                allowDiskOpen: false
            )
            guard !demoSession.isClosed else { return }
            demoSession.store.mirrorWorkspacesAndSessionsToEventRouter(workspaces: demoSession.store.workspaces)
            if let key = demoSession.store.activeSessionKey,
               let initial = demoSession.store.messagesBySessionKey[key],
               !initial.isEmpty {
                demoSession.activeEventRouter.enqueueMessagesPageCommit(sessionKey: key, messages: initial)
            }
        }
        return demoSession
    }

    /// Closes the active `AccountSession` and returns the app to a clean signed-out state.
    @discardableResult
    public func closeCurrentSession(
        reason: AccountCloseReason,
        authError: String? = nil,
        prefillServerURL: String? = nil
    ) -> Task<Void, Never>? {
        let previous = currentSession
        restoredAccountSessionID = nil
        initialRestoreTask = nil
        if let previous {
            sceneRegistry.clearPendingRoute(matching: previous.id)
        }
        let carryServer = prefillServerURL ?? previous?.store.serverURLString ?? ""

        // An explicit close ends any deferred cold-start restore as well.
        awaitingProtectedData = false
        protectedDataRetries = 0
        let closeTask = previous?.close(reason: reason)
        HCSpotlightIndexBridge.invalidateIndex()
        currentSession = nil
        signedOutSubtreeID = UUID()

        let freshSignedOut = Self.makeStore(
            keychain: keychain,
            userDefaults: userDefaults,
            cloudStore: cloudStore,
            transports: transports,
            stateCacheDirectory: stateCacheRootDirectory,
            outboxDirectory: outboxRootDirectory,
            outboxRetryDelays: outboxRetryDelays,
            isNetworkSatisfied: isNetworkSatisfied,
            now: now,
            enableWebSocket: enableWebSocket,
            enableMessageDiskCache: enableMessageDiskCache,
            preferences: preferences,
            sceneRegistry: sceneRegistry
        )
        freshSignedOut.appEnvironment = self
        if !carryServer.isEmpty { freshSignedOut.serverURLString = carryServer }
        freshSignedOut.authError = authError
        signedOutStore = freshSignedOut

        sceneRegistry.clearAllVisibleSessions()
        rebindLiveScenes(to: nil)
        return closeTask
    }

    // MARK: - Process-Level Routing (Notifications & App Intents)
    // `routeSystemAction(_:send:appLock:expectedAccountID:trigger:)` lives in `AppEnvironment+Routing.swift`.

    /// Immediately consumes any pending route belonging to `session` (or enqueued while signed out,
    /// when `session` is non-ephemeral) once `session` reaches `.live` and `.connected`.
    @discardableResult
    public func consumePendingRouteIfReady(
        for explicitSession: AccountSession? = nil,
        appLock: AppLockCoordinator? = nil
    ) async -> Bool {
        let lock = appLock ?? .shared
        guard !lock.effectiveIsLocked else { return false }
        guard let session = explicitSession ?? currentSession,
              currentSession === session,
              !session.isClosed,
              session.state == .live,
              case .connected = session.store.connectionState else {
            return false
        }
        guard let entry = sceneRegistry.takePendingRouteEntry(
            for: session.id,
            allowSignedOutRoute: !session.isEphemeral
        ) else {
            return false
        }
        return await routeSystemAction(
            entry.route,
            send: false,
            appLock: lock,
            expectedAccountID: session.id,
            trigger: entry.trigger
        )
    }

    /// Routes an incoming APNs notification tap via `SceneRegistry.resolveTargetScene(for:)`.
    public func handlePushDeepLink(_ target: PushDeepLinkTarget) async {
        let expectedAccountHash = target.accountHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasExpectedHash = expectedAccountHash?.isEmpty == false
        if hasExpectedHash, let restoreTask = initialRestoreTask,
           currentSession == nil || currentSession?.state == .restoring {
            await restoreTask.value
        }
        if let expectedHash = expectedAccountHash, !expectedHash.isEmpty {
            guard let session = currentSession, !session.isClosed, !session.isEphemeral,
                  let resolvedHash = resolveAccountHash(for: session),
                  resolvedHash == expectedHash else {
                HCDiagnosticSink.record(
                    category: .app,
                    level: .warning,
                    title: "Dropped push deep link for mismatched or unavailable account",
                    detail: "expectedHashPrefix=\(expectedHash.prefix(8))"
                )
                return
            }
        }
        if let workItemId = target.workItemId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !workItemId.isEmpty,
           target.workspaceJid.isEmpty || target.sessionId?.isEmpty != false {
            _ = await routeSystemAction(.workItem(id: workItemId), send: false, expectedAccountID: currentSession?.id)
            return
        }
        guard let session = currentSession, !session.isClosed else {
            if let sid = target.sessionId, !sid.isEmpty {
                sceneRegistry.enqueuePendingRoute(
                    .session(workspace: target.workspaceJid, id: sid),
                    accountSessionID: nil
                )
            }
            return
        }
        let route: HCSystemRoute
        if let sid = target.sessionId, !sid.isEmpty {
            route = .session(workspace: target.workspaceJid, id: sid)
        } else if let first = session.store.sessionsByWorkspace[target.workspaceJid]?.first {
            route = .session(workspace: target.workspaceJid, id: first.id)
        } else {
            route = .tab(.chat)
        }
        _ = await routeSystemAction(route, send: false, expectedAccountID: session.id)
    }

    // MARK: - Private Helpers

    private func createAccountSession(
        state: AccountSessionState,
        serverURL: String,
        username: String?,
        transports: HappyClawTransports,
        localStore: LocalStore? = nil
    ) -> AccountSession {
        let scope = AccountTaskScope()
        let store = Self.makeStore(
            keychain: keychain,
            userDefaults: userDefaults,
            cloudStore: cloudStore,
            transports: transports,
            stateCacheDirectory: stateCacheRootDirectory,
            outboxDirectory: outboxRootDirectory,
            outboxRetryDelays: outboxRetryDelays,
            isNetworkSatisfied: isNetworkSatisfied,
            now: now,
            enableWebSocket: enableWebSocket,
            enableMessageDiskCache: enableMessageDiskCache,
            preferences: preferences,
            taskScope: scope,
            sceneRegistry: sceneRegistry
        )
        store.appEnvironment = self

        let session = AccountSession(
            id: AccountSessionID(scope.id),
            state: state,
            serverURL: serverURL,
            username: username,
            transports: transports,
            store: store,
            taskScope: scope,
            localStore: localStore
        )
        if wireSystemServices, transports.persistsState, !serverURL.isEmpty {
            let server = ServerURLPolicy.normalize(serverURL)
            store.sharedData.pushController = LiveActivityController(store: store, server: server,
                interactive: state == .live, identityStore: APNsIdentityStore(server: server),
                driver: LiveActivityController.makeDriver?())
        }
        return session
    }

    private static func makeStore(
        keychain: any CredentialStoring,
        userDefaults: UserDefaults,
        cloudStore: any KeyValueCloudStoring,
        transports: HappyClawTransports,
        stateCacheDirectory: URL?,
        outboxDirectory: URL?,
        outboxRetryDelays: [Duration],
        isNetworkSatisfied: @escaping @MainActor () -> Bool,
        now: @escaping @Sendable () -> Date,
        enableWebSocket: Bool,
        enableMessageDiskCache: Bool?,
        preferences: PreferencesStore,
        taskScope: AccountTaskScope = AccountTaskScope(),
        sceneRegistry: SceneRegistry? = nil
    ) -> AppStore {
        let store = AppStore(
            keychain: keychain,
            userDefaults: userDefaults,
            cloudStore: cloudStore,
            httpTransport: transports.http,
            eventTransport: transports.events,
            stateCacheDirectory: stateCacheDirectory,
            outboxDirectory: outboxDirectory,
            outboxRetryDelays: outboxRetryDelays,
            isNetworkSatisfied: isNetworkSatisfied,
            now: now,
            autoRestore: false,
            enableWebSocket: enableWebSocket,
            enableMessageDiskCache: enableMessageDiskCache,
            preferences: preferences,
            persistsSessionState: transports.persistsState
        )
        store.replaceTaskScope(taskScope)
        store.sharedData.resume.sceneRegistry = sceneRegistry
        return store
    }

    private func installSystemCallbacks() {
        APNsPushCenter.shared.onTokenReceived = { [weak self] tokenHex in
            Task { @MainActor [weak self] in
                await self?.handleReceivedAPNsDeviceToken(tokenHex)
            }
        }
        APNsPushCenter.shared.onDeepLinkTapped = { [weak self] target in
            Task { @MainActor [weak self] in
                await self?.handlePushDeepLink(target)
            }
        }
        APNsPushCenter.shared.onWorkItemAction = { [weak self] action in
            await self?.handlePushWorkItemAction(action)
        }
        installProtectedDataObserver()
        installAppLockSecurityBridge()
        if enableWebSocket {
            HCNetworkPathMonitor.shared.start(onRestored: { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    await self.currentSession?.store.handleNetworkPathRestored()
                    self.currentSession?.liveActivityCoordinator?.resume()
                }
            }, onInterfaceChanged: { [weak self] in
                _ = self?.currentSession?.store.resume.handle(.networkInterfaceChanged)
            })
        }
    }

    private func rebindLiveScenes(to nextSession: AccountSession?) {
        pruneDeadScenes()
        for entry in sceneSessionsByID.values {
            entry.value?.rebind(to: nextSession)
        }
    }

    private func pruneDeadScenes() {
        sceneSessionsByID = sceneSessionsByID.filter { $0.value.value != nil }
    }
}

@MainActor
private final class WeakSceneSession {
    weak var value: SceneSession?
    init(_ value: SceneSession) { self.value = value }
}
