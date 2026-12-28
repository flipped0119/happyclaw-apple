import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport
#if canImport(UIKit) && canImport(WidgetKit)
import WidgetKit
#endif

@MainActor
enum SystemIntegrationCoordinator {
    static func systemSnapshot(for store: AppStore) -> HCSystemSnapshot {
        guard case .connected = store.connectionState else { return HCSystemSnapshot(updatedAt: .distantPast) }
        let runningSessions = store.workspaces.reduce(0) { total, ws in
            total + (store.sessionsByWorkspace[ws.jid] ?? []).filter {
                store.isSessionRunning(workspaceJid: ws.jid, sessionId: $0.id)
            }.count
        }
        let runningDelegations = store.sharedData.workItemsStore.itemsByWorkspace.values.joined().filter {
            $0.isDelegated && $0.isOpen && $0.stage != "failed" && $0.stage != "ready"
        }.count
        // The former activity rows tracked at most six delegated items.
        let running = runningSessions + min(runningDelegations, 6)
        let recent = store.workspaces.flatMap { ws in
            (store.sessionsByWorkspace[ws.jid] ?? []).map { session in
                (session.lastActiveAt ?? session.createdAt, HCSystemSnapshot.RecentSession(
                    workspace: ws.jid, workspaceName: ws.name, session: session.id, name: session.name))
            }
        }.sorted { $0.0 > $1.0 }.prefix(5).map(\.1)
        return HCSystemSnapshot(updatedAt: .distantPast, running: running, pending: store.pendingInboxCount, recent: recent)
    }

    /// Debounced publication is driven by model changes, not a foreground polling timer.
    static func publishSystemSnapshot(
        for store: AppStore,
        appLock: AppLockCoordinator = .shared,
        snapshotStoreProvider: () -> HCSystemSnapshotStore? = HCSystemSnapshotStore.configured,
        reloadWidgetTimelines: (@MainActor () -> Void)? = nil
    ) {
        guard store.persistsSessionState, let snapshotStore = snapshotStoreProvider() else { return }
        let snapshot = AppLockSecurityBridge.makePersistedSnapshot(base: systemSnapshot(for: store), appLock: appLock)
        do {
            try snapshotStore.write(snapshot)
            if let reloadWidgetTimelines {
                reloadWidgetTimelines()
            } else {
                defaultReloadWidgetTimelines()
            }
        } catch { store.showToast("小组件更新失败：\(error.localizedDescription)") }
    }

    static func publishEmptySystemSnapshot(
        for store: AppStore,
        snapshotStoreProvider: () -> HCSystemSnapshotStore? = HCSystemSnapshotStore.configured,
        reloadWidgetTimelines: (@MainActor () -> Void)? = nil
    ) {
        guard let snapshotStore = snapshotStoreProvider() else { return }
        do {
            try snapshotStore.write(HCSystemSnapshot())
            if let reloadWidgetTimelines {
                reloadWidgetTimelines()
            } else {
                defaultReloadWidgetTimelines()
            }
        } catch { store.showToast("小组件清理失败：\(error.localizedDescription)") }
    }

    private static func defaultReloadWidgetTimelines() {
        #if canImport(UIKit) && canImport(WidgetKit)
        WidgetCenter.shared.reloadTimelines(ofKind: "HappyClawStatus")
        #endif
    }

    static func mirrorExtensionCredentials(
        for store: AppStore,
        appLock: AppLockCoordinator = .shared,
        credentials: ServerCredentials? = nil
    ) {
        AppLockSecurityBridge.mirrorExtensionCredentials(store: store, appLock: appLock, credentials: credentials)
    }

    /// A shortcut is an explicit send action; external deep links only prepare a draft.
    @discardableResult
    static func performSystemRoute(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        loadSessionContent: Bool = true,
        on store: AppStore
    ) async -> Bool {
        let appLock = appLock ?? .shared
        guard !appLock.effectiveIsLocked else {
            if !send {
                store.pendingSystemRoute = route
                schedulePendingAppLockDrain(for: store, on: appLock)
            }
            return false
        }
        guard case .connected = store.connectionState else {
            store.pendingSystemRoute = route
            store.showToast("请先登录，再继续快捷操作")
            return false
        }
        let scope = store.taskScope
        switch route {
        case .pending:
            // 与对话页的收件箱按钮一致：iOS / iPadOS 在对话页内打开，macOS 走平台侧栏。
            store.openInbox()
            return true
        case .workItem:
            store.openPlatformDestination(.workItems)
            return true
        case let .tab(target):
            switch target {
            case .chat: store.selectedTab = .chat
            case .agents: store.selectedTab = .agents
            case .automations: store.selectedTab = .automations
            case .platform: store.selectedTab = .platform
            case .inbox: store.openInbox()
            case .settings: store.openPlatformDestination(.appearance)
            }
            return true
        case let .newTask(_, prompt, _), let .ask(prompt, _, _):
            if prompt.count > 32_000 || (send && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                store.showToast("提示词不能为空且不能超过 32000 字符"); return false
            }
        case .session, .files, .voiceAsk:
            break
        }

        if store.workspaces.isEmpty { await store.refreshWorkspaces() }
        guard scope.isActive, !appLock.isLocked else { return false }

        let targetWorkspaceQuery: String?
        switch route {
        case let .newTask(value, _, _), let .session(value, _):
            targetWorkspaceQuery = value
        case let .ask(_, optionalWs, _), let .files(optionalWs, _), let .voiceAsk(optionalWs):
            targetWorkspaceQuery = optionalWs
        case .pending, .tab, .workItem:
            return true
        }

        let ws: WorkspaceGroup
        if let query = targetWorkspaceQuery, !query.isEmpty {
            // Exact IDs are preferred; ambiguous workspace names must never route to the wrong server task.
            let exactIDs = store.workspaces.filter { $0.jid == query }
            let matches = exactIDs.isEmpty ? store.workspaces.filter { $0.name == query } : exactIDs
            guard matches.count == 1, let matched = matches.first else {
                store.showToast("找不到唯一工作区「\(query)」，请检查当前服务器与工作区名称")
                return false
            }
            ws = matched
        } else if let fallback = store.selectedWorkspace ?? store.workspaces.first(where: { $0.isMyHome == true || $0.isHome == true }) ?? store.workspaces.first {
            ws = fallback
        } else {
            store.showToast("当前没有可用的工作区")
            return false
        }

        switch route {
        case let .session(_, id):
            if loadSessionContent {
                await store.refreshSessions(workspaceJid: ws.jid)
                guard scope.isActive, !appLock.isLocked else { return false }
                await store.ensureSessionLoaded(workspaceJid: ws.jid, sessionId: id)
                guard scope.isActive, !appLock.isLocked else { return false }
                guard store.sessionsByWorkspace[ws.jid]?.contains(where: { $0.id == id }) == true else {
                    store.showToast("会话不存在或已删除"); return false
                }
                await store.selectSession(workspaceJid: ws.jid, sessionId: id, switchToChat: true)
            } else {
                store.selectedWorkspaceJid = ws.jid
                store.selectedSessionId = id
                store.expandedWorkspaces.insert(ws.jid)
                store.openChatDetail()
            }
        case let .files(_, subpath):
            store.selectedWorkspaceJid = ws.jid
            store.selectedTab = .chat
            if !subpath.isEmpty {
                store.pendingFilesBrowserSubpath = subpath
            }
            store.showWorkspaceFilesSheet = true
            return true
        case .voiceAsk:
            await store.refreshSessions(workspaceJid: ws.jid)
            guard scope.isActive, !appLock.isLocked else { return false }
            let list = store.sessionsByWorkspace[ws.jid] ?? []
            if let session = (store.selectedWorkspaceJid == ws.jid ? list.first { $0.id == store.selectedSessionId } : nil) ?? list.first {
                await store.selectSession(workspaceJid: ws.jid, sessionId: session.id, switchToChat: true)
            } else {
                store.selectedWorkspaceJid = ws.jid
                store.selectedSessionId = nil
                store.openChatDetail()
            }
            return scope.isActive && !appLock.isLocked
        case let .newTask(_, prompt, newSession), let .ask(prompt, _, newSession):
            if !store.composerText.isEmpty || !store.composerAttachments.isEmpty {
                store.showToast("请先发送或清空当前草稿，再发起快捷任务"); return false
            }
            let session: SessionInfo?
            if newSession && !send {
                store.selectedWorkspaceJid = ws.jid
                store.selectedSessionId = nil
                store.composerText = prompt
                store.newSessionWorkspaceJid = ws.jid
                store.showToast("请确认创建新会话；提示词已填入草稿")
                return true
            }
            if newSession { session = await store.createSession(in: ws.jid) }
            else {
                await store.refreshSessions(workspaceJid: ws.jid)
                guard scope.isActive, !appLock.isLocked else { return false }
                let list = store.sessionsByWorkspace[ws.jid] ?? []
                session = (store.selectedWorkspaceJid == ws.jid ? list.first { $0.id == store.selectedSessionId } : nil) ?? list.first
            }
            guard scope.isActive, !appLock.isLocked, let session else {
                if scope.isActive, !appLock.isLocked { store.showToast("无法打开会话，请先创建会话") }
                return false
            }
            await store.selectSession(workspaceJid: ws.jid, sessionId: session.id, switchToChat: true)
            guard scope.isActive, !appLock.isLocked else { return false }
            // Keep an existing per-session draft intact.
            guard store.composerText.isEmpty, store.composerAttachments.isEmpty else {
                store.showToast("目标会话已有草稿，请处理后重试"); return false
            }
            store.composerText = prompt
            if send { return await store.sendCurrentDraft() }
        case .pending, .tab, .workItem:
            break
        }
        return scope.isActive && !appLock.isLocked
    }

    static func consumePendingSystemRoute(for store: AppStore, appLock: AppLockCoordinator? = nil) async {
        let appLock = appLock ?? .shared
        if let appEnvironment = store.appEnvironment {
            guard !appLock.isLocked else {
                if appEnvironment.sceneRegistry.pendingRoute != nil {
                    schedulePendingAppLockDrain(for: store, on: appLock)
                }
                return
            }
            store.pendingSystemRoute = nil
            await appEnvironment.consumePendingRouteIfReady(for: store.accountSession, appLock: appLock)
            return
        }
        guard !appLock.isLocked else {
            if store.pendingSystemRoute != nil {
                schedulePendingAppLockDrain(for: store, on: appLock)
            }
            return
        }
        guard let route = store.pendingSystemRoute, case .connected = store.connectionState else { return }
        store.pendingSystemRoute = nil
        await performSystemRoute(route, appLock: appLock, on: store)
    }

    /// Pending pairing link received while App Lock was active; presented only after unlock.
    static func pendingLockedPairingLink(for store: AppStore) -> HCPairingLink? {
        LockDeferredStorage.pendingPairingLink(for: store)
    }

    /// Drains any pairing link or deep-link system route that arrived while App Lock was active.
    static func consumePendingAppLockActions(for store: AppStore, appLock: AppLockCoordinator? = nil) async {
        let appLock = appLock ?? .shared
        guard !appLock.isLocked else {
            if pendingLockedPairingLink(for: store) != nil || store.pendingSystemRoute != nil {
                schedulePendingAppLockDrain(for: store, on: appLock)
            }
            return
        }
        if let link = LockDeferredStorage.takePendingPairingLink(for: store) {
            store.presentPairingLink(link, appLock: appLock)
        }
        await consumePendingSystemRoute(for: store, appLock: appLock)
    }

    static func storePendingLockedPairingLink(_ link: HCPairingLink, for store: AppStore, appLock: AppLockCoordinator) {
        LockDeferredStorage.setPendingPairingLink(link, for: store)
        schedulePendingAppLockDrain(for: store, on: appLock)
    }

    static func clearPendingLockedPairingLink(for store: AppStore) {
        LockDeferredStorage.setPendingPairingLink(nil, for: store)
    }

    static func schedulePendingAppLockDrain(for store: AppStore, on appLock: AppLockCoordinator) {
        LockDeferredStorage.scheduleUnlockDrain(for: store, on: appLock)
    }

    static func hasLockDeferredEntry(for storeID: ObjectIdentifier) -> Bool {
        LockDeferredStorage.hasEntry(for: storeID)
    }

    static func pruneLockDeferredEntries() {
        LockDeferredStorage.prune()
    }

    @MainActor
    private enum LockDeferredStorage {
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

        static func hasEntry(for storeID: ObjectIdentifier) -> Bool {
            entries[storeID] != nil
        }

        static func prune() {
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
                    await SystemIntegrationCoordinator.consumePendingAppLockActions(for: store, appLock: appLock)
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
}
