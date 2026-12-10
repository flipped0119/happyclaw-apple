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

    func applyAuthenticatedCurrentUser(_ newValue: UserPublic?) {
        sharedData.currentUser = newValue
        guard let user = newValue, !user.id.isEmpty,
              persistsSessionState, identityNamespace != "signed-out" else { return }
        if let previousUserId = sharedData.cachedAccountUserId,
           !previousUserId.isEmpty,
           previousUserId != user.id {
            invalidateAllMessageCachesForAccountUserChange()
        }
        sharedData.cachedAccountUserId = user.id
        userDefaults.set(user.id, forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
    }

    /// Invalidates all in-memory, legacy `HCStateCache`, and account-scoped SQLite `LocalStore` data when
    /// the server resolves the same `(serverURL, username)` identity to a different `user.id` (for example,
    /// after an account was deleted and recreated on the server).
    ///
    /// - Important: Any unsent outbox messages persisted under the previous `user.id` are intentionally and
    ///   irreversibly discarded (`forceDiscardOutbox: true`) so messages authored by the old user identity
    ///   can never be transmitted under the newly recreated user identity.
    private func invalidateAllMessageCachesForAccountUserChange() {
        sharedData.messageCacheUserEpoch &+= 1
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
        if let session = accountSession, let oldStore = session.localStore {
            let wasDiskBacked = oldStore.databaseURL != nil
            let account = oldStore.account
            session.observedSessions = []
            session.observedOutboxCount = 0
            do {
                let freshMemory = try LocalStore.openInMemory(account: account)
                session.localStore = freshMemory
                session.activeEventRouter.bind(localStore: freshMemory)
            } catch {
                session.localStore = nil
                HCDiagnosticSink.record(
                    category: .app,
                    level: .error,
                    title: "Failed to open temporary in-memory LocalStore during user-id change reset",
                    detail: error.localizedDescription
                )
            }
            let rootDir = appEnvironment?.localStoreRootDirectory
            let allowDisk = appEnvironment?.allowsDiskLocalStore ?? false
            let currentNow = now()
            session.taskScope.spawnKeyed("reset-localstore-user-change") { [weak session] in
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
                guard wasDiskBacked, allowDisk, let session, !session.isClosed else { return }
                do {
                    let reopened = try await LocalStore.openAsync(
                        account: account,
                        rootDirectory: rootDir,
                        now: currentNow
                    )
                    guard !session.isClosed else {
                        do {
                            try reopened.close()
                        } catch {
                            HCDiagnosticSink.record(
                                category: .app,
                                level: .warning,
                                title: "Failed to close reopened LocalStore after session closed mid-reset",
                                detail: error.localizedDescription
                            )
                        }
                        return
                    }
                    session.localStore = reopened
                    await session.activeEventRouter.attach(localStore: reopened)
                    session.startLocalStoreObservations()
                } catch {
                    HCDiagnosticSink.record(
                        category: .app,
                        level: .error,
                        title: "Failed to reopen disk LocalStore after user-id change reset",
                        detail: error.localizedDescription
                    )
                }
            }
        }
        messagesBySessionKey.removeAll()
        cachePlaceholderIdsBySessionKey.removeAll()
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
