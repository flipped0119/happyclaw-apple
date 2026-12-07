import Foundation
import HappyClawCore
import HappyClawKit

extension AccountSession {
    /// Why a session ends. Decides which durable, account-scoped data is deleted on the way out.
    public enum EndReason: Equatable, Sendable {
        /// The user signed out: delete credentials and reading positions, and the outbox when
        /// `clearOutbox` (a demo sign-out or switching into demo keeps it).
        case signOut(clearOutbox: Bool)
        /// The server rejected the token (401): delete credentials only. The outbox, drafts and
        /// reading positions stay for the same identity's next sign-in.
        case expired
        /// Another identity (or the signed-out state) replaces this one: delete nothing durable.
        /// `revokeSession` unregisters APNs and logs the old client out.
        case `switch`(revokeSession: Bool)

        var clearsCredentials: Bool {
            switch self {
            case .signOut, .expired: true
            case .switch: false
            }
        }

        var clearsOutbox: Bool {
            if case let .signOut(clearOutbox) = self { return clearOutbox }
            return false
        }

        var clearsReadAnchors: Bool {
            if case .signOut = self { return true }
            return false
        }

        var revokesSession: Bool {
            if case let .switch(revokeSession) = self { return revokeSession }
            return true
        }
    }

    /// Ends this session: invalidates every writer synchronously, runs the side effects that escape
    /// the process (keychain, disk caches, scoped defaults, badge, widget snapshot, shared caches),
    /// and returns the background cleanup that holds only the old client and socket, so it can never
    /// unregister a token or log out the next account. Idempotent.
    @discardableResult
    func end(reason: EndReason) -> Task<Void, Never> {
        if let endedCleanup { return endedCleanup }
        data.loginGeneration = UUID()
        tasks.cancelAll()
        guard let owner else {
            let done = Task<Void, Never> {}
            markEnded(done)
            return done
        }
        let windows = data.windows.compactMap(\.value)
        for window in windows { window.cancelWindowWork() }
        owner.cancelAllOutboxTasks()
        for task in data.interruptFallbackTasks.values { task.cancel() }
        owner.pendingLiveBootstrapTask?.cancel()
        owner.pendingLiveBootstrapTask = nil
        if let observer = owner.cloudObserver {
            NotificationCenter.default.removeObserver(observer)
            owner.cloudObserver = nil
        }

        KeychainStore.extensionStore()?.clear()
        let oldClient: HappyClawAPIClient?
        if owner.isDemoMode {
            oldClient = nil
        } else if let apiClient = data.apiClient {
            oldClient = apiClient
        } else if reason.clearsCredentials, let credentials = owner.keychain.load(), let url = URL(string: credentials.serverURL) {
            // A failed offline restore may have released its client while retaining
            // credentials and an APNs binding from the previous process.
            oldClient = HappyClawAPIClient(baseURL: url, sessionToken: credentials.sessionToken, session: owner.urlSession)
        } else {
            oldClient = nil
        }
        let oldSocket = data.wsClient
        let oldRegistration = data.apnsRegistrationTask
        var deviceTokens = data.apnsTokensForCleanup
        if let token = data.apnsRegistrationToken ?? data.registeredAPNsToken ?? APNsPushCenter.shared.deviceTokenHex {
            deviceTokens.insert(token)
        }
        let previousCleanup = data.identityCleanupTask

        HCStateCache.clearAll(in: owner.stateCacheDirectory)
        if reason.clearsOutbox { HCMessageOutboxStore.clear(in: owner.outboxDirectory) }
        if reason.clearsCredentials { owner.keychain.clear() }
        // Drafts are identity-scoped durable data and are never deleted here.
        for key in [AppStore.lastWorkspaceDefaultsKey, AppStore.lastSessionDefaultsKey, AppStore.expandedWorkspacesDefaultsKey] {
            owner.userDefaults.removeObject(forKey: owner.scopedDefaultsKey(key))
            owner.userDefaults.removeObject(forKey: key) // Discard unsafe legacy, unscoped selection.
        }
        owner.updateLocalBadge(count: 0)
        let badgeUpdate = owner.badgeUpdateTask
        ChatImageMemoryCache.shared.removeAll()
        ParsedTextCaches.removeAll()
        owner.urlSession.configuration.urlCache?.removeAllCachedResponses()
        // Reading positions are stored per identity: only a real sign-out deletes them.
        if reason.clearsReadAnchors { owner.clearLastReadAnchors() }

        // The ended data stays readable by views until they remount, but can no longer act.
        data.apiClient = nil
        data.wsClient = nil
        data.wsConnected = false
        data.identityNamespace = "signed-out"
        data.connectionState = .signedOut
        owner.publishEmptySystemSnapshot()

        let revoke = reason.revokesSession
        let endedOwner = owner
        let cleanup = Task {
            await previousCleanup?.value
            // Keeps the ended owner alive until its badge reset has reached the system.
            await badgeUpdate?.value
            _ = endedOwner
            if let oldSocket { await oldSocket.disconnect() }
            if let oldClient {
                _ = await oldRegistration?.value
                if revoke {
                    for token in deviceTokens { await oldClient.unregisterAPNsDeviceToken(token) }
                    try? await oldClient.logout()
                }
            }
        }
        data.identityCleanupTask = cleanup
        markEnded(cleanup)
        return cleanup
    }
}

extension AppStore {
    /// Cancels this scene store's in-flight work when its session ends. Fields are not cleared:
    /// the store is discarded and the next session starts with fresh stores.
    func cancelWindowWork() {
        voiceDictation.cancel()
        passkeyCoordinator?.cancelActiveRequests()
        passkeyCoordinator = nil
        clearPendingLockedPairingLink()
        backgroundWarmupTask?.cancel()
        tracePrefetchTask?.cancel()
        turnTraceInFlightTasks.values.forEach { $0.task.cancel() }
        foregroundInboxTask?.cancel()
        socketSyncTasks.values.forEach { $0.cancel() }
        postCompletionRetryTasksBySessionKey.values.forEach { $0.cancel() }
        streamFlushTask?.cancel()
        wsListenerTask?.cancel()
        draftSaveTask?.cancel()
        workItemsTaskByJid.values.forEach { $0.cancel() }
        workItemsTrailingTaskByJid.values.forEach { $0.cancel() }
        pendingBadgeScanTask?.cancel()
        messageCacheHydrateTasks.values.forEach { $0.cancel() }
        messageCachePersistTasks.values.forEach { $0.cancel() }
        refreshCoalescer.resetAll()
    }
}
