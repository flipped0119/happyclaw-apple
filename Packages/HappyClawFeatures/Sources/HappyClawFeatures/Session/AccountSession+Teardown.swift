import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

struct MessageCacheHydrateEntry {
    let id: UUID
    let cacheKey: String
    let task: Task<Void, Never>

    var isCancelled: Bool { task.isCancelled }
    var value: Void {
        get async { await task.value }
    }

    func cancel() {
        task.cancel()
    }
}

/// Captured network and socket teardown work produced synchronously when an `AccountSession` begins closing.
@MainActor
struct SessionCloseTeardown {
    let previousCleanup: Task<Void, Never>?
    let oldSocket: HappyClawWebSocketClient?
    let oldClient: HappyClawAPIClient?
    let oldRegistration: Task<APNsRegistrationResult, Never>?
    let deviceTokens: Set<String>
    let revokeSession: Bool
    let reason: AccountCloseReason

    func disconnectSocket() async {
        await previousCleanup?.value
        if let oldSocket {
            await oldSocket.disconnect()
        }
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
        transports.http.clearCache()
        updateLocalBadge(count: 0)
        if wasPersistent {
            publishEmptySystemSnapshot()
        }

        // 重建账号数据，但继续引用进程偏好和原恢复协调器。
        sharedData.resume.reset()
        sharedData = HCSharedAppData(preferences: sharedData.preferences, resume: sharedData.resume, preservingDraftsFrom: sharedData)
        sharedData.eventRouter.projectionSink = self
        sharedData.activeSessionPersistsState = transports.persistsState
        resetTransientViewState()

        return SessionCloseTeardown(
            previousCleanup: previousCleanup,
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
        userDefaults.set(user.id, forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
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
    private func resetAccountCachesAndLocalStoreForUserIdChange(
        previousUserId: String,
        newUserId: String
    ) {
        sharedData.messageCacheUserEpoch &+= 1
        let resetEpoch = sharedData.messageCacheUserEpoch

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
        messagesBySessionKey.removeAll()
        cachePlaceholderIdsBySessionKey.removeAll()
        workspaces = []
        sessionsByWorkspace = [:]
        resetSessionPaging()
        selectedWorkspaceJid = nil
        selectedSessionId = nil

        guard let session = accountSession else {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Reset account caches after server user-id recreation (no AccountSession)",
                detail: "epoch=\(resetEpoch) discardedMemoryOutbox=\(discardedMemoryOutboxCount)"
            )
            return
        }

        guard let oldStore = session.localStore else {
            session.pendingPreMountDiskWipe = true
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
        let beforeReopenHook = session.userChangeLocalStoreResetBeforeReopenHook

        session.observedSessions = []
        session.observedOutboxCount = 0

        let temporaryMemoryStore: LocalStore?
        let previousStoreWriteTail: Task<Void, Never>?
        do {
            let freshMemory = try LocalStore.openInMemory(account: account)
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

            let discardedSQLiteOutboxCount = (try? await oldStore.reader.pendingOutboxCount()) ?? 0
            do {
                _ = try await oldStore.end(.signOut(forceDiscardOutbox: true))
            } catch {
                HCDiagnosticSink.record(
                    category: .app,
                    level: .error,
                    title: "Failed to wipe previous user LocalStore on user-id change",
                    detail: error.localizedDescription
                )
            }

            let totalDiscardedOutbox = max(discardedMemoryOutboxCount, discardedSQLiteOutboxCount)
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "Wiped previous user LocalStore after server user-id recreation",
                detail: "epoch=\(resetEpoch) prevChanged=\(previousUserId != newUserId) discardedOutbox=\(totalDiscardedOutbox)"
            )

            await beforeReopenHook?()

            guard let self, let session, !session.isClosed,
                  self.sharedData.messageCacheUserEpoch == resetEpoch else {
                if let temporaryMemoryStore {
                    try? temporaryMemoryStore.close()
                }
                return
            }

            guard shouldReopenOnDisk, let diskTarget else { return }

            do {
                let reopened = try await LocalStore.openAsync(
                    account: diskTarget.account,
                    rootDirectory: diskTarget.rootDirectory,
                    now: currentNow
                )
                guard !session.isClosed,
                      self.sharedData.messageCacheUserEpoch == resetEpoch else {
                    do {
                        try reopened.close()
                    } catch {
                        HCDiagnosticSink.record(
                            category: .app,
                            level: .warning,
                            title: "Failed to close superseded reopened LocalStore during user-id reset",
                            detail: error.localizedDescription
                        )
                    }
                    if let temporaryMemoryStore {
                        try? temporaryMemoryStore.close()
                    }
                    return
                }

                if let temporaryMemoryStore {
                    let didCutover = try await session.activeEventRouter.cutoverTemporaryInMemoryStore(
                        temporaryMemoryStore,
                        to: reopened
                    )
                    guard didCutover,
                          !session.isClosed,
                          self.sharedData.messageCacheUserEpoch == resetEpoch else {
                        try? reopened.close()
                        try? temporaryMemoryStore.close()
                        return
                    }
                    session.localStore = reopened
                    do {
                        try temporaryMemoryStore.close()
                    } catch {
                        HCDiagnosticSink.record(
                            category: .app,
                            level: .warning,
                            title: "Failed to close temporary in-memory LocalStore after cutover",
                            detail: error.localizedDescription
                        )
                    }
                } else {
                    session.localStore = reopened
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

    // MARK: - Session Message SWR Disk Cache

    /// Ephemeral local-only messages (`reply-*` streaming syntheses, `local-*` fallback sends, or
    /// `pending-*` optimistic bubbles) must never be written to the on-disk SWR cache so they cannot
    /// survive across launches or duplicate persisted server rows.
    static func isEphemeralMessage(_ message: ChatMessage) -> Bool {
        message.id.hasPrefix("reply-") || message.id.hasPrefix("local-") || message.id.hasPrefix("pending-")
    }

    func sessionMessagesCacheKey(for sessionKey: String) -> String {
        Self.sessionMessagesCacheKey(
            identityNamespace: identityNamespace,
            serverURL: serverURLString,
            userId: currentUser?.id ?? sharedData.cachedAccountUserId ?? currentUser?.username ?? "",
            sessionKey: sessionKey
        )
    }

    func messageCacheKey(for sessionKey: String) -> String? {
        sessionMessagesCacheKey(for: sessionKey)
    }

    func markAuthoritativeMessageReconcile(for sessionKey: String) {
        authoritativeMessageReconcileGenBySessionKey[sessionKey, default: 0] &+= 1
        messageCacheHydrateTasks.removeValue(forKey: sessionKey)?.cancel()
    }

    func hydrateCachedMessagesAsync(
        for sessionKey: String,
        loader: (@Sendable (String, URL?) async -> [ChatMessage]?)? = nil
    ) async {
        guard loader != nil || (persistsSessionState && enableMessageDiskCache) else { return }
        // Only hydrate sessions not yet populated in memory (`nil`).
        // Authoritatively reconciled empty sessions hold `[]` (non-nil) and must never resurrect disk snapshots.
        guard messagesBySessionKey[sessionKey] == nil else { return }
        let scope = taskScope
        let startUserEpoch = sharedData.messageCacheUserEpoch
        let reconcileGen = authoritativeMessageReconcileGenBySessionKey[sessionKey] ?? 0
        let cacheKey = sessionMessagesCacheKey(for: sessionKey)
        let directory = stateCacheDirectory
        let cached: [ChatMessage]?
        if let loader {
            cached = await loader(cacheKey, directory)
        } else {
            cached = await fetchCachedMessagesFromLocalStoreOrLegacy(
                sessionKey: sessionKey,
                cacheKey: cacheKey,
                directory: directory
            )
        }
        guard !Task.isCancelled else { return }
        guard let cached else { return }
        guard scope.isActive else { return }
        guard sharedData.messageCacheUserEpoch == startUserEpoch else { return }
        guard sessionMessagesCacheKey(for: sessionKey) == cacheKey else { return }
        guard (authoritativeMessageReconcileGenBySessionKey[sessionKey] ?? 0) == reconcileGen else { return }
        guard messagesBySessionKey[sessionKey] == nil else { return }
        let persistedOnly = cached.filter { !Self.isEphemeralMessage($0) }
        guard !persistedOnly.isEmpty else { return }
        cachePlaceholderIdsBySessionKey[sessionKey] = Set(persistedOnly.map(\.id))
        messagesBySessionKey[sessionKey] = persistedOnly
        if activeSessionKey == sessionKey { requestContentPlacement() }
        appEnvironment?.requestContentPlacement(for: sessionKey)
    }

    @discardableResult
    func scheduleHydrateCachedMessages(for sessionKey: String) -> Task<Void, Never>? {
        guard persistsSessionState, enableMessageDiskCache else { return nil }
        guard messagesBySessionKey[sessionKey] == nil else { return nil }
        let expectedCacheKey = sessionMessagesCacheKey(for: sessionKey)
        if let existing = messageCacheHydrateTasks[sessionKey] {
            if !existing.isCancelled, existing.cacheKey == expectedCacheKey {
                return existing.task
            }
            existing.cancel()
            messageCacheHydrateTasks.removeValue(forKey: sessionKey)
        }
        let entryID = UUID()
        let task = taskScope.spawnKeyed("hydrate-cache:\(sessionKey)") { [weak self] in
            defer {
                if let self, self.messageCacheHydrateTasks[sessionKey]?.id == entryID {
                    self.messageCacheHydrateTasks.removeValue(forKey: sessionKey)
                }
            }
            guard let self else { return }
            await self.hydrateCachedMessagesAsync(for: sessionKey)
        }
        messageCacheHydrateTasks[sessionKey] = MessageCacheHydrateEntry(
            id: entryID,
            cacheKey: expectedCacheKey,
            task: task
        )
        return task
    }

    func persistCachedMessages(for sessionKey: String) {
        guard persistsSessionState, enableMessageDiskCache, let dir = stateCacheDirectory else { return }
        messageCachePersistTasks[sessionKey]?.cancel()
        messageCachePersistTasks[sessionKey] = nil
        let messages = (messagesBySessionKey[sessionKey] ?? []).filter { !Self.isEphemeralMessage($0) }
        let snapshot = Array(messages.suffix(100))
        if snapshot.isEmpty {
            evictCachedMessages(for: sessionKey)
            return
        }
        HCStateCache.saveIfChanged(
            sessionMessagesCacheKey(for: sessionKey),
            value: snapshot,
            in: dir
        )
    }

    func schedulePersistCachedMessages(for sessionKey: String, delay: Duration = .milliseconds(450)) {
        guard persistsSessionState, enableMessageDiskCache else { return }
        let scope = taskScope
        let startUserEpoch = sharedData.messageCacheUserEpoch
        messageCachePersistTasks[sessionKey]?.cancel()
        messageCachePersistTasks[sessionKey] = taskScope.spawnKeyed("persist-cache:\(sessionKey)") { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, scope.isActive,
                  self.sharedData.messageCacheUserEpoch == startUserEpoch else { return }
            self.messageCachePersistTasks[sessionKey] = nil
            self.persistCachedMessages(for: sessionKey)
        }
    }

    func flushPendingMessageCachePersists() {
        let pendingKeys = Array(messageCachePersistTasks.keys)
        for key in pendingKeys {
            persistCachedMessages(for: key)
        }
    }

    func evictCachedMessages(for sessionKey: String) {
        messageCachePersistTasks[sessionKey]?.cancel()
        messageCachePersistTasks[sessionKey] = nil
        guard persistsSessionState, enableMessageDiskCache, let dir = stateCacheDirectory else { return }
        HCStateCache.remove(sessionMessagesCacheKey(for: sessionKey), in: dir)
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

        draftSaveTask?.cancel()
        draftSaveTask = nil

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
