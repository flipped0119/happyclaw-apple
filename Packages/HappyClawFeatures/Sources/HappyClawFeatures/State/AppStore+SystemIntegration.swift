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
        let running = systemActivityStates.filter(\.running).count
        let recent = workspaces.flatMap { ws in
            (sessionsByWorkspace[ws.jid] ?? []).map { session in
                (session.lastActiveAt ?? session.createdAt, HCSystemSnapshot.RecentSession(
                    workspace: ws.jid, workspaceName: ws.name, session: session.id, name: session.name))
            }
        }.sorted { $0.0 > $1.0 }.prefix(5).map(\.1)
        return HCSystemSnapshot(updatedAt: .distantPast, running: running, pending: pendingInboxCount, recent: recent)
    }

    /// Debounced publication is driven by model changes, not a foreground polling timer.
    public func publishSystemSnapshot() {
        guard let snapshotStore = HCSystemSnapshotStore.configured() else { return }
        let snapshot = systemSnapshot
        do {
            try snapshotStore.write(HCSystemSnapshot(running: snapshot.running, pending: snapshot.pending, recent: snapshot.recent))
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

    func mirrorExtensionCredentials() {
        guard let shared = KeychainStore.extensionStore() else { return }
        guard !isDemoMode, case .connected = connectionState, let credentials = keychain.load() else {
            shared.clear(); return
        }
        do { try shared.save(credentials) }
        catch { showToast("分享扩展凭据同步失败：\(error.localizedDescription)") }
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

public struct HCActivitySession: Equatable, Sendable {
    public let key: String
    public let runID: String
    public let workspace: String
    public let session: String
    public let tool: String
    public let detail: String
    public let needsAnswer: Bool
    public let isApproval: Bool
    public let isBackground: Bool
    public let running: Bool
    public let failed: Bool
    public let failureAcknowledged: Bool
    public let url: URL
    public let startedAt: Date?
    public let failedAt: Date?
    public let completedAt: Date?
    public let progressDone: Int
    public let progressTotal: Int

    public init(
        key: String,
        runID: String,
        workspace: String,
        session: String,
        tool: String,
        needsAnswer: Bool,
        running: Bool,
        failed: Bool,
        url: URL,
        startedAt: Date?,
        detail: String = "",
        isApproval: Bool = false,
        isBackground: Bool = false,
        failureAcknowledged: Bool = false,
        failedAt: Date? = nil,
        completedAt: Date? = nil,
        progressDone: Int = 0,
        progressTotal: Int = 0
    ) {
        self.key = key
        self.runID = runID
        self.workspace = workspace
        self.session = session
        self.tool = tool
        self.detail = detail
        self.needsAnswer = needsAnswer
        self.isApproval = isApproval
        self.isBackground = isBackground
        self.running = running
        self.failed = failed
        self.failureAcknowledged = failureAcknowledged
        self.url = url
        self.startedAt = startedAt
        self.failedAt = failedAt
        self.completedAt = completedAt
        self.progressDone = max(0, progressDone)
        self.progressTotal = max(0, progressTotal)
    }
}

extension AppStore {
    public static let fleetRecentCompletionWindowSeconds: TimeInterval = 1800
    public static let fleetRecentFailureWindowSeconds: TimeInterval = 1800

    public var systemIdentityGeneration: UUID { loginGeneration }

    public var fleetAvatarLook: HCFleetAvatarLook {
        HCFleetAvatarLook(
            style: appearance.assistantIconStyle,
            accentPreset: appearance.brandAccentPreset,
            colorScheme: appearance.colorScheme
        )
    }

    /// Persists a stable first-observed terminal timestamp for delegated work items that lack a valid
    /// ISO8601 `updatedAt`, keeping `systemActivityStates` strictly deterministic without calling `Date()`.
    func syncObservedWorkItemTerminalTimestamps() {
        var activeTerminalKeys: Set<String> = []
        let stamp = now()
        for items in workspaceWorkItemsByJid.values {
            for item in items where item.isDelegated {
                let key = "workitem:\(item.id)"
                if item.stage == "ready" || item.stage == "failed" {
                    activeTerminalKeys.insert(key)
                    if HCMultiTaskDelegationPolicy.parseISO8601(item.updatedAt) == nil,
                       sharedData.systemWorkItemObservedTerminalAt[key] == nil {
                        sharedData.systemWorkItemObservedTerminalAt[key] = stamp
                    }
                }
            }
        }
        if !sharedData.systemWorkItemObservedTerminalAt.isEmpty {
            sharedData.systemWorkItemObservedTerminalAt = sharedData.systemWorkItemObservedTerminalAt.filter {
                activeTerminalKeys.contains($0.key)
            }
        }
    }

    /// Marks a delegated work item as viewed/acknowledged in the Fleet Live Activity without mutating
    /// server-side work item status. A newer `updatedAt` later re-surfaces the item automatically.
    public func acknowledgeFleetWorkItem(id: String, at date: Date? = nil) {
        let key = "workitem:\(id)"
        var stamp = date ?? now()
        if let item = workspaceWorkItemsByJid.values.joined().first(where: { $0.id == id })
            ?? workItems.first(where: { $0.id == id }),
           let parsed = HCMultiTaskDelegationPolicy.parseISO8601(item.updatedAt),
           parsed > stamp {
            stamp = parsed
        }
        sharedData.systemAcknowledgedCompletionAt[key] = stamp
        sharedData.systemAcknowledgedFailureAt[key] = stamp
    }

    func acknowledgeFleetWorkItemsForSession(workspaceJid: String, sessionId: String, at date: Date? = nil) {
        let stamp = date ?? now()
        let workspaceItems = (workspaceWorkItemsByJid[workspaceJid] ?? []).filter {
            $0.isDelegated && ($0.agentId == sessionId || $0.originAgentId == sessionId || $0.id == sessionId)
        }
        let globalItems = workItems.filter {
            $0.isDelegated
                && ($0.workspaceJid == nil || $0.workspaceJid == workspaceJid)
                && ($0.agentId == sessionId || $0.originAgentId == sessionId || $0.id == sessionId)
        }
        var seen: Set<String> = []
        for item in workspaceItems + globalItems where seen.insert(item.id).inserted {
            if item.stage == "ready" || item.stage == "failed" {
                acknowledgeFleetWorkItem(id: item.id, at: stamp)
            }
        }
    }

    /// Shortest positive delay until any recent completion or failure expires out of the 30-minute Fleet window.
    public func nextFleetExpirationInterval(now: Date = Date()) -> TimeInterval? {
        guard case .connected = connectionState else { return nil }
        var earliest: TimeInterval?
        for entry in systemActivityStates where !entry.running {
            let remaining: TimeInterval?
            if entry.failed && !entry.failureAcknowledged, let failedAt = entry.failedAt {
                remaining = Self.fleetRecentFailureWindowSeconds - now.timeIntervalSince(failedAt)
            } else if let completedAt = entry.completedAt {
                remaining = Self.fleetRecentCompletionWindowSeconds - now.timeIntervalSince(completedAt)
            } else {
                remaining = nil
            }
            if let remaining, remaining > 0 {
                earliest = earliest.map { min($0, remaining) } ?? remaining
            }
        }
        return earliest
    }

    public var systemActivityStates: [HCActivitySession] {
        guard case .connected = connectionState else { return [] }
        var sessions: [HCActivitySession] = workspaces.flatMap { ws in
            (sessionsByWorkspace[ws.jid] ?? []).map { session in
                let key = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: session.id)
                let reducer = reducerBySessionKey[key]
                let running = isSessionRunning(workspaceJid: ws.jid, sessionId: session.id)
                let failed = !running && sharedData.systemRunFailures[key] == true
                let failedAt = failed ? sharedData.systemRunFailureAt[key] : nil
                let failureAcknowledged: Bool = {
                    guard failed, let ackAt = sharedData.systemAcknowledgedFailureAt[key] else { return false }
                    guard let failedAt else { return true }
                    return ackAt >= failedAt
                }()
                let tool = reducer?.steps.last { $0.kind == .tool && $0.status == .running }
                let isAskUser = tool?.toolName == "AskUserQuestion"
                let todos = reducer?.todos ?? []
                let doneCount = todos.filter { $0.status == "completed" }.count
                let detail: String
                if isAskUser {
                    detail = tool?.questions?.first?.question
                        ?? tool?.summary
                        ?? tool?.title
                        ?? ""
                } else if !todos.isEmpty {
                    detail = tool?.summary ?? tool?.title ?? ""
                } else {
                    // Plain foreground working rows do not display a second detail line; omit volatile
                    // tool summaries so streaming tool deltas do not churn ActivityKit update budgets.
                    detail = ""
                }
                return HCActivitySession(
                    key: key,
                    runID: loginGeneration.uuidString + ":" + (activeRunIdBySessionKey[key] ?? sharedData.systemLastRunIDs[key] ?? "observed"),
                    workspace: ws.name,
                    session: session.name,
                    tool: tool?.toolName ?? "正在执行",
                    needsAnswer: isAskUser,
                    running: running,
                    failed: failed,
                    url: HCSystemRoute.session(workspace: ws.jid, id: session.id).url,
                    startedAt: reducer?.runStartedAt,
                    detail: detail,
                    isApproval: false,
                    isBackground: false,
                    failureAcknowledged: failureAcknowledged,
                    failedAt: failedAt,
                    completedAt: running ? nil : sharedData.systemUnreadCompletedAt[key],
                    progressDone: doneCount,
                    progressTotal: todos.count
                )
            }
        }
        // Sync active or recently failed delegated multi-task work items into Dynamic Island / Live Activity (bounded).
        let workspaceNameByJid = Dictionary(workspaces.map { ($0.jid, $0.name) }, uniquingKeysWith: { _, latest in latest })
        let eligibleDelegations: [(wsJid: String, item: WorkItem)] = workspaceWorkItemsByJid
            .flatMap { wsJid, items in
                items
                    .filter { $0.isDelegated && ($0.isOpen || $0.stage == "failed") }
                    .map { (wsJid: wsJid, item: $0) }
            }
            .sorted { lhs, rhs in
                if lhs.item.isOpen != rhs.item.isOpen { return lhs.item.isOpen }
                return (lhs.item.updatedAt ?? "") > (rhs.item.updatedAt ?? "")
            }
            .prefix(6)
            .map { $0 }

        for entry in eligibleDelegations {
            let wsJid = entry.wsJid
            let item = entry.item
            let wsName = workspaceNameByJid[wsJid] ?? wsJid
            let targetSessionId = item.agentId ?? item.originAgentId ?? item.id
            let activityKey = "workitem:\(item.id)"
            let isApproval = item.needsApproval
            let needsAnswer = isApproval || item.stage == "answer" || item.stage == "blocked"
            let failed = item.stage == "failed"
            let isReady = item.stage == "ready"
            let updatedAt = HCMultiTaskDelegationPolicy.parseISO8601(item.updatedAt)
            let effectiveTerminalAt = updatedAt ?? sharedData.systemWorkItemObservedTerminalAt[activityKey]
            let failureAcknowledged: Bool = {
                guard failed, let ackAt = sharedData.systemAcknowledgedFailureAt[activityKey] else { return false }
                guard let effectiveTerminalAt else { return true }
                return ackAt >= effectiveTerminalAt
            }()
            let completionAcknowledged: Bool = {
                guard isReady, let ackAt = sharedData.systemAcknowledgedCompletionAt[activityKey] else { return false }
                guard let effectiveTerminalAt else { return true }
                return ackAt >= effectiveTerminalAt
            }()
            let detail = [item.attention, item.summary]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? item.stageLabel
            sessions.append(
                HCActivitySession(
                    key: activityKey,
                    runID: loginGeneration.uuidString + ":wi:" + item.id,
                    workspace: wsName,
                    session: item.title,
                    tool: item.stageLabel,
                    needsAnswer: needsAnswer,
                    running: item.isOpen && !failed && !isReady,
                    failed: failed,
                    url: HCSystemRoute.session(workspace: wsJid, id: targetSessionId).url,
                    startedAt: updatedAt,
                    detail: detail,
                    isApproval: isApproval,
                    isBackground: true,
                    failureAcknowledged: failureAcknowledged,
                    failedAt: failed ? effectiveTerminalAt : nil,
                    completedAt: (isReady && !completionAcknowledged) ? effectiveTerminalAt : nil
                )
            )
        }
        return sessions.sorted { $0.key < $1.key }
    }

    /// Aggregates all active, waiting, failed, and recently completed sessions + delegated work items
    /// into one compact `HCFleetState` snapshot for HappyClaw's unified Fleet Live Activity.
    public func fleetLiveActivityState(
        now: Date = Date(),
        fallbackStartDates: [String: Date] = [:]
    ) -> HCFleetState {
        let look = fleetAvatarLook
        guard case .connected = connectionState else {
            return HCFleetState(avatarLook: look)
        }

        let states = systemActivityStates
        var sources: [HCFleetSourceItem] = []
        sources.reserveCapacity(states.count)

        for entry in states {
            let progress: HCFleetProgress? = entry.progressTotal > 0
                ? HCFleetProgress(done: entry.progressDone, total: entry.progressTotal)
                : nil

            if entry.needsAnswer && entry.running {
                sources.append(HCFleetSourceItem(
                    id: entry.key,
                    kind: entry.isApproval ? .approval : .question,
                    title: entry.session,
                    place: entry.workspace,
                    detail: entry.detail.isEmpty ? entry.tool : entry.detail,
                    since: entry.startedAt ?? fallbackStartDates[entry.key] ?? now,
                    deepLink: entry.url,
                    isBackground: entry.isBackground,
                    progress: progress
                ))
            } else if entry.running {
                let effectiveStart = entry.startedAt ?? fallbackStartDates[entry.key] ?? now
                let detail = entry.detail.isEmpty
                    ? (entry.tool == "正在执行" ? "" : entry.tool)
                    : entry.detail
                sources.append(HCFleetSourceItem(
                    id: entry.key,
                    kind: .working,
                    title: entry.session,
                    place: entry.workspace,
                    detail: detail,
                    since: effectiveStart,
                    deepLink: entry.url,
                    isBackground: entry.isBackground,
                    progress: progress
                ))
            } else if entry.failed && !entry.failureAcknowledged {
                let failureWithinWindow = entry.failedAt.map {
                    now.timeIntervalSince($0) <= Self.fleetRecentFailureWindowSeconds
                } ?? true
                if failureWithinWindow {
                    sources.append(HCFleetSourceItem(
                        id: entry.key,
                        kind: .failed,
                        title: entry.session,
                        place: entry.workspace,
                        detail: entry.detail.isEmpty ? "运行失败，请查看" : entry.detail,
                        since: entry.failedAt ?? entry.startedAt ?? now,
                        deepLink: entry.url,
                        isBackground: entry.isBackground,
                        progress: nil
                    ))
                }
            } else if let completedAt = entry.completedAt,
                      now.timeIntervalSince(completedAt) <= Self.fleetRecentCompletionWindowSeconds {
                sources.append(HCFleetSourceItem(
                    id: entry.key,
                    kind: .done,
                    title: entry.session,
                    place: entry.workspace,
                    detail: "",
                    since: completedAt,
                    deepLink: entry.url,
                    isBackground: entry.isBackground,
                    progress: nil
                ))
            }
        }

        return HCFleetSnapshotBuilder.build(from: sources, avatarLook: look)
    }
}
