import HappyClawFeatureSupport
#if DEBUG
import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import SwiftUI
import Testing

private final class ConversationListCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

private final class ConversationListLockStateStore: AppLockStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: HCAppLockState?

    init(_ state: HCAppLockState?) { self.state = state }
    func load() -> HCAppLockState? { lock.withLock { state } }
    func save(_ state: HCAppLockState) throws { lock.withLock { self.state = state } }
    func clear() { lock.withLock { state = nil } }
}

/// State behind the conversation list's scope menu and pinned section, previously only checked
/// through XCUITest (`HappyClawSessionPagingUITests`).
@Suite("Conversation list scope and pinned section", .serialized)
@MainActor
struct ConversationListScopeStateTests {
    private static let home = "web:home"
    private static let other = "web:other"
    private static let fixedNow = Date(timeIntervalSince1970: 1_796_774_400) // 2026-12-09 00:00:00Z
    private static var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func makeStore() throws -> (AppStore, UserDefaults, String) {
        let suite = "io.happyclaw.conversation-list-scope.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let store = AppStore(
            keychain: ConversationListCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.workspaces = [
            WorkspaceGroup(jid: Self.home, name: "HappyClaw Home", folder: "home", isHome: true),
            WorkspaceGroup(jid: Self.other, name: "Other", folder: "other", isHome: false),
        ]
        let iso = ISO8601DateFormatter()
        func session(_ id: String, hoursAgo: Double, pinned: Bool = false) -> SessionInfo {
            let ts = iso.string(from: Self.fixedNow.addingTimeInterval(-hoursAgo * 3600))
            return SessionInfo(
                id: id,
                name: id,
                createdAt: ts,
                lastActiveAt: ts,
                pinnedAt: pinned ? iso.string(from: Self.fixedNow.addingTimeInterval(-86_400 * 30)) : nil
            )
        }
        store.sessionsByWorkspace = [
            // The pinned one is the least recently active: it leads only through the pinned section.
            Self.home: [session("home-recent", hoursAgo: 1), session("home-pinned", hoursAgo: 24 * 20, pinned: true)],
            Self.other: [session("other-recent", hoursAgo: 2), session("other-pinned", hoursAgo: 24 * 40, pinned: true)],
        ]
        return (store, defaults, suite)
    }

    private func sectionBuckets(_ model: SessionFeedModel) -> [SessionFeedGrouping.Bucket] {
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        return model.renderedSections.map(\.bucket)
    }

    private func sessionIds(in bucket: SessionFeedGrouping.Bucket, _ model: SessionFeedModel) -> [String] {
        (model.renderedSections.first { $0.bucket == bucket }?.entries ?? []).compactMap { entry in
            if case .row(let row) = entry { return row.sessionId }
            return nil
        }
    }

    /// Replaces the "全部 leads with the pinned section" step of
    /// `HappyClawSessionPagingUITests.testSingleLineTopBarAndExhaustedAutoScroll`.
    @Test("The iOS card feed (promotePinned) leads 全部 with every workspace's pinned conversations")
    func allScopeCardFeedLeadsWithPinned() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionFeedModel(store: store, promotePinned: true, userDefaults: defaults)
        model.start()

        #expect(model.scope == .all)
        #expect(model.scopeTitle == "对话")
        #expect(model.showsPinnedSection)
        let buckets = sectionBuckets(model)
        #expect(buckets.first == .pinned)
        #expect(SessionFeedGrouping.Bucket.pinned.rawValue == 0) // `chat-list-section-0`
        #expect(Set(sessionIds(in: .pinned, model)) == ["home-pinned", "other-pinned"])

        // Without promotion (Mac / iPad sidebar) pins fall into their time sections.
        let plain = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        plain.start()
        #expect(!sectionBuckets(plain).contains(.pinned))
    }

    /// Replaces `HappyClawSessionPagingUITests.testWorkspaceScopeMenuShowsWorkspacePinnedSection`.
    @Test("Picking a workspace in the scope menu leads with its pinned section; 全部 switches back")
    func workspaceScopeLeadsWithPinnedAndSwitchesBack() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model.start()
        #expect(!sectionBuckets(model).contains(.pinned))

        model.setScope(.workspace(Self.home))
        #expect(model.scope == .workspace(Self.home))
        #expect(model.scopeTitle == "HappyClaw Home")
        #expect(model.activeTargetWorkspace?.jid == Self.home)
        #expect(sectionBuckets(model).first == .pinned)
        #expect(sessionIds(in: .pinned, model) == ["home-pinned"])
        // Only this workspace's rows are listed.
        let allIds = model.renderedSections.flatMap { sessionIds(in: $0.bucket, model) }
        #expect(Set(allIds) == ["home-pinned", "home-recent"])

        model.setScope(.all)
        #expect(model.scope == .all)
        #expect(model.scopeTitle == "对话")
        #expect(!sectionBuckets(model).contains(.pinned))
        let allScopeIds = model.renderedSections.flatMap { sessionIds(in: $0.bucket, model) }
        #expect(Set(allScopeIds) == ["home-pinned", "home-recent", "other-pinned", "other-recent"])
    }

    @Test("FLP-505: Single-workspace scope stays in-session only (relaunch defaults back to 全部) and reconciles when deleted")
    func scopeIsPersistedAndReconciled() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = SessionFeedModel(store: store, userDefaults: defaults)
        first.start()
        first.setScope(.workspace(Self.other))
        #expect(first.scope == .workspace(Self.other))
        #expect(first.isWorkspaceFiltered)
        #expect(first.activeWorkspaceFilterName == "Other")

        // Relaunching never locks users into a single workspace from a prior session.
        let relaunched = SessionFeedModel(store: store, userDefaults: defaults)
        relaunched.start()
        #expect(relaunched.scope == .all)
        #expect(relaunched.scopeTitle == "对话")
        #expect(!relaunched.isWorkspaceFiltered)

        // While actively filtered to a workspace in-session, deleting that workspace falls back to `.all`.
        relaunched.setScope(.workspace(Self.other))
        store.workspaces.removeAll { $0.jid == Self.other }
        relaunched.reconcileScopeWithWorkspaces()
        #expect(relaunched.scope == .all)
    }
}

/// State behind the App Lock screen, previously only checked through XCUITest
/// (`HappyClawAppLockUITests.testRejectedAuthenticationKeepsChatHidden`).
@Suite("App Lock rejected authentication")
@MainActor
struct AppLockRejectedAuthenticationStateTests {
    private func makeCoordinator(
        outcomes: [AppLockCoordinator.AuthOutcome]
    ) throws -> (AppLockCoordinator, UserDefaults, String) {
        let suite = "io.happyclaw.app-lock-reject.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let store = ConversationListLockStateStore(HCAppLockState(enabled: true, delaySeconds: 0, lastActiveAt: nil))
        let queue = OutcomeQueue(outcomes)
        let coordinator = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: store,
            authenticator: { _ in await queue.next() }
        )
        return (coordinator, defaults, suite)
    }

    @Test("A rejected authentication keeps the app locked, says so, and a later success unlocks")
    func rejectedThenRetry() async throws {
        let (lock, defaults, suite) = try makeCoordinator(outcomes: [.failed, .failed, .succeeded])
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(lock.isEnabled)
        #expect(lock.isLocked) // launch with App Lock on starts on the lock screen

        var unlocks = 0
        let token = lock.addUnlockObserver { unlocks += 1 }
        defer { lock.removeUnlockObserver(token) }

        await lock.unlock()
        #expect(lock.isLocked)
        #expect(lock.isEnabled)
        #expect(!lock.isUnlocking)
        #expect(lock.lastError == "验证未通过，请重试")
        #expect(lock.effectiveIsLocked)

        await lock.unlock()
        #expect(lock.isLocked)
        #expect(lock.lastError == "验证未通过，请重试")
        #expect(unlocks == 0)

        await lock.unlock()
        #expect(!lock.isLocked)
        #expect(lock.lastError == nil)
        #expect(unlocks == 1)
    }
}

private actor OutcomeQueue {
    private var outcomes: [AppLockCoordinator.AuthOutcome]
    init(_ outcomes: [AppLockCoordinator.AuthOutcome]) { self.outcomes = outcomes }
    func next() -> AppLockCoordinator.AuthOutcome {
        outcomes.isEmpty ? .failed : outcomes.removeFirst()
    }
}

/// Directory mode expand/collapse state and strict workspace-vs-session swipe/context action isolation,
/// migrated from `HappyClawSmokeUITests.testWorkspaceDirectoryModeLayoutAndIsolatedSwipeActions` steps 5–6 (#191).
@Suite("Workspace directory expand/collapse and isolated row actions", .serialized)
@MainActor
struct WorkspaceDirectoryStateAndActionIsolationTests {
    private static let homeJid = "web:default"
    private static let opsJid = "web:ops"
    private static let emptyJid = "web:empty"

    private func makeDirectoryStore() throws -> (AppStore, SceneSession, UserDefaults, String, URL) {
        let suite = "io.happyclaw.directory-state.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let env = AppEnvironment(
            keychain: ConversationListCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: .ephemeral),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession()
        let store = scene.store
        store.workspaces = [
            WorkspaceGroup(jid: Self.homeJid, name: "HappyClaw Home", folder: "main", isHome: true),
            WorkspaceGroup(
                jid: Self.opsJid,
                name: "Prod Ops",
                folder: "ops",
                workMode: "single",
                isHome: false,
                executionMode: "host"
            ),
            WorkspaceGroup(
                jid: Self.emptyJid,
                name: "Archive ReadOnly",
                folder: "archive",
                workMode: "multi",
                isHome: false,
                executionMode: "container",
                pinnedAt: "2026-12-01T00:00:00Z",
                readOnly: true
            ),
        ]
        store.sessionsByWorkspace = [
            Self.homeJid: [
                SessionInfo(
                    id: "main",
                    name: "移动端体验与 iOS 26 架构讨论",
                    status: "running",
                    createdAt: "2026-12-09T01:00:00Z",
                    lastActiveAt: "2026-12-09T01:05:00Z"
                ),
                SessionInfo(
                    id: "s-idle",
                    name: "日常记录",
                    status: "idle",
                    createdAt: "2026-12-08T01:00:00Z",
                    lastActiveAt: "2026-12-08T01:05:00Z",
                    pinnedAt: "2026-12-08T02:00:00Z"
                ),
            ],
            Self.opsJid: [
                SessionInfo(
                    id: "ops-1",
                    name: "线上排障与告警",
                    status: "idle",
                    createdAt: "2026-12-09T02:00:00Z",
                    lastActiveAt: "2026-12-09T02:10:00Z"
                ),
            ],
            Self.emptyJid: [],
        ]
        scene.expandedWorkspaces = [Self.homeJid]
        return (store, scene, defaults, suite, cacheDir)
    }

    private func buildRows(
        store: AppStore,
        scene: SceneSession,
        query: String = "",
        isLoadingSessions: Bool = false
    ) -> [HCWorkspaceDirectoryRow] {
        HCWorkspaceDirectoryLayout.rows(
            workspaces: store.workspaces,
            sessionsByWorkspace: store.sessionsByWorkspace,
            trimmedQuery: query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            isLoadingSessions: isLoadingSessions,
            isWorkspaceExpanded: { scene.isWorkspaceExpanded($0) },
            visibleSessionLimit: { store.visibleSessionLimit(for: $0) },
            initialSessionsPerWorkspace: AppStore.initialSessionsPerWorkspace,
            unloadedSessionCount: { store.unloadedSessionCount(in: $0) }
        )
    }

    @Test("Expanding and collapsing workspaces updates flat sibling rows without leaking child sessions")
    func expandAndCollapseUpdatesFlatSiblingRows() throws {
        let (store, scene, defaults, suite, cacheDir) = try makeDirectoryStore()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        // Initial state: Home expanded (pinned `s-idle` precedes unpinned `main` per FLP-516), Ops and Empty collapsed.
        let initial = buildRows(store: store, scene: scene)
        #expect(initial.map(\.id) == [
            "ws-header#\(Self.homeJid)",
            "\(Self.homeJid)#s-idle",
            "\(Self.homeJid)#main",
            "ws-header#\(Self.opsJid)",
            "ws-header#\(Self.emptyJid)",
        ])

        // Collapse Home -> Home's child sessions disappear; headers remain flat siblings.
        scene.toggleWorkspaceExpanded(Self.homeJid)
        #expect(!scene.isWorkspaceExpanded(Self.homeJid))
        let afterCollapseHome = buildRows(store: store, scene: scene)
        #expect(afterCollapseHome.map(\.id) == [
            "ws-header#\(Self.homeJid)",
            "ws-header#\(Self.opsJid)",
            "ws-header#\(Self.emptyJid)",
        ])

        // Expand Ops and Empty -> Ops reveals its child session, Empty shows emptyPrompt (or loading while loading).
        scene.toggleWorkspaceExpanded(Self.opsJid)
        scene.toggleWorkspaceExpanded(Self.emptyJid)
        let afterExpandOthers = buildRows(store: store, scene: scene)
        #expect(afterExpandOthers.map(\.id) == [
            "ws-header#\(Self.homeJid)",
            "ws-header#\(Self.opsJid)",
            "\(Self.opsJid)#ops-1",
            "ws-header#\(Self.emptyJid)",
            "ws-empty#\(Self.emptyJid)",
        ])

        let whileLoadingEmpty = buildRows(store: store, scene: scene, isLoadingSessions: true)
        #expect(whileLoadingEmpty.last?.id == "ws-loading#\(Self.emptyJid)")
        #expect(whileLoadingEmpty.last?.swipeScope == .disabled)

        // Searching auto-expands even collapsed Home when query matches its session.
        let searched = buildRows(store: store, scene: scene, query: "移动端体验")
        #expect(searched.contains { $0.id == "\(Self.homeJid)#main" })
        #expect(!searched.contains { $0.id == "\(Self.homeJid)#s-idle" })
    }

    @Test("Workspace and session rows resolve strictly isolated swipe and context-menu actions")
    func workspaceAndSessionSwipeAndContextActionsAreIsolated() throws {
        let (store, scene, defaults, suite, cacheDir) = try makeDirectoryStore()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }
        scene.expandedWorkspaces = [Self.homeJid, Self.opsJid, Self.emptyJid]

        var stoppingIds: Set<String> = []
        var invoked: [String] = []
        let handlers = HCDirectoryRowActionHandlers(
            accentColor: .blue,
            newSessionSymbol: "square.and.pencil",
            onWorkspaceSettings: { invoked.append("ws-settings:\($0.jid)") },
            onBrowseFiles: { invoked.append("ws-files:\($0.jid)") },
            onOpenHostDirectory: { invoked.append("ws-host:\($0.jid)") },
            onToggleWorkMode: { invoked.append("ws-mode:\($0.jid)") },
            onTogglePinWorkspace: { invoked.append("ws-pin:\($0.jid)") },
            onNewSession: { invoked.append("ws-new:\($0.jid)") },
            onRenameWorkspace: { invoked.append("ws-rename:\($0.jid)") },
            onBindProfile: { invoked.append("ws-profile:\($0.jid)") },
            onBindWorkspaceIm: { invoked.append("ws-im:\($0.jid)") },
            onDeleteWorkspace: { invoked.append("ws-delete:\($0.jid)") },
            isSessionRunning: { _, session in session.isRunning },
            isSessionStopping: { _, session in stoppingIds.contains(session.id) },
            onInterruptSession: { ws, s in invoked.append("s-interrupt:\(ws)#\(s.id)") },
            onTogglePinSession: { ws, s in invoked.append("s-pin:\(ws)#\(s.id)") },
            onRenameSession: { ws, s in invoked.append("s-rename:\(ws)#\(s.id)") },
            onBindSessionIm: { ws, s in invoked.append("s-im:\(ws)#\(s.id)") },
            onDeleteSession: { ws, s in invoked.append("s-delete:\(ws)#\(s.id)") }
        )

        let rows = buildRows(store: store, scene: scene)
        let rowById = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })

        // 1. Protected Home workspace header: no delete/pin, exposes 新会话 & 重命名, zero session actions.
        let homeRow = try #require(rowById["ws-header#\(Self.homeJid)"])
        let homeActions = homeRow.swipeScope.resolvedActions(handlers: handlers)
        #expect(homeActions.leadingSwipe.isEmpty)
        #expect(homeActions.trailingSwipe.map(\.id) == [.renameWorkspace, .newSession])
        #expect(homeActions.trailingSwipe.map(\.title) == ["重命名", "新会话"])
        #expect(!homeActions.contextMenu.contains { $0.id == .deleteWorkspace || $0.id == .togglePinWorkspace })
        let homeActionsScoped = (homeActions.leadingSwipe + homeActions.trailingSwipe + homeActions.contextMenu)
            .allSatisfy { $0.id.isWorkspaceAction }
        #expect(homeActionsScoped)

        // 2. Non-home mutable host workspace header: pin, delete, rename, newSession, host dir, work mode, IM/profile.
        let opsRow = try #require(rowById["ws-header#\(Self.opsJid)"])
        let opsActions = opsRow.swipeScope.resolvedActions(handlers: handlers)
        #expect(opsActions.leadingSwipe.map(\.id) == [.togglePinWorkspace])
        #expect(opsActions.leadingSwipe.first?.title == "置顶")
        #expect(opsActions.trailingSwipe.map(\.id) == [.deleteWorkspace, .renameWorkspace, .newSession])
        #expect(opsActions.contextMenu.map(\.id) == [
            .workspaceSettings, .togglePinWorkspace, .newSession, .browseFiles,
            .openHostDirectory, .toggleWorkMode, .renameWorkspace, .bindProfile,
            .bindWorkspaceIm, .deleteWorkspace,
        ])
        let opsActionsScoped = (opsActions.leadingSwipe + opsActions.trailingSwipe + opsActions.contextMenu)
            .allSatisfy { $0.id.isWorkspaceAction }
        #expect(opsActionsScoped)

        // 3. Pinned read-only container workspace header: unpin + delete allowed, host/mode/profile/IM omitted.
        let readOnlyRow = try #require(rowById["ws-header#\(Self.emptyJid)"])
        let readOnlyActions = readOnlyRow.swipeScope.resolvedActions(handlers: handlers)
        #expect(readOnlyActions.leadingSwipe.first?.title == "取消置顶")
        #expect(!readOnlyActions.contextMenu.contains {
            [.openHostDirectory, .toggleWorkMode, .bindProfile, .bindWorkspaceIm].contains($0.id)
        })
        #expect(readOnlyActions.contextMenu.last?.id == .deleteWorkspace)
        #expect(readOnlyActions.contextMenu.last?.followsDivider == true)

        // 4. Running session row: interrupt ("中断", enabled), delete, rename, pin; zero workspace actions ("新会话").
        let runningRow = try #require(rowById["\(Self.homeJid)#main"])
        let runningActions = runningRow.swipeScope.resolvedActions(handlers: handlers)
        #expect(runningActions.leadingSwipe.map(\.id) == [.togglePinSession])
        #expect(runningActions.leadingSwipe.first?.title == "置顶")
        #expect(runningActions.trailingSwipe.map(\.id) == [.interruptSession, .deleteSession, .renameSession])
        #expect(runningActions.trailingSwipe.first?.title == "中断")
        #expect(runningActions.trailingSwipe.first?.isDisabled == false)
        let runningActionsScoped = (runningActions.leadingSwipe + runningActions.trailingSwipe + runningActions.contextMenu)
            .allSatisfy { $0.id.isSessionAction }
        #expect(runningActionsScoped)

        // Stopping session disables interrupt action and switches title to "停止中" / "正在停止…".
        stoppingIds.insert("main")
        let stoppingActions = runningRow.swipeScope.resolvedActions(handlers: handlers)
        #expect(stoppingActions.trailingSwipe.first?.title == "停止中")
        #expect(stoppingActions.trailingSwipe.first?.isDisabled == true)
        #expect(stoppingActions.contextMenu.first?.title == "正在停止…")
        #expect(stoppingActions.contextMenu.first?.isDisabled == true)

        // 5. Pinned idle session row: no interrupt action, unpin label, zero workspace actions.
        let idlePinnedRow = try #require(rowById["\(Self.homeJid)#s-idle"])
        let idleActions = idlePinnedRow.swipeScope.resolvedActions(handlers: handlers)
        #expect(idleActions.leadingSwipe.first?.title == "取消置顶")
        #expect(idleActions.trailingSwipe.map(\.id) == [.deleteSession, .renameSession])
        #expect(!idleActions.contextMenu.contains { $0.id == .interruptSession })
        let idleActionsScoped = (idleActions.leadingSwipe + idleActions.trailingSwipe + idleActions.contextMenu)
            .allSatisfy { $0.id.isSessionAction }
        #expect(idleActionsScoped)

        // 6. Auxiliary rows (.emptyPrompt) resolve to .empty and dispatch nothing.
        let emptyPromptRow = try #require(rowById["ws-empty#\(Self.emptyJid)"])
        #expect(emptyPromptRow.swipeScope == .disabled)
        #expect(emptyPromptRow.swipeScope.resolvedActions(handlers: handlers).isEmpty)

        // Verify handler dispatch isolation: workspace scope ignores session IDs and vice versa.
        handlers.invoke(.newSession, for: opsRow.swipeScope)
        handlers.invoke(.interruptSession, for: opsRow.swipeScope)
        handlers.invoke(.interruptSession, for: runningRow.swipeScope)
        handlers.invoke(.newSession, for: runningRow.swipeScope)
        handlers.invoke(.newSession, for: emptyPromptRow.swipeScope)
        #expect(invoked == ["ws-new:\(Self.opsJid)", "s-interrupt:\(Self.homeJid)#main"])
    }
}

/// Compact chat inbox navigation route isolation, migrated from
/// `HappyClawNavigationUITests.testChatInboxBackReturnsToConversationList` (#191).
@Suite("Compact chat inbox navigation route isolation", .serialized)
@MainActor
struct CompactChatInboxNavigationStateTests {
    @Test("Opening and popping Chat inbox keeps selectedTab on .chat even when Platform is parked on .settings")
    func chatInboxBackStaysOnChatWhenPlatformParkedOnSettings() async throws {
        let suite = "io.happyclaw.compact-inbox.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let env = AppEnvironment(
            keychain: ConversationListCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: .ephemeral),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession()
        let store = scene.store
        store.workspaces = [
            WorkspaceGroup(jid: "web:home", name: "HappyClaw Home", folder: "home", isHome: true),
        ]
        store.sessionsByWorkspace = [
            "web:home": [
                SessionInfo(id: "main", name: "Main Chat", createdAt: "2026-12-09T00:00:00Z"),
            ],
        ]

        // 1. Park Platform tab on "账号与服务器设置" (.settings).
        scene.openPlatformDestination(.settings)
        #expect(scene.selectedTab == .platform)
        #expect(scene.selectedPlatformDestination == .settings)
        #expect(
            scene.platformPath == HCAdaptiveNavigationPolicy.platformPath(
                opening: .settings,
                rootShowsSelection: AppStore.platformRootShowsSelection
            )
        )
        let parkedPlatformPath = scene.platformPath

        // 2. Switch to Chat tab at conversation list root (compactPath == []) and open Inbox.
        scene.selectedTab = .chat
        var compactPath: [HCAdaptiveNavigationPolicy.CompactChatStackRoute] = []
        scene.openInbox()
        #expect(scene.selectedTab == .chat)
        #expect(scene.chatInboxPresented)

        compactPath = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: scene.chatInboxPresented)
        #expect(compactPath == [.inbox])
        // Repeated presentation updates are idempotent.
        #expect(HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: true) == [.inbox])

        // 3. Simulate compact NavigationStack back pop from PendingInboxView (HappyClawRootView.onChange(of: compactPath)).
        _ = compactPath.popLast()
        scene.chatInboxPresented = HCAdaptiveNavigationPolicy.inboxPresented(
            afterCompactPathChange: compactPath,
            currentlyPresented: scene.chatInboxPresented
        )
        #expect(compactPath.isEmpty)
        #expect(!scene.chatInboxPresented)
        #expect(scene.selectedTab == .chat)
        #expect(scene.selectedPlatformDestination == .settings)
        #expect(scene.platformPath == parkedPlatformPath)

        // 4. Opening Inbox on top of a pushed chat session and dismissing returns to that session on .chat.
        let activeRoute = HCAdaptiveNavigationPolicy.ChatRouteKey(workspaceJid: "web:home", sessionId: "main")
        compactPath = [.session(activeRoute)]
        scene.openInbox()
        compactPath = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: scene.chatInboxPresented)
        #expect(compactPath == [.session(activeRoute), .inbox])

        scene.chatInboxPresented = false
        compactPath = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: scene.chatInboxPresented)
        #expect(compactPath == [.session(activeRoute)])
        #expect(scene.selectedTab == .chat)

        // 5. Selecting an inbox item closes inbox and routes directly to the target session on .chat.
        scene.openInbox()
        await scene.openInboxSession("web:home#agent:main")
        #expect(!scene.chatInboxPresented)
        #expect(scene.selectedTab == .chat)
        #expect(scene.selectedWorkspaceJid == "web:home")
        #expect(scene.selectedSessionId == "main")
    }
}
#endif
