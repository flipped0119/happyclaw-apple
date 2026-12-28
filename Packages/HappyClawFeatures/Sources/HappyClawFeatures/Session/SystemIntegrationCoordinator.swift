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
    static let statusWidgetKind = "HappyClawStatus"
    static let activityWidgetKind = "HappyClawActivity"
    static let freshnessRepublishInterval: TimeInterval = 600

    /// Per-store snapshot freshness, privacy generation, and write-generation metadata stored outside
    /// frozen `AppStore` (RFC-0002 §4.1).
    @MainActor
    private final class SnapshotMetadataEntry {
        weak var store: AppStore?
        var statusUpdatedAt: Date?
        var activityUpdatedAt: Date?
        var lastPersistedAt: Date?
        var writeGeneration: UInt64 = 0
        var lastStatusHash: Int?
        var lastActivityHash: Int?

        init(store: AppStore) {
            self.store = store
        }
    }

    private static var snapshotMetadataByStore: [ObjectIdentifier: SnapshotMetadataEntry] = [:]

    private static func metadata(for store: AppStore, create: Bool = true) -> SnapshotMetadataEntry? {
        let deadKeys = snapshotMetadataByStore.compactMap { $0.value.store == nil ? $0.key : nil }
        for key in deadKeys {
            snapshotMetadataByStore.removeValue(forKey: key)
        }
        let key = ObjectIdentifier(store)
        if let existing = snapshotMetadataByStore[key] {
            return existing
        }
        guard create else { return nil }
        let created = SnapshotMetadataEntry(store: store)
        snapshotMetadataByStore[key] = created
        return created
    }

    static func currentFreshnessTimestamps(for store: AppStore) -> (statusUpdatedAt: Date?, activityUpdatedAt: Date?, persistedAt: Date?) {
        let entry = metadata(for: store, create: false)
        return (entry?.statusUpdatedAt, entry?.activityUpdatedAt, entry?.lastPersistedAt)
    }

    static func resetSnapshotMetadata(for store: AppStore) {
        snapshotMetadataByStore.removeValue(forKey: ObjectIdentifier(store))
    }

    static func noteStatusFreshness(for store: AppStore, at date: Date) {
        metadata(for: store)?.statusUpdatedAt = date
    }

    static func noteActivityFreshness(for store: AppStore, at date: Date) {
        metadata(for: store)?.activityUpdatedAt = date
    }

    /// Advances domain-specific freshness timestamps ONLY for domains that achieved a real fresh
    /// server fetch, and triggers a snapshot republish whenever the last disk write is >= 10 minutes
    /// old (or on first fresh sync) so widget `staleAt` resets accurately (RFC-0002 §4.1).
    static func refreshSnapshotFreshness(
        for store: AppStore,
        statusFresh: Bool,
        activityFresh: Bool,
        at now: Date,
        appLock: AppLockCoordinator = .shared,
        snapshotStoreProvider: () -> HCSystemSnapshotStore? = HCSystemSnapshotStore.configured,
        reloadWidgetKinds: (@MainActor (Set<String>) -> Void)? = nil
    ) {
        guard statusFresh || activityFresh else { return }
        guard let entry = metadata(for: store) else { return }
        if statusFresh { entry.statusUpdatedAt = now }
        if activityFresh { entry.activityUpdatedAt = now }
        let shouldRepublish: Bool = {
            guard let lastPersisted = entry.lastPersistedAt else { return true }
            let elapsed = now.timeIntervalSinceReferenceDate - lastPersisted.timeIntervalSinceReferenceDate
            return elapsed < 0 || elapsed >= freshnessRepublishInterval
        }()
        guard shouldRepublish else { return }
        publishSystemSnapshot(
            for: store,
            appLock: appLock,
            snapshotStoreProvider: snapshotStoreProvider,
            reloadWidgetTimelines: nil,
            reloadWidgetKinds: reloadWidgetKinds
        )
    }

    /// Pure, timestamp-free semantic snapshot content used as the stable `.task(id:)` debounce key
    /// in `HappyClawRootView` (RFC-0002 §4.1).
    static func systemSnapshotContent(
        for store: AppStore,
        appLock: AppLockCoordinator = .shared
    ) -> HCSystemSnapshotContent {
        let policyCoordinator = store.accountSession?.devicePolicyCoordinator as? APNsDevicePolicyCoordinator
        let identity = policyCoordinator?.currentBindingIdentity
        let resolvedAccountHash: String? = {
            if let boundHash = identity?.accountHash, !boundHash.isEmpty {
                return boundHash
            }
            let rawServer = store.accountSession?.serverURL.isEmpty == false
                ? (store.accountSession?.serverURL ?? store.serverURLString)
                : store.serverURLString
            let normalized = ServerURLPolicy.normalize(rawServer)
            guard !normalized.isEmpty,
                  let userId = store.currentUser?.id.trimmingCharacters(in: .whitespacesAndNewlines),
                  !userId.isEmpty else {
                return nil
            }
            return APNsIdentityHashing.accountHash(normalizedServerURL: normalized, userId: userId)
        }()
        let resolvedBindingTag = identity?.bindingTag
        let privacyGeneration = policyCoordinator?.localPrivacyGeneration ?? 0

        let connectionStatus: HCSystemSnapshotContent.ConnectionStatus = {
            switch store.connectionState {
            case .connected: return .connected
            case .authenticating: return .connecting
            case .signedOut: return .signedOut
            }
        }()

        guard case .connected = store.connectionState else {
            return HCSystemSnapshotContent(
                accountHash: resolvedAccountHash,
                bindingTag: resolvedBindingTag,
                privacyGeneration: privacyGeneration,
                connectionStatus: connectionStatus,
                redactionState: (appLock.isLocked || appLock.isEnabled) ? .locked : .none
            )
        }

        let redactionState: HCSystemSnapshotContent.RedactionState = {
            if appLock.isLocked || appLock.isEnabled {
                return .locked
            }
            if let policyCoordinator, !policyCoordinator.canPublishPlaintext() {
                return .privacyPolicy
            }
            return .none
        }()

        let runningSessions = store.workspaces.reduce(0) { total, ws in
            total + (store.sessionsByWorkspace[ws.jid] ?? []).filter {
                store.isSessionRunning(workspaceJid: ws.jid, sessionId: $0.id)
            }.count
        }
        let openDelegations = store.sharedData.workItemsStore.itemsByWorkspace.values.joined().filter {
            $0.isDelegated && $0.isOpen && $0.stage != "failed" && $0.stage != "ready"
        }
        let running = runningSessions + min(openDelegations.count, 6)
        let pendingItemsList = store.inboxItems.filter { $0.kind != .running }
        let pending = pendingItemsList.count

        let shouldStrip = redactionState != .none
        let recent: [HCSystemSnapshot.RecentSession]
        let workspaceSummaries: [HCSystemSnapshotContent.WorkspaceSummary]
        let pendingSummaries: [HCSystemSnapshotContent.PendingItemSummary]
        let activeTaskSummaries: [HCSystemSnapshotContent.ActiveTaskSummary]

        if shouldStrip {
            recent = []
            workspaceSummaries = []
            pendingSummaries = []
            activeTaskSummaries = []
        } else {
            recent = store.workspaces.flatMap { ws in
                (store.sessionsByWorkspace[ws.jid] ?? []).map { session in
                    (session.lastActiveAt ?? session.createdAt, HCSystemSnapshot.RecentSession(
                        workspace: ws.jid, workspaceName: ws.name, session: session.id, name: session.name))
                }
            }.sorted { $0.0 > $1.0 }.prefix(HCSystemSnapshotContent.maxRecentCount).map(\.1)

            let workspaceNameByJid = Dictionary(
                store.workspaces.map { ($0.jid, $0.name) },
                uniquingKeysWith: { _, latest in latest }
            )
            let entityKeyByJid: [String: String] = {
                guard let acc = resolvedAccountHash, !acc.isEmpty,
                      let bind = resolvedBindingTag, !bind.isEmpty else {
                    return [:]
                }
                return Dictionary(
                    store.workspaces.map {
                        ($0.jid, HCSystemSnapshotContent.WorkspaceSummary.makeEntityKey(
                            accountHash: acc,
                            bindingTag: bind,
                            workspaceJid: $0.jid
                        ))
                    },
                    uniquingKeysWith: { _, latest in latest }
                )
            }()

            let workItemWorkspaceById = Dictionary(
                store.sharedData.workItemsStore.items.compactMap { item -> (String, String)? in
                    guard let jid = item.workspaceJid, !jid.isEmpty else { return nil }
                    return (item.id, jid)
                },
                uniquingKeysWith: { _, latest in latest }
            )

            workspaceSummaries = store.workspaces.prefix(HCSystemSnapshotContent.maxWorkspaceCount).map { ws in
                let wsRunning = (store.sessionsByWorkspace[ws.jid] ?? []).filter {
                    store.isSessionRunning(workspaceJid: ws.jid, sessionId: $0.id)
                }.count
                let wsPending = pendingItemsList.filter { item in
                    switch item.target {
                    case let .session(key): return SessionAddress.split(key).workspaceJid == ws.jid
                    case let .workItem(workItemId): return workItemWorkspaceById[workItemId] == ws.jid
                    case .automation: return item.subtitle.contains(ws.name)
                    }
                }.count
                let key = entityKeyByJid[ws.jid] ?? HCSystemSnapshotContent.WorkspaceSummary.makeEntityKey(
                    accountHash: resolvedAccountHash ?? "00000000", bindingTag: resolvedBindingTag ?? "00000000", workspaceJid: ws.jid
                )
                return HCSystemSnapshotContent.WorkspaceSummary(
                    entityKey: key, jid: ws.jid, name: ws.name, runningCount: wsRunning, pendingCount: wsPending
                )
            }

            pendingSummaries = pendingItemsList.prefix(HCSystemSnapshotContent.maxPendingItemCount).map { item in
                let kindLabel: String = switch item.kind {
                case .question: "question"
                case .approval: "approval"
                case .failure: "failed"
                case .running: "working"
                }
                let wsJid: String?
                let deepLink: String
                switch item.target {
                case let .workItem(workItemId):
                    wsJid = workItemWorkspaceById[workItemId]
                    deepLink = HCSystemRoute.workItem(id: workItemId).url.absoluteString
                case let .session(key):
                    let (jid, sid) = SessionAddress.split(key)
                    wsJid = jid
                    if let sid, !sid.isEmpty {
                        deepLink = HCSystemRoute.session(workspace: jid, id: sid).url.absoluteString
                    } else {
                        deepLink = HCSystemSnapshot.fallbackDeepLink
                    }
                case .automation:
                    wsJid = nil
                    deepLink = HCSystemSnapshot.fallbackDeepLink
                }
                return HCSystemSnapshotContent.PendingItemSummary(
                    id: item.id, kind: kindLabel, title: item.title,
                    workspaceName: wsJid.flatMap { workspaceNameByJid[$0] } ?? item.subtitle,
                    workspaceEntityKey: wsJid.flatMap { entityKeyByJid[$0] }, deepLink: deepLink
                )
            }

            var tasks: [HCSystemSnapshotContent.ActiveTaskSummary] = []
            for ws in store.workspaces {
                for session in store.sessionsByWorkspace[ws.jid] ?? []
                where store.isSessionRunning(workspaceJid: ws.jid, sessionId: session.id) {
                    let key = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: session.id)
                    let activeWorkflow = store.reducerBySessionKey[key]?.workflowRuns.last
                    tasks.append(HCSystemSnapshotContent.ActiveTaskSummary(
                        id: "sess:\(key)", kind: "working", title: session.name, subtitle: activeWorkflow?.summary,
                        workspaceName: ws.name, workspaceEntityKey: entityKeyByJid[ws.jid],
                        workflowPhase: activeWorkflow?.phases.last?.title ?? activeWorkflow?.status,
                        deepLink: HCSystemRoute.session(workspace: ws.jid, id: session.id).url.absoluteString, isBackground: false
                    ))
                }
            }
            for item in openDelegations {
                let wsJid = item.workspaceJid ?? ""
                tasks.append(HCSystemSnapshotContent.ActiveTaskSummary(
                    id: "wi:\(item.id)", kind: item.stage == "blocked" ? "blocked" : "working",
                    title: item.title, subtitle: item.stage,
                    workspaceName: workspaceNameByJid[wsJid] ?? wsJid, workspaceEntityKey: entityKeyByJid[wsJid],
                    deepLink: HCSystemRoute.workItem(id: item.id).url.absoluteString, isBackground: true
                ))
            }
            activeTaskSummaries = Array(tasks.prefix(HCSystemSnapshotContent.maxActiveTaskCount))
        }

        return HCSystemSnapshotContent(
            accountHash: resolvedAccountHash,
            bindingTag: resolvedBindingTag,
            privacyGeneration: privacyGeneration,
            connectionStatus: connectionStatus,
            running: running,
            pending: pending,
            recent: recent,
            workspaces: workspaceSummaries,
            pendingItems: pendingSummaries,
            activeTasks: activeTaskSummaries,
            redactionState: redactionState
        )
    }

    static func systemSnapshot(for store: AppStore) -> HCSystemSnapshot {
        guard case .connected = store.connectionState else { return HCSystemSnapshot(updatedAt: .distantPast) }
        let content = systemSnapshotContent(for: store)
        let entry = metadata(for: store, create: false)
        return HCSystemSnapshot(
            updatedAt: .distantPast,
            statusUpdatedAt: entry?.statusUpdatedAt,
            activityUpdatedAt: entry?.activityUpdatedAt,
            persistedAt: entry?.lastPersistedAt,
            content: content
        )
    }

    /// Debounced publication is driven by model changes, not a foreground polling timer.
    /// Enforces `writeGeneration` guards, `privacy-gate.json` synchronization with ENOSPC unlink
    /// fallback, and per-`kind` targeted timeline reloads (`HappyClawStatus` / `HappyClawActivity`).
    @discardableResult
    static func publishSystemSnapshot(
        for store: AppStore,
        appLock: AppLockCoordinator = .shared,
        snapshotStoreProvider: () -> HCSystemSnapshotStore? = HCSystemSnapshotStore.configured,
        reloadWidgetTimelines: (@MainActor () -> Void)? = nil,
        reloadWidgetKinds: (@MainActor (Set<String>) -> Void)? = nil
    ) -> Bool {
        guard store.persistsSessionState, let snapshotStore = snapshotStoreProvider() else { return false }
        guard let entry = metadata(for: store) else { return false }
        entry.writeGeneration &+= 1
        let expectedWriteGen = entry.writeGeneration

        let policyCoordinator = store.accountSession?.devicePolicyCoordinator as? APNsDevicePolicyCoordinator
        let content = systemSnapshotContent(for: store, appLock: appLock)
        let base = HCSystemSnapshot(
            updatedAt: .distantPast,
            statusUpdatedAt: entry.statusUpdatedAt,
            activityUpdatedAt: entry.activityUpdatedAt,
            persistedAt: entry.lastPersistedAt,
            content: content
        )
        let forcePolicyRedaction = policyCoordinator.map { !$0.canPublishPlaintext() } ?? false
        let nowDate = store.now()
        let snapshot = AppLockSecurityBridge.makePersistedSnapshot(
            base: base,
            appLock: appLock,
            now: nowDate,
            privacyGeneration: policyCoordinator?.localPrivacyGeneration ?? content.privacyGeneration,
            forcePrivacyPolicyRedaction: forcePolicyRedaction
        )

        guard entry.writeGeneration == expectedWriteGen else { return false }
        do {
            try snapshotStore.write(snapshot)
            entry.lastPersistedAt = nowDate

            let changedKinds = computeChangedWidgetKinds(snapshot: snapshot, entry: entry)
            if let reloadWidgetKinds {
                if !changedKinds.isEmpty {
                    reloadWidgetKinds(changedKinds)
                }
            } else if let reloadWidgetTimelines {
                reloadWidgetTimelines()
            } else if !changedKinds.isEmpty {
                defaultReloadWidgetTimelines(kinds: changedKinds)
            }
            return true
        } catch {
            // Fail closed on write error when tightening privacy (RFC-0002 §2.5 / §4.1).
            if snapshot.redactWhenLocked || snapshot.redactionState != .none {
                let gateCache = policyCoordinator?.privacyGateCache ?? HCFleetLocalPrivacyGateCache(directory: snapshotStore.directory)
                gateCache.unlinkAllSensitiveFiles(in: snapshotStore.directory)
            }
            store.showToast("小组件更新失败：\(error.localizedDescription)")
            return false
        }
    }

    static func publishEmptySystemSnapshot(
        for store: AppStore,
        snapshotStoreProvider: () -> HCSystemSnapshotStore? = HCSystemSnapshotStore.configured,
        reloadWidgetTimelines: (@MainActor () -> Void)? = nil,
        reloadWidgetKinds: (@MainActor (Set<String>) -> Void)? = nil
    ) {
        guard let snapshotStore = snapshotStoreProvider() else { return }
        if let entry = metadata(for: store) {
            entry.writeGeneration &+= 1
            entry.statusUpdatedAt = nil
            entry.activityUpdatedAt = nil
            entry.lastPersistedAt = nil
            entry.lastStatusHash = nil
            entry.lastActivityHash = nil
        }
        let gateCache = (store.accountSession?.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)?.privacyGateCache
            ?? HCFleetLocalPrivacyGateCache(directory: snapshotStore.directory)
        gateCache.unlinkAllSensitiveFiles(in: snapshotStore.directory)
        do {
            try snapshotStore.write(HCSystemSnapshot())
            if let reloadWidgetKinds {
                reloadWidgetKinds([statusWidgetKind, activityWidgetKind])
            } else if let reloadWidgetTimelines {
                reloadWidgetTimelines()
            } else {
                defaultReloadWidgetTimelines(kinds: [statusWidgetKind, activityWidgetKind])
            }
        } catch { store.showToast("小组件清理失败：\(error.localizedDescription)") }
    }

    private static func computeChangedWidgetKinds(
        snapshot: HCSystemSnapshot,
        entry: SnapshotMetadataEntry
    ) -> Set<String> {
        let statusStaleBucket = snapshot.statusUpdatedAt.map { Int($0.timeIntervalSince1970 / 600) } ?? -1
        var statusHasher = Hasher()
        statusHasher.combine(snapshot.accountHash)
        statusHasher.combine(snapshot.bindingTag)
        statusHasher.combine(snapshot.privacyGeneration)
        statusHasher.combine(snapshot.connectionStatus)
        statusHasher.combine(snapshot.redactionState)
        statusHasher.combine(snapshot.redactWhenLocked)
        statusHasher.combine(snapshot.running)
        statusHasher.combine(snapshot.pending)
        statusHasher.combine(snapshot.recent)
        statusHasher.combine(snapshot.workspaces)
        statusHasher.combine(snapshot.pendingItems)
        statusHasher.combine(statusStaleBucket)
        let statusHash = statusHasher.finalize()

        let activityStaleBucket = snapshot.activityUpdatedAt.map { Int($0.timeIntervalSince1970 / 600) } ?? -1
        var activityHasher = Hasher()
        activityHasher.combine(snapshot.accountHash)
        activityHasher.combine(snapshot.bindingTag)
        activityHasher.combine(snapshot.privacyGeneration)
        activityHasher.combine(snapshot.connectionStatus)
        activityHasher.combine(snapshot.redactionState)
        activityHasher.combine(snapshot.redactWhenLocked)
        activityHasher.combine(snapshot.running)
        activityHasher.combine(snapshot.activeTasks)
        activityHasher.combine(activityStaleBucket)
        let activityHash = activityHasher.finalize()

        var changed: Set<String> = []
        if entry.lastStatusHash != statusHash {
            entry.lastStatusHash = statusHash
            changed.insert(statusWidgetKind)
        }
        if entry.lastActivityHash != activityHash {
            entry.lastActivityHash = activityHash
            changed.insert(activityWidgetKind)
        }
        return changed
    }

    static func reloadAllWidgetTimelines() {
        defaultReloadWidgetTimelines(kinds: [statusWidgetKind, activityWidgetKind])
    }

    private static func defaultReloadWidgetTimelines(kinds: Set<String>) {
        #if canImport(UIKit) && canImport(WidgetKit)
        for kind in kinds {
            WidgetCenter.shared.reloadTimelines(ofKind: kind)
        }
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
