import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

/// Captured network and socket teardown work produced synchronously when an `AccountSession` begins closing.
@MainActor
struct SessionCloseTeardown {
    let previousCleanup: Task<Void, Never>?
    let previousBadgeTask: Task<Void, Never>?
    let badgeAuthorization: any PendingBadgeAuthorizing
    let badgeOwnerGeneration: UInt64
    let oldSocket: HappyClawWebSocketClient?
    let oldClient: HappyClawAPIClient?
    let oldRegistration: Task<APNsRegistrationResult, Never>?
    let deviceTokens: Set<String>
    let revokeSession: Bool
    let reason: AccountCloseReason

    func disconnectSocket() async {
        await previousCleanup?.value
        await InboxWorkflowCoordinator.LocalBadgeOwner.clearOnTeardown(
            expectedGeneration: badgeOwnerGeneration,
            previousBadgeTask: previousBadgeTask,
            authorization: badgeAuthorization
        )
        if let oldSocket {
            await oldSocket.disconnect()
        }
    }

    func clearFileCacheIfNeeded(_ cache: FileETagDiskCache?) async {
        if case .signOut = reason { await cache?.clearAll() }
    }

    func finishNetworkRevocation() async {
        guard let oldClient else { return }
        _ = await oldRegistration?.value
        guard revokeSession else { return }
        for token in deviceTokens {
            do {
                try await oldClient.unregisterAPNsDeviceToken(token)
            } catch {
                HCDiagnosticSink.record(
                    category: .app,
                    level: .warning,
                    title: "APNs device token unregister failed during session close",
                    detail: "reason=\(reason) error=\(error.localizedDescription)"
                )
            }
        }
        do {
            try await oldClient.logout()
        } catch {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Server session logout failed during session close",
                detail: "reason=\(reason) error=\(error.localizedDescription)"
            )
        }
    }
}

@MainActor
extension AppStore {
    /// Synchronously cancels all background tasks, clears or preserves durable artifacts per `reason`,
    /// resets account-scoped state by swapping `sharedData`, and returns the async network teardown.
    ///
    /// Note: Until `#113` switches primary reads over to `LocalStore`, the legacy global `HCStateCache`
    /// directory is still cleared on persistent session close (matching `main`) to prevent cross-account
    /// cache leakage, while account-isolated `LocalStore` directories, durable outbox, drafts, and
    /// read anchors follow `AccountCloseReason`.
    func prepareForSessionClose(reason: AccountCloseReason) -> SessionCloseTeardown {
        let wasPersistent = persistsSessionState
        let previousCacheDir = stateCacheDirectory
        let previousOutboxDir = outboxDirectory
        let clearCredentials = reason.clearsCredentials && wasPersistent
        let clearOutbox = reason.clearsOutbox && wasPersistent
        let clearReadAnchors = reason.clearsReadAnchors && wasPersistent

        let previousBadgeTask = badgeUpdateTask
        let badgeAuth = badgeAuthorization
        let badgeOwnerGeneration = InboxWorkflowCoordinator.LocalBadgeOwner.currentGeneration(for: badgeAuth)
        taskScope.cancelAll()
        cancelAllStoreTasks()

        if clearCredentials {
            KeychainStore.extensionStore()?.clear()
        }

        let oldClient = captureClientForSessionTeardown(clearCredentials: clearCredentials)
        let oldSocket = wsClient
        let oldRegistration = apnsRegistrationTask
        let deviceTokens = collectAPNsTokensForTeardown(wasPersistent: wasPersistent)
        let previousCleanup = identityCleanupTask

        clearDurableSessionArtifacts(
            wasPersistent: wasPersistent,
            previousCacheDir: previousCacheDir,
            previousOutboxDir: previousOutboxDir,
            clearCredentials: clearCredentials,
            clearOutbox: clearOutbox,
            clearReadAnchors: clearReadAnchors
        )

        ChatImageMemoryCache.shared.removeAll()
        ParsedTextCaches.removeAll()
        WorkspaceChunkHighlightCache.shared.removeAll()
        ChatPlainLinkDetector.clearCache()
        HCMermaidParseMemo.removeAll()
        HCMermaidRenderer.shared.clearAllCaches(clearDisk: wasPersistent)
        #if canImport(UIKit)
        HCNativeProseLayout.removeAll()
        #endif
        transports.http.clearCache()
        badgeRequestedCount = nil
        badgeRequestedGeneration = nil
        if wasPersistent {
            publishEmptySystemSnapshot()
        }

        // 重建账号数据，但继续引用进程偏好和原恢复协调器。
        sharedData.resume.reset()
        sharedData = HCSharedAppData(preferences: sharedData.preferences, resume: sharedData.resume, preservingDraftsFrom: sharedData)
        sharedData.eventRouter.projectionSink = self
        sharedData.eventRouter.onBeforeSessionRemovalPersist = { [weak self] in
            self?.apiClient?.invalidateResponseCacheSoon(forMutationPath: "/api/groups")
        }
        sharedData.activeSessionPersistsState = transports.persistsState
        resetTransientViewState()

        return SessionCloseTeardown(
            previousCleanup: previousCleanup,
            previousBadgeTask: previousBadgeTask,
            badgeAuthorization: badgeAuth,
            badgeOwnerGeneration: badgeOwnerGeneration,
            oldSocket: oldSocket,
            oldClient: oldClient,
            oldRegistration: oldRegistration,
            deviceTokens: deviceTokens,
            revokeSession: reason.revokesServerSession,
            reason: reason
        )
    }

    private func captureClientForSessionTeardown(clearCredentials: Bool) -> HappyClawAPIClient? {
        if let apiClient {
            return apiClient
        }
        guard clearCredentials,
              let credentials = keychain.load(
                  authenticationContext: AppLockCoordinator.shared.lastAuthenticatedContext?.rawValue
              ),
              let url = URL(string: credentials.serverURL) else {
            return nil
        }
        return makeAPIClient(baseURL: url, sessionToken: credentials.sessionToken)
    }

    private func collectAPNsTokensForTeardown(wasPersistent: Bool) -> Set<String> {
        guard wasPersistent else { return [] }
        var deviceTokens = sharedData.apnsTokensForCleanup
        if let token = sharedData.apnsRegistrationToken
            ?? registeredAPNsToken
            ?? APNsPushCenter.shared.deviceTokenHex {
            deviceTokens.insert(token)
        }
        return deviceTokens
    }

    private func clearDurableSessionArtifacts(
        wasPersistent: Bool,
        previousCacheDir: URL?,
        previousOutboxDir: URL?,
        clearCredentials: Bool,
        clearOutbox: Bool,
        clearReadAnchors: Bool
    ) {
        if wasPersistent, let previousCacheDir {
            HCStateCache.clearAll(in: previousCacheDir)
        }
        if clearOutbox, let previousOutboxDir {
            HCMessageOutboxStore.clear(in: previousOutboxDir)
        }
        if clearCredentials {
            keychain.clear()
        }
        if wasPersistent {
            let persistenceKeys = [
                Self.lastWorkspaceDefaultsKey,
                Self.lastSessionDefaultsKey,
                Self.lastUserIdDefaultsKey,
                Self.expandedWorkspacesDefaultsKey,
            ]
            for key in persistenceKeys {
                userDefaults.removeObject(forKey: scopedDefaultsKey(key))
                userDefaults.removeObject(forKey: key)
            }
        }
        if clearReadAnchors {
            clearLastReadAnchors()
        }
    }

    /// Updates `currentUser` from an authoritative authenticated user payload (`login`, `MFA`,
    /// `passkey`, `pairing`, or `/api/auth/me`) and reconciles the persisted account `user.id`.
    ///
    /// Unlike the pure `currentUser` property setter, this method intentionally resets account
    /// caches, outbox state, and `LocalStore` when the server resolves the same `(serverURL, username)`
    /// identity to a different `user.id` (e.g. account deleted and recreated on the server).
    public func reconcileAuthenticatedAccountUser(_ user: UserPublic) {
        sharedData.currentUser = user
        guard !user.id.isEmpty,
              persistsSessionState,
              identityNamespace != "signed-out" else { return }
        if let previousUserId = sharedData.cachedAccountUserId,
           !previousUserId.isEmpty,
           previousUserId != user.id {
            resetAccountCachesAndLocalStoreForUserIdChange(
                previousUserId: previousUserId,
                newUserId: user.id
            )
        }
        sharedData.cachedAccountUserId = user.id
        accountSession?.rebindWorkspacePreferences(userId: user.id)
        userDefaults.set(user.id, forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
    }

    func hasPersistedPendingLocalStoreDiskWipe() -> Bool {
        guard persistsSessionState, identityNamespace != "signed-out" else { return false }
        return userDefaults.bool(forKey: scopedDefaultsKey(Self.pendingLocalStoreDiskWipeDefaultsKey))
    }

    func markPendingLocalStoreDiskWipe(_ pending: Bool) {
        accountSession?.pendingPreMountDiskWipe = pending
        guard persistsSessionState, identityNamespace != "signed-out" else { return }
        let key = scopedDefaultsKey(Self.pendingLocalStoreDiskWipeDefaultsKey)
        if pending {
            userDefaults.set(true, forKey: key)
        } else {
            userDefaults.removeObject(forKey: key)
        }
    }

    /// Invalidates all in-memory, legacy `HCStateCache`, outbox, and account-scoped SQLite `LocalStore`
    /// data when the server resolves the same `(serverURL, username)` identity to a different `user.id`
    /// (for example, after an account was deleted and recreated on the server).
    ///
    /// - Important: Any unsent outbox messages persisted under `previousUserId` are intentionally and
    ///   irreversibly discarded (`forceDiscardOutbox: true`, recorded via `HCDiagnosticSink`) so messages
    ///   authored by the old user identity can never be transmitted under `newUserId`. Any new writes
    ///   produced by `newUserId` while the disk SQLite reset is in flight are captured in an epoch-fenced
    ///   temporary in-memory `LocalStore` and atomically migrated into the reopened on-disk `LocalStore`.
    ///   If wiping the on-disk store fails, the session fails closed onto the isolated in-memory store
    ///   and leaves `pendingLocalStoreDiskWipeDefaultsKey` set in `UserDefaults` for retry on next mount.
    private func resetAccountCachesAndLocalStoreForUserIdChange(
        previousUserId: String,
        newUserId: String
    ) {
        sharedData.messageCacheUserEpoch &+= 1
        let resetEpoch = sharedData.messageCacheUserEpoch
        markPendingLocalStoreDiskWipe(true)

        for task in sharedData.outboxDrainTasks.values {
            task.cancel()
        }
        sharedData.outboxDrainTasks.removeAll()
        let discardedMemoryOutboxCount = pendingOutgoing.count
        pendingOutgoing.removeAll()
        if let outboxDir = outboxDirectory {
            HCMessageOutboxStore.clear(in: outboxDir)
        }
        clearLastReadAnchors()

        let affectedKeys = Set(messagesBySessionKey.keys)
            .union(cachePlaceholderIdsBySessionKey.keys)
            .union(messageCacheHydrateTasks.keys)
            .union(messageCachePersistTasks.keys)
            .union(authoritativeMessageReconcileGenBySessionKey.keys)
        for key in affectedKeys {
            authoritativeMessageReconcileGenBySessionKey[key, default: 0] &+= 1
        }
        for (_, entry) in messageCacheHydrateTasks {
            entry.cancel()
        }
        messageCacheHydrateTasks.removeAll()
        for (_, task) in messageCachePersistTasks {
            task.cancel()
        }
        messageCachePersistTasks.removeAll()
        if let cacheDir = stateCacheDirectory {
            HCStateCache.clearAll(in: cacheDir)
        }
        WorkspaceChunkHighlightCache.shared.removeAll()
        HCMermaidParseMemo.removeAll()
        HCMermaidRenderer.shared.clearAllCaches(clearDisk: persistsSessionState)
        messagesBySessionKey.removeAll()
        cachePlaceholderIdsBySessionKey.removeAll()
        sharedData.threadLedger.reset()
        sharedData.runnerStates = [:]
        sharedData.hasSyncedActiveRunSnapshot = false
        workspaces = []
        sessionsByWorkspace = [:]
        resetSessionPaging()
        selectedWorkspaceJid = nil
        selectedSessionId = nil

        guard let session = accountSession, !session.isClosed else {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Reset account caches after server user-id recreation (no live AccountSession)",
                detail: "epoch=\(resetEpoch) discardedMemoryOutbox=\(discardedMemoryOutboxCount)"
            )
            return
        }

        session.workspaceSidebarPrefs.resetForAccountUserChange(previousUserId: previousUserId, newUserId: newUserId)
        session.backgroundTasksStore.reset()
        session.resetUserScopedTransportAndIconState(previousUserId: previousUserId)
        if appEnvironment?.currentSession === session { APNsPushCenter.shared.clearServerRegistration() }

        if session.isMountingLocalStore {
            session.observedSessions = []
            session.observedOutboxCount = 0
            let supersededTemp = session.localStore
            let resolvedServer = session.serverURL.isEmpty ? serverURLString : session.serverURL
            let resolvedUser = session.username ?? currentUser?.username
            let mountAccount = session.pendingDiskResetTarget?.account ?? {
                guard let resolvedUser, !resolvedServer.isEmpty else { return nil }
                return try? AccountIdentityKey(serverURL: resolvedServer, userId: resolvedUser)
            }()
            let previousTail: Task<Void, Never>?
            if let mountAccount {
                do {
                    let freshMemory = try session.openInMemoryLocalStore(account: mountAccount)
                    session.localStore = freshMemory
                    previousTail = session.activeEventRouter.resetForAccountUserChange(temporaryStore: freshMemory)
                    session.startLocalStoreObservations()
                } catch {
                    session.localStore = nil
                    previousTail = session.activeEventRouter.resetForAccountUserChange(temporaryStore: nil)
                    HCDiagnosticSink.record(
                        category: .app,
                        level: .error,
                        title: "Failed to open temporary in-memory LocalStore during mid-mount user-id change",
                        detail: error.localizedDescription
                    )
                }
            } else {
                session.localStore = nil
                previousTail = session.activeEventRouter.resetForAccountUserChange(temporaryStore: nil)
                HCDiagnosticSink.record(
                    category: .app,
                    level: .error,
                    title: "Failed to open temporary in-memory LocalStore during mid-mount user-id change",
                    detail: "missing valid AccountIdentityKey"
                )
            }
            if let supersededTemp {
                session.taskScope.spawn {
                    await previousTail?.value
                    AccountSession.closeLocalStoreLoggingFailure(
                        supersededTemp,
                        context: "superseded mid-mount temporary store"
                    )
                }
            }
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Fenced in-flight LocalStore mount after server user-id recreation",
                detail: "epoch=\(resetEpoch) discardedMemoryOutbox=\(discardedMemoryOutboxCount)"
            )
            return
        }

        guard let oldStore = session.localStore else {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Scheduled pre-mount LocalStore wipe after server user-id recreation",
                detail: "epoch=\(resetEpoch) discardedMemoryOutbox=\(discardedMemoryOutboxCount)"
            )
            return
        }

        if oldStore.databaseURL != nil {
            let inferredRoot = oldStore.directoryURL?.deletingLastPathComponent()
                ?? appEnvironment?.localStoreRootDirectory
            session.pendingDiskResetTarget = AccountSession.PendingDiskLocalStoreResetTarget(
                account: oldStore.account,
                rootDirectory: inferredRoot
            )
        }
        let account = session.pendingDiskResetTarget?.account ?? oldStore.account
        let diskTarget = session.pendingDiskResetTarget
        let shouldReopenOnDisk = diskTarget != nil && !session.isEphemeral
        let currentNow = now()
        let previousResetTask = session.userChangeLocalStoreResetTask
        #if DEBUG
        let beforeReopenHook = session.userChangeLocalStoreResetBeforeReopenHook
        #endif

        session.observedSessions = []
        session.observedOutboxCount = 0

        let temporaryMemoryStore: LocalStore?
        let previousStoreWriteTail: Task<Void, Never>?
        do {
            let freshMemory = try session.openInMemoryLocalStore(account: account)
            temporaryMemoryStore = freshMemory
            session.localStore = freshMemory
            previousStoreWriteTail = session.activeEventRouter.resetForAccountUserChange(temporaryStore: freshMemory)
            session.startLocalStoreObservations()
        } catch {
            temporaryMemoryStore = nil
            session.localStore = nil
            previousStoreWriteTail = session.activeEventRouter.resetForAccountUserChange(temporaryStore: nil)
            HCDiagnosticSink.record(
                category: .app,
                level: .error,
                title: "Failed to open temporary in-memory LocalStore during user-id change reset",
                detail: error.localizedDescription
            )
        }

        let resetTask = session.taskScope.spawn { [weak self, weak session] in
            // Serialize chained user-id resets (`u1 -> u2 -> u3`) and drain any enqueued background
            // writes targeting `oldStore` before closing its pool and removing `<sha256>/state.sqlite`.
            await previousResetTask?.value
            await previousStoreWriteTail?.value

            guard let session else {
                AccountSession.closeLocalStoreLoggingFailure(oldStore, context: "deallocated session oldStore")
                AccountSession.closeLocalStoreLoggingFailure(
                    temporaryMemoryStore,
                    context: "deallocated session temporaryMemoryStore"
                )
                return
            }

            var discardedSQLiteOutboxCount = 0
            var diskWipeSucceeded = false
            if oldStore.databaseURL != nil {
                do {
                    discardedSQLiteOutboxCount = try await session.wipeStaleDiskLocalStore(oldStore)
                    diskWipeSucceeded = true
                } catch {
                    AccountSession.closeLocalStoreLoggingFailure(oldStore, context: "failed disk wipe oldStore")
                    diskWipeSucceeded = false
                    HCDiagnosticSink.record(
                        category: .app,
                        level: .error,
                        title: "Failed to wipe previous user LocalStore on user-id change; staying fail-closed in memory",
                        detail: error.localizedDescription
                    )
                }
            } else {
                // `oldStore` is an in-memory store whose writer & outbox drainers were already detached
                // synchronously above (`cancelAllOutboxTasks()` + `eventRouter.resetForAccountUserChange`).
                // Finalize its pool with explicit diagnostics, then still enforce any pending on-disk
                // SQLite wipe so Fail-Closed isolation (`pendingLocalStoreDiskWipeDefaultsKey`) holds.
                if !oldStore.isClosed {
                    do {
                        _ = try await oldStore.end(.signOut(forceDiscardOutbox: true))
                    } catch {
                        AccountSession.closeLocalStoreLoggingFailure(
                            oldStore,
                            context: "failed end of previous in-memory LocalStore"
                        )
                        HCDiagnosticSink.record(
                            category: .app,
                            level: .error,
                            title: "Failed to end previous in-memory LocalStore on user-id change",
                            detail: error.localizedDescription
                        )
                    }
                }
                if shouldReopenOnDisk, let diskTarget, session.hasPendingLocalStoreDiskWipe {
                    var staleToClose: LocalStore?
                    do {
                        let staleDisk = try await LocalStore.openAsync(
                            account: diskTarget.account,
                            rootDirectory: diskTarget.rootDirectory,
                            now: currentNow
                        )
                        staleToClose = staleDisk
                        discardedSQLiteOutboxCount = try await session.wipeStaleDiskLocalStore(staleDisk)
                        staleToClose = nil
                        diskWipeSucceeded = true
                    } catch {
                        AccountSession.closeLocalStoreLoggingFailure(
                            staleToClose,
                            context: "failed retry wipe staleDisk"
                        )
                        diskWipeSucceeded = false
                        HCDiagnosticSink.record(
                            category: .app,
                            level: .error,
                            title: "Failed retry wipe of stale disk LocalStore on user-id change; staying fail-closed in memory",
                            detail: error.localizedDescription
                        )
                    }
                } else {
                    diskWipeSucceeded = !session.hasPendingLocalStoreDiskWipe
                }
            }

            guard diskWipeSucceeded else {
                self?.markPendingLocalStoreDiskWipe(true)
                return
            }

            if let self, self.sharedData.messageCacheUserEpoch == resetEpoch {
                self.markPendingLocalStoreDiskWipe(false)
            }

            let totalDiscardedOutbox = max(discardedMemoryOutboxCount, discardedSQLiteOutboxCount)
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Wiped previous user LocalStore after server user-id recreation",
                detail: "epoch=\(resetEpoch) prevChanged=\(previousUserId != newUserId) discardedOutbox=\(totalDiscardedOutbox)"
            )

            #if DEBUG
            await beforeReopenHook?()
            #endif

            // Ownership invariant for `temporaryMemoryStore`: it was stored in `session.localStore`
            // synchronously before spawning `resetTask`. Therefore:
            // - If a newer `user.id` epoch reset superseded this task, that newer reset captured
            //   `temporaryMemoryStore` as its `oldStore` and closes it after draining `previousStoreWriteTail`.
            // - If `AccountSession.close` aborted this task, `close` captured `temporaryMemoryStore`
            //   as `mountedLocalStore` and closes it after `cancelAllAndWait()` + `routerHook?.stop()`.
            // - Only when cutover succeeds below (`session.localStore = reopened`) does this task
            //   retire `temporaryMemoryStore`.
            guard let self, !session.shouldAbortLocalStoreMount,
                  self.sharedData.messageCacheUserEpoch == resetEpoch else {
                return
            }

            guard shouldReopenOnDisk, let diskTarget else { return }

            do {
                let reopened = try await LocalStore.openAsync(
                    account: diskTarget.account,
                    rootDirectory: diskTarget.rootDirectory,
                    now: currentNow
                )
                var reopenedTransferred = false
                defer {
                    if !reopenedTransferred {
                        AccountSession.closeLocalStoreLoggingFailure(
                            reopened,
                            context: "superseded reopened LocalStore during user-id reset"
                        )
                    }
                }
                guard !session.shouldAbortLocalStoreMount,
                      self.sharedData.messageCacheUserEpoch == resetEpoch else {
                    return
                }

                if let temporaryMemoryStore {
                    let didCutover: Bool
                    do {
                        didCutover = try await session.activeEventRouter.cutoverTemporaryInMemoryStore(
                            temporaryMemoryStore,
                            to: reopened
                        )
                    } catch {
                        AccountSession.closeLocalStoreLoggingFailure(
                            reopened,
                            context: "failed cutover reopened LocalStore"
                        )
                        reopenedTransferred = true
                        throw error
                    }
                    guard didCutover,
                          !session.shouldAbortLocalStoreMount,
                          self.sharedData.messageCacheUserEpoch == resetEpoch else {
                        if didCutover, session.activeEventRouter.isAttached(to: reopened) {
                            let tail = session.activeEventRouter.resetForAccountUserChange(
                                temporaryStore: session.localStore !== reopened ? session.localStore : nil
                            )
                            await tail?.value
                        }
                        if !didCutover,
                           !session.shouldAbortLocalStoreMount,
                           self.sharedData.messageCacheUserEpoch == resetEpoch {
                            HCDiagnosticSink.record(
                                category: .app,
                                level: .warning,
                                title: "Declined temporary in-memory LocalStore cutover after user-id reset; staying in memory",
                                detail: "epoch=\(resetEpoch)"
                            )
                        }
                        return
                    }
                    session.localStore = reopened
                    reopenedTransferred = true
                    AccountSession.closeLocalStoreLoggingFailure(
                        temporaryMemoryStore,
                        context: "temporary in-memory LocalStore after cutover"
                    )
                } else {
                    session.localStore = reopened
                    reopenedTransferred = true
                    await session.activeEventRouter.attach(localStore: reopened)
                }

                if self.sharedData.messageCacheUserEpoch == resetEpoch {
                    session.pendingDiskResetTarget = nil
                    session.startLocalStoreObservations()
                }
            } catch {
                HCDiagnosticSink.record(
                    category: .app,
                    level: .error,
                    title: "Failed to reopen disk LocalStore after user-id change reset",
                    detail: error.localizedDescription
                )
            }
        }
        session.userChangeLocalStoreResetTask = resetTask
    }

    // MARK: - Task Cancellation

    func cancelAllStoreTasks() {
        cancelInputAndAuthTasks()
        cancelCacheAndSyncTasks()
        cancelStreamingAndPollingTasks()
        refreshCoalescer.resetAll()
    }

    private func cancelInputAndAuthTasks() {
        appEnvironment?.cancelVoiceDictationInScenes(matching: accountSession)
        passkeyCoordinator?.cancelActiveRequests()
        passkeyCoordinator = nil
        cancelAllOutboxTasks()
    }

    private func cancelCacheAndSyncTasks() {
        for (_, task) in messageCacheHydrateTasks {
            task.cancel()
        }
        messageCacheHydrateTasks.removeAll()

        for (_, task) in messageCachePersistTasks {
            task.cancel()
        }
        messageCachePersistTasks.removeAll()

        backgroundWarmupTask?.cancel()
        backgroundWarmupTask = nil

        tracePrefetchTask?.cancel()
        tracePrefetchTask = nil

        for entry in turnTraceInFlightTasks.values {
            entry.task.cancel()
        }
        turnTraceInFlightTasks.removeAll()

        foregroundInboxTask?.cancel()
        foregroundInboxTask = nil

        pendingBadgeScanTask?.cancel()
        pendingBadgeScanTask = nil

        pendingLiveBootstrapTask?.cancel()
        pendingLiveBootstrapTask = nil
    }

    private func cancelStreamingAndPollingTasks() {
        for (_, task) in socketSyncTasks {
            task.cancel()
        }
        socketSyncTasks.removeAll()

        for (_, task) in postCompletionRetryTasksBySessionKey {
            task.cancel()
        }
        postCompletionRetryTasksBySessionKey.removeAll()

        wsListenerTask?.cancel()
        wsListenerTask = nil

        localDraftWrite.flush()
        draftPersistence.cancel()

        for task in interruptFallbackTasks.values {
            task.cancel()
        }
        interruptFallbackTasks = [:]

        sharedData.automationsStore.reset()
        sharedData.workItemsStore.reset()
    }

    // MARK: - Transient View State Reset

    func resetTransientViewState() {
        resetAuthAndErrorTransientState()
        resetComposerAndSelectionTransientState()
        resetNavigationAndSheetTransientState()
        resetLoadingAndCacheTransientState()
    }

    private func resetAuthAndErrorTransientState() {
        busyRequests = [:]
        serverSwitchAttempt = UUID()
        isSwitchingServer = false
        isAuthenticatingPasskey = false
        pendingAuthClient = nil
        pendingAuthURL = nil
        mfaChallenge = nil
        pendingPairConfirmation = nil
        clearPendingLockedPairingLink()
        authError = nil
        chatError = nil
        platformToast = nil
        domainErrors = [:]
        workflowBusyKeys = []
        turnTraceLoadingKeys = []
        turnTraceFailedKeys = []
        actingFollowUpIds = []
        isUpdatingModelSelection = false
        modelUpdateError = nil
        modelSelectionError = nil
        isRefreshingInbox = false
        requestingBadgePermission = false
        badgePreferenceRequest = UUID()
    }

    private func resetComposerAndSelectionTransientState() {
        expandedWorkspaces = []
        visibleSessionLimitByWorkspace = [:]
        visibleFeedLimitByFilter = [:]
        isSwitchingSessionDraft = true
        selectedWorkspaceJid = nil
        selectedSessionId = nil
        composerText = ""
        composerAttachments = []
        attachmentsBySessionKey = [:]
        replyingToMessageBySessionKey = [:]
        isSwitchingSessionDraft = false
        composerFollowUpMode = .queue
        isChatKeyboardActive = false
        favoriteModelKeys = []
    }

    private func resetNavigationAndSheetTransientState() {
        selectedTab = .chat
        pendingOpenChatDetail = false
        inspectorPresented = false
        chatInboxPresented = false
        showWorkspaceFilesSheet = false
        platformPath = []
        selectedPlatformDestination = .appearance
        contextResetTarget = nil
        showCreateWorkspace = false
        newSessionWorkspaceJid = nil
        profileBindingWorkspaceJid = nil
        imBindingTarget = nil
        deferredSessionCreationWorkspaceJid = nil
        commandPalettePresented = false
        fileBrowseRequest = UUID()
    }

    private func resetLoadingAndCacheTransientState() {
        loadingMessageKeys = []
        sessionContentLoadsInFlight = []
        loadedPlatformCounts = []
        serverConfirmedSessions.removeAll()
        cachePlaceholderIdsBySessionKey.removeAll()
        sharedData.threadLedger.reset()
        needsLiveBootstrapAfterCacheHydration = false
        stagingSessionKeys = []
        isCreatingSession = false
        isLoadingSessions = false
        isLoadingFiles = false
        isUploadingFile = false
        isLoadingModelSelection = false
        isLoadingOlderMessages = false
        isRefreshingDomain = false
    }
}
