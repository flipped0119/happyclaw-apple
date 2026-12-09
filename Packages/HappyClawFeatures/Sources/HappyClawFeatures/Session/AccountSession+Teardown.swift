import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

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

    // MARK: - Task Cancellation

    func cancelAllStoreTasks() {
        cancelInputAndAuthTasks()
        cancelCacheAndSyncTasks()
        cancelStreamingAndPollingTasks()
        refreshCoalescer.resetAll()
    }

    private func cancelInputAndAuthTasks() {
        voiceDictation.cancel()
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

        streamFlushTask?.cancel()
        streamFlushTask = nil

        wsListenerTask?.cancel()
        wsListenerTask = nil

        draftSaveTask?.cancel()
        draftSaveTask = nil

        for task in interruptFallbackTasks.values {
            task.cancel()
        }
        interruptFallbackTasks = [:]

        for task in workItemsTaskByJid.values {
            task.cancel()
        }
        workItemsTaskByJid = [:]

        for task in workItemsTrailingTaskByJid.values {
            task.cancel()
        }
        workItemsTrailingTaskByJid = [:]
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
        workItemsRequestSeqByJid = [:]
        workItemsLastLoadedAtByJid = [:]
        workspaceWorkItemsByJid = [:]
        workItemsErrorByJid = [:]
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
        serverAudioTranscribeStatus = AudioTranscribeStatus(configured: false, model: nil)
    }

    private func resetNavigationAndSheetTransientState() {
        selectedTab = .chat
        pendingOpenChatDetail = false
        inspectorPresented = false
        chatInboxPresented = false
        showWorkspaceFilesSheet = false
        platformPath = []
        selectedPlatformDestination = .appearance
        cloudSyncedCrashSummary = nil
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
        isLoadingImGroups = false
        isSyncingImGroups = false
        loadingMessageKeys = []
        sessionContentLoadsInFlight = []
        loadedPlatformCounts = []
        loadedMemoryWorkspaceJid = nil
        unavailableMemoryWorkspaceJid = nil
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
        isLoadingAgents = false
        isLoadingAutomations = false
        isLoadingCapabilities = false
        isLoadingObservability = false
    }
}
