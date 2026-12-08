import Foundation
import HappyClawCore
import HappyClawKit
#if os(iOS)
import WidgetKit
#endif

extension AppStore {
    public func makeWindowStore() -> AppStore {
        AppStore(keychain: keychain, userDefaults: userDefaults, cloudStore: UbiquitousKeyValueStoreAdapter(),
                 urlSession: urlSession, stateCacheDirectory: stateCacheRootDirectory,
                 autoRestore: false, enableWebSocket: false, windowOwner: windowOwner ?? self)
    }

    public func seedWindowSelectionIfNeeded() async {
        guard case .connected = connectionState, selectedWorkspaceJid == nil else { return }
        let jid = windowOwner?.selectedWorkspaceJid ?? workspaces.first?.jid
        guard let jid, workspaces.contains(where: { $0.jid == jid }) else { return }
        let sid = (windowOwner?.selectedWorkspaceJid == jid ? windowOwner?.selectedSessionId : nil)
            ?? sessionsByWorkspace[jid]?.first?.id
        guard let sid else { return }
        await selectSession(
            workspaceJid: jid,
            sessionId: sid,
            switchToChat: windowOwner?.pendingOpenChatDetail == true || isDemoMode
        )
    }

    public func resetWindowForIdentityChange() {
        voiceDictation.cancel()
        draftSaveTask?.cancel(); draftSaveTask = nil
        tracePrefetchTask?.cancel(); tracePrefetchTask = nil
        turnTraceInFlightTasks.values.forEach { $0.task.cancel() }
        turnTraceInFlightTasks.removeAll()
        busyRequests = [:]; refreshCoalescer.resetAll()
        serverSwitchAttempt = UUID(); isSwitchingServer = false; isAuthenticatingPasskey = false
        pendingAuthClient = nil; pendingAuthURL = nil; mfaChallenge = nil; pendingPairConfirmation = nil
        clearPendingLockedPairingLink()
        passkeyCoordinator?.cancelActiveRequests(); passkeyCoordinator = nil; authError = nil
        workflowBusyKeys = []; turnTraceLoadingKeys = []; actingFollowUpIds = []
        isUpdatingModelSelection = false; isRefreshingInbox = false
        requestingBadgePermission = false; badgePreferenceRequest = UUID()
        workItemsTaskByJid.values.forEach { $0.cancel() }
        workItemsTrailingTaskByJid.values.forEach { $0.cancel() }
        workItemsTaskByJid = [:]; workItemsTrailingTaskByJid = [:]; workItemsRequestSeqByJid = [:]; workItemsLastLoadedAtByJid = [:]
        expandedWorkspaces = []; visibleSessionLimitByWorkspace = [:]; visibleFeedLimitByFilter = [:]; workspaceWorkItemsByJid = [:]; workItemsErrorByJid = [:]
        isSwitchingSessionDraft = true
        selectedWorkspaceJid = nil; selectedSessionId = nil
        composerText = ""; composerAttachments = []; attachmentsBySessionKey = [:]
        replyingToMessageBySessionKey = [:]
        isSwitchingSessionDraft = false
        inspectorPresented = false; chatInboxPresented = false; platformPath = []; selectedPlatformDestination = .appearance; chatError = nil
        cloudSyncedCrashSummary = nil
        contextResetTarget = nil; showCreateWorkspace = false
        newSessionWorkspaceJid = nil; profileBindingWorkspaceJid = nil; imBindingTarget = nil
        isLoadingImGroups = false; isSyncingImGroups = false
        deferredSessionCreationWorkspaceJid = nil; commandPalettePresented = false
        loadingMessageKeys = []; sessionContentLoadsInFlight = []; loadedPlatformCounts = []; loadedMemoryWorkspaceJid = nil; unavailableMemoryWorkspaceJid = nil
        isCreatingSession = false; isLoadingSessions = false
        isLoadingFiles = false; isUploadingFile = false; isLoadingModelSelection = false
        isLoadingOlderMessages = false; isRefreshingDomain = false; domainErrors = [:]
        isLoadingAgents = false; isLoadingAutomations = false
        isLoadingCapabilities = false; isLoadingObservability = false
        modelSelectionError = nil; modelUpdateError = nil; fileBrowseRequest = UUID()
    }

    public var systemSnapshot: HCSystemSnapshot {
        guard case .connected = connectionState else { return HCSystemSnapshot(updatedAt: .distantPast) }
        let runningSessions = workspaces.reduce(0) { total, ws in total + (sessionsByWorkspace[ws.jid] ?? []).filter { isSessionRunning(workspaceJid: ws.jid, sessionId: $0.id) }.count }
        let runningDelegations = workspaceWorkItemsByJid.values.joined().filter { $0.isDelegated && $0.isOpen && $0.stage != "failed" && $0.stage != "ready" }.count
        let running = runningSessions + min(runningDelegations, 6) // the former activity rows tracked at most six delegated items
        let recent = workspaces.flatMap { ws in
            (sessionsByWorkspace[ws.jid] ?? []).map { session in
                (session.lastActiveAt ?? session.createdAt, HCSystemSnapshot.RecentSession(
                    workspace: ws.jid, workspaceName: ws.name, session: session.id, name: session.name))
            }
        }.sorted { $0.0 > $1.0 }.prefix(5).map(\.1)
        return HCSystemSnapshot(updatedAt: .distantPast, running: running, pending: pendingInboxCount, recent: recent)
    }

    /// Debounced publication is driven by model changes, not a foreground polling timer.
    public func publishSystemSnapshot(appLock: AppLockCoordinator = .shared) {
        guard let snapshotStore = HCSystemSnapshotStore.configured() else { return }
        let snapshot = AppLockSecurityBridge.makePersistedSnapshot(base: systemSnapshot, appLock: appLock)
        do {
            try snapshotStore.write(snapshot)
            #if os(iOS)
            WidgetCenter.shared.reloadTimelines(ofKind: "HappyClawStatus")
            #endif
        } catch { showToast("小组件更新失败：\(error.localizedDescription)") }
    }

    func publishEmptySystemSnapshot() {
        guard let snapshotStore = HCSystemSnapshotStore.configured() else { return }
        do {
            try snapshotStore.write(HCSystemSnapshot())
            #if os(iOS)
            WidgetCenter.shared.reloadTimelines(ofKind: "HappyClawStatus")
            #endif
        } catch { showToast("小组件清理失败：\(error.localizedDescription)") }
    }

    func mirrorExtensionCredentials(appLock: AppLockCoordinator = .shared) {
        let isLive: Bool = { if case .connected(demo: false) = connectionState { return true }; return false }()
        let creds = keychain.load(authenticationContext: appLock.lastAuthenticatedContext?.rawValue)
        _ = AppLockSecurityBridge.syncExtensionCredentials(
            credentials: creds, isLiveConnected: isLive,
            isAppLockEnabled: appLock.isEnabled, extensionStore: KeychainStore.extensionStore()
        )
    }

    /// A shortcut is an explicit send action; external deep links only prepare a draft.
    @discardableResult
    public func performSystemRoute(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil
    ) async -> Bool {
        let appLock = appLock ?? .shared
        guard !appLock.isLocked else {
            if !send {
                pendingSystemRoute = route
                schedulePendingAppLockDrain(on: appLock)
            }
            return false
        }
        guard case .connected = connectionState else {
            pendingSystemRoute = route
            showToast("请先登录，再继续快捷操作")
            return false
        }
        let generation = loginGeneration
        switch route {
        case .pending:
            // 与对话页的收件箱按钮一致：iOS / iPadOS 在对话页内打开，macOS 走平台侧栏。
            openInbox()
            return true
        case let .tab(target):
            switch target {
            case .chat: selectedTab = .chat
            case .agents: selectedTab = .agents
            case .automations: selectedTab = .automations
            case .platform: selectedTab = .platform
            case .inbox: openInbox()
            case .settings: openPlatformDestination(.appearance)
            }
            return true
        case let .newTask(_, prompt, _), let .ask(prompt, _, _):
            if prompt.count > 32_000 || (send && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                showToast("提示词不能为空且不能超过 32000 字符"); return false
            }
        case .session, .files:
            break
        }

        if workspaces.isEmpty { await refreshWorkspaces() }
        guard isCurrentGeneration(generation), !appLock.isLocked else { return false }

        let targetWorkspaceQuery: String?
        switch route {
        case let .newTask(value, _, _), let .session(value, _):
            targetWorkspaceQuery = value
        case let .ask(_, optionalWs, _), let .files(optionalWs, _):
            targetWorkspaceQuery = optionalWs
        case .pending, .tab:
            return true
        }

        let ws: WorkspaceGroup
        if let query = targetWorkspaceQuery, !query.isEmpty {
            // Exact IDs are preferred; ambiguous workspace names must never route to the wrong server task.
            let exactIDs = workspaces.filter { $0.jid == query }
            let matches = exactIDs.isEmpty ? workspaces.filter { $0.name == query } : exactIDs
            guard matches.count == 1, let matched = matches.first else {
                showToast("找不到唯一工作区「\(query)」，请检查当前服务器与工作区名称")
                return false
            }
            ws = matched
        } else if let fallback = selectedWorkspace ?? workspaces.first(where: { $0.isMyHome == true || $0.isHome == true }) ?? workspaces.first {
            ws = fallback
        } else {
            showToast("当前没有可用的工作区")
            return false
        }

        switch route {
        case let .session(_, id):
            await refreshSessions(workspaceJid: ws.jid)
            guard isCurrentGeneration(generation), !appLock.isLocked else { return false }
            await ensureSessionLoaded(workspaceJid: ws.jid, sessionId: id)
            guard isCurrentGeneration(generation), !appLock.isLocked else { return false }
            guard sessionsByWorkspace[ws.jid]?.contains(where: { $0.id == id }) == true else {
                showToast("会话不存在或已删除"); return false
            }
            await selectSession(workspaceJid: ws.jid, sessionId: id, switchToChat: true)
        case let .files(_, subpath):
            selectedWorkspaceJid = ws.jid
            selectedTab = .chat
            if !subpath.isEmpty {
                pendingFilesBrowserSubpath = subpath
            }
            showWorkspaceFilesSheet = true
            return true
        case let .newTask(_, prompt, newSession), let .ask(prompt, _, newSession):
            if !composerText.isEmpty || !composerAttachments.isEmpty {
                showToast("请先发送或清空当前草稿，再发起快捷任务"); return false
            }
            let session: SessionInfo?
            if newSession && !send {
                selectedWorkspaceJid = ws.jid
                selectedSessionId = nil
                composerText = prompt
                newSessionWorkspaceJid = ws.jid
                showToast("请确认创建新会话；提示词已填入草稿")
                return true
            }
            if newSession { session = await createSession(in: ws.jid) }
            else {
                await refreshSessions(workspaceJid: ws.jid)
                guard isCurrentGeneration(generation), !appLock.isLocked else { return false }
                let list = sessionsByWorkspace[ws.jid] ?? []
                session = (selectedWorkspaceJid == ws.jid ? list.first { $0.id == selectedSessionId } : nil) ?? list.first
            }
            guard isCurrentGeneration(generation), !appLock.isLocked, let session else {
                if isCurrentGeneration(generation), !appLock.isLocked { showToast("无法打开会话，请先创建会话") }
                return false
            }
            await selectSession(workspaceJid: ws.jid, sessionId: session.id, switchToChat: true)
            guard isCurrentGeneration(generation), !appLock.isLocked else { return false }
            // Keep an existing per-session draft intact.
            guard composerText.isEmpty, composerAttachments.isEmpty else {
                showToast("目标会话已有草稿，请处理后重试"); return false
            }
            composerText = prompt
            if send { return await sendCurrentDraft() }
        case .pending, .tab:
            break
        }
        return isCurrentGeneration(generation) && !appLock.isLocked
    }

    public func consumePendingSystemRoute(appLock: AppLockCoordinator? = nil) async {
        let appLock = appLock ?? .shared
        guard !appLock.isLocked else {
            if pendingSystemRoute != nil {
                schedulePendingAppLockDrain(on: appLock)
            }
            return
        }
        guard let route = pendingSystemRoute, case .connected = connectionState else { return }
        pendingSystemRoute = nil
        await performSystemRoute(route, appLock: appLock)
    }

    /// Pending pairing link received while App Lock was active; presented only after unlock.
    public var pendingLockedPairingLink: HCPairingLink? {
        AppStoreLockDeferredStorage.pendingPairingLink(for: self)
    }

    /// Drains any pairing link or deep-link system route that arrived while App Lock was active.
    public func consumePendingAppLockActions(appLock: AppLockCoordinator? = nil) async {
        let appLock = appLock ?? .shared
        guard !appLock.isLocked else {
            if pendingLockedPairingLink != nil || pendingSystemRoute != nil {
                schedulePendingAppLockDrain(on: appLock)
            }
            return
        }
        if let link = AppStoreLockDeferredStorage.takePendingPairingLink(for: self) {
            presentPairingLink(link, appLock: appLock)
        }
        await consumePendingSystemRoute(appLock: appLock)
    }

    func storePendingLockedPairingLink(_ link: HCPairingLink, appLock: AppLockCoordinator) {
        AppStoreLockDeferredStorage.setPendingPairingLink(link, for: self)
        schedulePendingAppLockDrain(on: appLock)
    }

    func clearPendingLockedPairingLink() {
        AppStoreLockDeferredStorage.setPendingPairingLink(nil, for: self)
    }

    func schedulePendingAppLockDrain(on appLock: AppLockCoordinator) {
        AppStoreLockDeferredStorage.scheduleUnlockDrain(for: self, on: appLock)
    }
}

@MainActor
private enum AppStoreLockDeferredStorage {
    @MainActor
    final class Entry {
        weak var store: AppStore?
        var pendingPairingLink: HCPairingLink?
        weak var observedLock: AppLockCoordinator?
        var observerToken: UUID?

        init(store: AppStore) {
            self.store = store
        }

        func clearObserver() {
            if let lock = observedLock, let token = observerToken {
                lock.removeUnlockObserver(token)
            }
            observedLock = nil
            observerToken = nil
        }
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]

    private static func prune() {
        let deadKeys = entries.compactMap { $0.value.store == nil ? $0.key : nil }
        for key in deadKeys {
            entries[key]?.clearObserver()
            entries.removeValue(forKey: key)
        }
    }

    private static func entry(for store: AppStore, create: Bool) -> Entry? {
        prune()
        let key = ObjectIdentifier(store)
        if let existing = entries[key] {
            return existing
        }
        guard create else { return nil }
        let created = Entry(store: store)
        entries[key] = created
        return created
    }

    static func pendingPairingLink(for store: AppStore) -> HCPairingLink? {
        entry(for: store, create: false)?.pendingPairingLink
    }

    static func setPendingPairingLink(_ link: HCPairingLink?, for store: AppStore) {
        guard let entry = entry(for: store, create: link != nil) else { return }
        entry.pendingPairingLink = link
        cleanupIfEmpty(store: store, key: ObjectIdentifier(store), entry: entry)
    }

    static func takePendingPairingLink(for store: AppStore) -> HCPairingLink? {
        guard let entry = entry(for: store, create: false) else { return nil }
        let link = entry.pendingPairingLink
        entry.pendingPairingLink = nil
        cleanupIfEmpty(store: store, key: ObjectIdentifier(store), entry: entry)
        return link
    }

    static func scheduleUnlockDrain(for store: AppStore, on appLock: AppLockCoordinator) {
        guard let entry = entry(for: store, create: true) else { return }
        if entry.observedLock === appLock, entry.observerToken != nil {
            return
        }
        entry.clearObserver()
        let storeKey = ObjectIdentifier(store)
        let token = appLock.addUnlockObserver { [weak store, weak appLock] in
            if let existing = Self.entries[storeKey] {
                existing.clearObserver()
                Self.cleanupIfEmpty(store: store, key: storeKey, entry: existing)
            }
            guard let store, let appLock else { return }
            Task { @MainActor [weak store, weak appLock] in
                guard let store, let appLock else { return }
                await store.consumePendingAppLockActions(appLock: appLock)
            }
        }
        entry.observedLock = appLock
        entry.observerToken = token
    }

    private static func cleanupIfEmpty(store: AppStore?, key: ObjectIdentifier, entry: Entry) {
        if store == nil {
            entry.clearObserver()
            entries.removeValue(forKey: key)
        } else if entry.pendingPairingLink == nil && entry.observerToken == nil {
            entries.removeValue(forKey: key)
        }
    }
}

extension AppStore {
    public var systemIdentityGeneration: UUID { loginGeneration }
}
