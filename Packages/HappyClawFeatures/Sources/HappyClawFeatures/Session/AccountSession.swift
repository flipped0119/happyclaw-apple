import Foundation
import Observation
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Captured network/socket teardown work produced synchronously when an `AccountSession` begins closing.
@MainActor
struct SessionCloseTeardown {
    let previousCleanup: Task<Void, Never>?
    let oldSocket: HappyClawWebSocketClient?
    let oldClient: HappyClawAPIClient?
    let oldRegistration: Task<APNsRegistrationResult, Never>?
    let deviceTokens: Set<String>
    let revokeSession: Bool

    func disconnectSocket() async {
        await previousCleanup?.value
        if let oldSocket {
            await oldSocket.disconnect()
        }
    }

    func finishNetworkRevocation() async {
        if let oldClient {
            _ = await oldRegistration?.value
            if revokeSession {
                for token in deviceTokens {
                    await oldClient.unregisterAPNsDeviceToken(token)
                }
                try? await oldClient.logout()
            }
        }
    }
}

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

    // MARK: - Next-Baton Mount Points (#113 / #111 / #80 / #98)

    /// Account-scoped SQLite store mounted by `#113`.
    @ObservationIgnored public var localStore: LocalStore?
    /// Single-writer event router mounted by `#111`.
    @ObservationIgnored public var eventRouter: (any AccountSessionEventRouterHook)?
    /// Unified sync coordinator mounted by `#80`.
    @ObservationIgnored public var syncCoordinator: (any AccountSessionSyncCoordinatorHook)?
    /// Account-scoped auth & AppLock controller mounted by `#98`.
    @ObservationIgnored public var authController: (any AccountSessionAuthControllerHook)?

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
        self.localStore = localStore
        store.bind(to: self)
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
        if let serverURL, !serverURL.isEmpty { self.serverURL = serverURL }
        if let username, !username.isEmpty { self.username = username }
        state = .live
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
            store.resume.applyTransition(transition)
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
        let scope = taskScope
        let mountedLocalStore = localStore
        let mountedEventRouter = eventRouter
        let mountedSync = syncCoordinator
        let mountedAuth = authController
        localStore = nil
        eventRouter = nil
        syncCoordinator = nil
        authController = nil

        let teardown = store.prepareForSessionClose(reason: reason)
        scope.cancelAll()

        let task = Task { @MainActor [weak self] in
            // Disconnect WebSocket first so `wsListenerTask`'s `for await event in stream` exits
            // cleanly instead of deadlocking `scope.cancelAllAndWait()`.
            await teardown.disconnectSocket()
            await scope.cancelAllAndWait()
            await mountedSync?.stop()
            await mountedEventRouter?.stop()
            await mountedAuth?.stop()
            await teardown.finishNetworkRevocation()
            if let mountedLocalStore, let endReason = reason.localStoreEndReason {
                do {
                    let outcome = try await mountedLocalStore.end(endReason)
                    if case let .signOutBlockedByPendingOutbox(pendingCount) = outcome {
                        HCDiagnosticSink.record(
                            category: .app,
                            level: .warning,
                            title: "LocalStore sign-out preserved directory due to pending outbox",
                            detail: "session=\(self?.id.description ?? "nil") pendingCount=\(pendingCount)"
                        )
                    }
                } catch {
                    HCDiagnosticSink.record(
                        category: .app,
                        level: .error,
                        title: "LocalStore finalization failed during AccountSession.close",
                        detail: "session=\(self?.id.description ?? "nil") reason=\(reason) error=\(error.localizedDescription)"
                    )
                }
            } else if let mountedLocalStore {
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
            }
            self?.state = .closed
        }
        closeTask = task
        return task
    }

    public func closeAndWait(reason: AccountCloseReason) async {
        await close(reason: reason).value
    }
}

@MainActor
extension AppStore {
    /// Synchronously cancels all background tasks, clears/preserves durable artifacts per `reason`,
    /// resets account-scoped state by swapping `sharedData`, and returns the async network teardown.
    func prepareForSessionClose(reason: AccountCloseReason) -> SessionCloseTeardown {
        let wasPersistent = persistsSessionState
        let previousCacheDir = stateCacheDirectory
        let previousOutboxDir = outboxDirectory
        let clearCredentials = reason.clearsCredentials && wasPersistent
        let clearOutbox = reason.clearsOutbox && wasPersistent
        let clearReadAnchors = reason.clearsReadAnchors && wasPersistent

        taskScope.cancelAll()
        cancelAllStoreTasks()

        if wasPersistent && reason.clearsCredentials {
            KeychainStore.extensionStore()?.clear()
        }

        let oldClient: HappyClawAPIClient?
        if let apiClient {
            oldClient = apiClient
        } else if clearCredentials,
                  let credentials = keychain.load(authenticationContext: AppLockCoordinator.shared.lastAuthenticatedContext?.rawValue),
                  let url = URL(string: credentials.serverURL) {
            oldClient = makeAPIClient(baseURL: url, sessionToken: credentials.sessionToken)
        } else {
            oldClient = nil
        }

        let oldSocket = wsClient
        let oldRegistration = apnsRegistrationTask
        var deviceTokens = wasPersistent ? sharedData.apnsTokensForCleanup : []
        if wasPersistent,
           let token = sharedData.apnsRegistrationToken ?? registeredAPNsToken ?? APNsPushCenter.shared.deviceTokenHex {
            deviceTokens.insert(token)
        }
        let previousCleanup = identityCleanupTask

        if wasPersistent, let previousCacheDir { HCStateCache.clearAll(in: previousCacheDir) }
        if clearOutbox, let previousOutboxDir { HCMessageOutboxStore.clear(in: previousOutboxDir) }
        if clearCredentials { keychain.clear() }
        if wasPersistent {
            for key in [Self.lastWorkspaceDefaultsKey, Self.lastSessionDefaultsKey, Self.expandedWorkspacesDefaultsKey] {
                userDefaults.removeObject(forKey: scopedDefaultsKey(key))
                userDefaults.removeObject(forKey: key)
            }
        }
        if clearReadAnchors { clearLastReadAnchors() }

        ChatImageMemoryCache.shared.removeAll()
        ParsedTextCaches.removeAll()
        transports.http.clearCache()
        updateLocalBadge(count: 0)
        if wasPersistent { publishEmptySystemSnapshot() }

        // Replace the entire account-scoped backing store in one step instead of manually zeroing
        // ~150 properties; app-level preferences and the resume controller carry forward.
        sharedData.resume.reset()
        sharedData = HCSharedAppData(resume: sharedData.resume, preservingPreferencesFrom: sharedData)
        sharedData.activeSessionPersistsState = transports.persistsState
        resetTransientViewState()

        return SessionCloseTeardown(
            previousCleanup: previousCleanup,
            oldSocket: oldSocket,
            oldClient: oldClient,
            oldRegistration: oldRegistration,
            deviceTokens: deviceTokens,
            revokeSession: reason.revokesServerSession
        )
    }
}
