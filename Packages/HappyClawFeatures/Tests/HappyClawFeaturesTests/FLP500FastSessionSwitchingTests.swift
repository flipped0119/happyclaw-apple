#if DEBUG
import Foundation
import Observation
import os
import Testing
import HappyClawCore
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

@Suite("FLP-500 深度优化会话切换")
@MainActor
struct FLP500FastSessionSwitchingTests {
    private let wsAlpha = WorkspaceGroup(jid: "ws:alpha", name: "Alpha 研发", folder: "alpha", isHome: true)
    private let wsBeta = WorkspaceGroup(jid: "ws:beta", name: "Beta 运维", folder: "beta")
    private let wsGamma = WorkspaceGroup(jid: "ws:gamma", name: "Gamma 文档", folder: "gamma")

    private func makeSession(_ id: String, name: String, preview: String? = nil) -> SessionInfo {
        SessionInfo(
            id: id,
            name: name,
            status: "idle",
            createdAt: "2027-01-01T00:00:00Z",
            lastMessagePreview: preview
        )
    }

    private func makeSceneFixture() throws -> (AppEnvironment, SceneSession, AppStore, () -> Void) {
        let suiteName = "hc.test.flp500.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        let cleanup: () -> Void = {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: cacheRoot)
        }
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheRoot,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession(isMainWindow: true)
        return (env, scene, scene.store, cleanup)
    }

    // MARK: - Block A: HCSessionSwitchHistoryStore

    @Test func historyStoreIsolatesAccountsScenesEvictsOnRebindAndCapsScopes() {
        let historyStore = HCSessionSwitchHistoryStore(maxScopes: 3, maxEntriesPerScope: 20)

        // Two accounts on the same scene ID: switching account immediately evicts the old account's history.
        historyStore.record(workspaceJid: "ws:alpha", sessionId: "a1", accountId: "acct-1", sceneId: "win-1")
        historyStore.record(workspaceJid: "ws:beta", sessionId: "b1", accountId: "acct-1", sceneId: "win-1")
        #expect(historyStore.history(accountId: "acct-1", sceneId: "win-1").entries.count == 2)

        historyStore.record(workspaceJid: "ws:gamma", sessionId: "g1", accountId: "acct-2", sceneId: "win-1")
        #expect(historyStore.history(accountId: "acct-1", sceneId: "win-1").entries.isEmpty)
        #expect(historyStore.history(accountId: "acct-2", sceneId: "win-1").entries == [
            HCSessionReference(workspaceJid: "ws:gamma", sessionId: "g1")
        ])

        // Two sibling scenes under the same account keep independent histories.
        historyStore.record(workspaceJid: "ws:alpha", sessionId: "a2", accountId: "acct-2", sceneId: "win-2")
        #expect(historyStore.history(accountId: "acct-2", sceneId: "win-1").entries.map(\.sessionId) == ["g1"])
        #expect(historyStore.history(accountId: "acct-2", sceneId: "win-2").entries.map(\.sessionId) == ["a2"])

        // Exceeding maxScopes (3) evicts the least-recently-used scope.
        historyStore.record(workspaceJid: "ws:alpha", sessionId: "a3", accountId: "acct-2", sceneId: "win-3")
        historyStore.record(workspaceJid: "ws:alpha", sessionId: "a4", accountId: "acct-2", sceneId: "win-4")
        #expect(historyStore.scopeCount == 3)
        #expect(historyStore.history(accountId: "acct-2", sceneId: "win-1").entries.isEmpty)
        #expect(historyStore.history(accountId: "acct-2", sceneId: "win-4").entries.map(\.sessionId) == ["a4"])

        // Recording the already-top session emits zero @Observable invalidations.
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = historyStore.history(accountId: "acct-2", sceneId: "win-4")
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        historyStore.record(workspaceJid: "ws:alpha", sessionId: "a4", accountId: "acct-2", sceneId: "win-4")
        #expect(invalidations.withLock { $0 } == 0)
    }

    @Test func historyStoreDisconnectedSceneClearsScopeAndReturnsEmpty() throws {
        let (_, scene, _, cleanup) = try makeSceneFixture()
        defer { cleanup() }

        let historyStore = HCSessionSwitchHistoryStore()
        scene.selectedWorkspaceJid = wsAlpha.jid
        scene.selectedSessionId = "s1"
        historyStore.recordTransition(in: scene, toWorkspaceJid: wsBeta.jid, sessionId: "s2")
        #expect(historyStore.history(for: scene).entries.count == 2)

        scene.disconnect()
        #expect(historyStore.history(for: scene).entries.isEmpty)
        historyStore.recordActiveSession(for: scene)
        #expect(historyStore.scopeCount == 0)
    }

    // MARK: - Block C: QuickWorkspaceSwitcherQuickSectionsPolicy

    @Test func quickSectionsPrioritizePendingBeforeRunningDeduplicateMRUAndTagPreviousSession() {
        let a1 = makeSession("a1", name: "当前主会话")
        let a2 = makeSession("a2", name: "上一会话")
        let a3 = makeSession("a3", name: "普通历史")
        let b1 = makeSession("b1", name: "正在部署")
        let b2 = makeSession("b2", name: "等待审批")
        let g1 = makeSession("g1", name: "文档草稿")

        let sessionsByWs: [String: [SessionInfo]] = [
            wsAlpha.jid: [a1, a2, a3],
            wsBeta.jid: [b1, b2],
            wsGamma.jid: [g1],
        ]
        let current = HCSessionReference(workspaceJid: wsAlpha.jid, sessionId: a1.id)
        var mru = HCSessionMRUHistory()
        // Visit order (oldest -> newest): g1, a3, b1, a2, a1 (current)
        mru.record(workspaceJid: wsGamma.jid, sessionId: g1.id)
        mru.record(workspaceJid: wsAlpha.jid, sessionId: a3.id)
        mru.record(workspaceJid: wsBeta.jid, sessionId: b1.id)
        mru.record(workspaceJid: wsAlpha.jid, sessionId: a2.id)
        mru.record(workspaceJid: wsAlpha.jid, sessionId: a1.id)
        // Also insert a deleted session that must be silently filtered out.
        mru.record(workspaceJid: wsBeta.jid, sessionId: "deleted-session")
        mru.record(workspaceJid: wsAlpha.jid, sessionId: a1.id)

        let runningKey = SessionAddress.runtimeJid(workspaceJid: wsBeta.jid, sessionId: b1.id)
        let pendingKey = SessionAddress.runtimeJid(workspaceJid: wsBeta.jid, sessionId: b2.id)

        let sections = QuickWorkspaceSwitcherQuickSectionsPolicy.buildSections(
            workspaces: [wsAlpha, wsBeta, wsGamma],
            sessionsByWorkspace: sessionsByWs,
            current: current,
            mru: mru,
            runningKeys: [runningKey, pendingKey], // b2 is both pending & running -> pending wins
            pendingKeys: [pendingKey]
        )

        // Pending comes first, then running.
        #expect(sections.activeEntries.map(\.session.id) == ["b2", "b1"])
        #expect(sections.activeEntries.map(\.status) == [.pending, .running])

        // Recent excludes current (a1), deleted ("deleted-session"), and active (b1).
        // First valid MRU entry (a2) carries isPreviousSession == true.
        #expect(sections.recentEntries.map(\.session.id) == ["a2", "a3", "g1"])
        #expect(sections.recentEntries.first?.isPreviousSession == true)
        #expect(sections.recentEntries.dropFirst().allSatisfy { !$0.isPreviousSession })
    }

    @Test func searchFirstMatchResolvesFirstSwitchableSessionAndPinsSelectedSessionBeyondLimit() {
        let sessions = (1...7).map { makeSession("s\($0)", name: "会话 \($0)") }
        let b1 = makeSession("b1", name: "日志排查")

        // Non-search: selected session s7 lies beyond initial visible limit (3) -> pinned visible without duplication.
        let rowsWithSelected = QuickWorkspaceSwitcherLayoutPolicy.flattenedRows(
            workspaces: [wsAlpha],
            isSearching: false,
            isWorkspaceExpanded: { _ in true },
            matchedSessions: { _ in sessions },
            visibleLimit: { _ in 3 },
            unloadedCount: { _ in 0 },
            initialSessionsPerWorkspace: 3,
            selectedSession: HCSessionReference(workspaceJid: wsAlpha.jid, sessionId: "s7")
        )
        let renderedSessionIds = rowsWithSelected.compactMap { row -> String? in
            if case let .session(_, sess) = row { return sess.id }
            return nil
        }
        #expect(renderedSessionIds == ["s1", "s2", "s3", "s7"])

        // Search mode: empty matched workspace is skipped and first session in next matched workspace is returned.
        let searchRows = QuickWorkspaceSwitcherLayoutPolicy.flattenedRows(
            workspaces: [wsAlpha, wsBeta],
            isSearching: true,
            isWorkspaceExpanded: { _ in false },
            matchedSessions: { $0.jid == wsAlpha.jid ? [] : [b1] },
            visibleLimit: { _ in 5 },
            unloadedCount: { _ in 0 },
            initialSessionsPerWorkspace: 5
        )
        #expect(
            QuickWorkspaceSwitcherQuickSectionsPolicy.firstSearchMatch(in: searchRows)
                == HCSessionReference(workspaceJid: wsBeta.jid, sessionId: "b1")
        )

        // Search with zero switchable sessions returns nil.
        let emptySearchRows = QuickWorkspaceSwitcherLayoutPolicy.flattenedRows(
            workspaces: [wsAlpha],
            isSearching: true,
            isWorkspaceExpanded: { _ in false },
            matchedSessions: { _ in [] },
            visibleLimit: { _ in 5 },
            unloadedCount: { _ in 0 },
            initialSessionsPerWorkspace: 5
        )
        #expect(QuickWorkspaceSwitcherQuickSectionsPolicy.firstSearchMatch(in: emptySearchRows) == nil)
    }

    // MARK: - Block B: ChatTitleCapsuleMenuPolicy

    @Test func chatTitleCapsuleMenuExcludesCurrentDeduplicatesAndCapsEachGroupAtFive() {
        let currentSess = makeSession("a0", name: "当前对话")
        let prevSess = makeSession("b0", name: "跨区上一会话")
        let alphaExtra = (1...7).map { makeSession("a\($0)", name: "Alpha \($0)") }
        let betaExtra = (1...6).map { makeSession("b\($0)", name: "Beta \($0)") }

        let sessionsByWs: [String: [SessionInfo]] = [
            wsAlpha.jid: [currentSess] + alphaExtra,
            wsBeta.jid: [prevSess] + betaExtra,
        ]

        var mru = HCSessionMRUHistory()
        for sess in alphaExtra.reversed() {
            mru.record(workspaceJid: wsAlpha.jid, sessionId: sess.id)
        }
        mru.record(workspaceJid: wsBeta.jid, sessionId: "b1") // also running -> must not repeat in recent
        mru.record(workspaceJid: wsBeta.jid, sessionId: prevSess.id) // previous -> must not repeat in recent
        mru.record(workspaceJid: wsAlpha.jid, sessionId: currentSess.id)

        // Mark current + 6 beta sessions as running/pending to verify current exclusion & cap == 5.
        let currentKey = SessionAddress.runtimeJid(workspaceJid: wsAlpha.jid, sessionId: currentSess.id)
        var runningKeys: Set<String> = [currentKey]
        for idx in 1...6 {
            runningKeys.insert(SessionAddress.runtimeJid(workspaceJid: wsBeta.jid, sessionId: "b\(idx)"))
        }
        let pendingKey = SessionAddress.runtimeJid(workspaceJid: wsBeta.jid, sessionId: "b4")

        let model = ChatTitleCapsuleMenuPolicy.build(
            workspaces: [wsAlpha, wsBeta],
            sessionsByWorkspace: sessionsByWs,
            currentWorkspaceJid: wsAlpha.jid,
            currentSessionId: currentSess.id,
            mru: mru,
            runningKeys: runningKeys,
            pendingKeys: [pendingKey]
        )

        // 1. Previous session carries cross-workspace subtitle.
        #expect(model.previousSession?.sessionId == prevSess.id)
        #expect(model.previousSession?.title == "切回上一会话：跨区上一会话")
        #expect(model.previousSession?.subtitle == wsBeta.name)
        #expect(model.previousSession?.systemImage == "arrow.uturn.backward")

        // 2. Active group excludes current, puts pending first, and caps at 5.
        #expect(model.activeSessions.count == 5)
        #expect(!model.activeSessions.contains { $0.sessionId == currentSess.id })
        #expect(model.activeSessions.first?.sessionId == "b4")
        #expect(model.activeSessions.first?.kind == .pending)
        #expect(model.activeSessions.first?.subtitle == "Beta 运维 · 待处理")

        // 3. Recent group caps at 5 and has zero overlap with current, previous, or active.
        #expect(model.recentSessions.count == 5)
        let forbiddenRefs = Set(
            [HCSessionReference(workspaceJid: wsAlpha.jid, sessionId: currentSess.id),
             HCSessionReference(workspaceJid: wsBeta.jid, sessionId: prevSess.id)]
                + model.activeSessions.map(\.reference)
        )
        #expect(model.recentSessions.allSatisfy { !forbiddenRefs.contains($0.reference) })
        #expect(model.recentSessions.allSatisfy { $0.subtitle == wsAlpha.name })
        #expect(model.canCreateSessionInCurrentWorkspace)
    }

    // MARK: - Block C2: WindowCommands Previous-Session Shortcut (⌘\)

    @Test func windowCommandsPreviousSessionShortcutGatingAndRoundTripToggle() async throws {
        // Policy gating: zero-conflict ⌘\ shortcut, blocked while any non-search modal is up.
        #expect(HCWindowCommandPolicy.previousSessionShortcutKey == "\\")
        let clear = HCEscapeStopPolicy.ModalState()
        #expect(HCWindowCommandPolicy.canSwitchToPreviousSession(hasPreviousSession: true, modal: clear))
        #expect(HCWindowCommandPolicy.canSwitchToPreviousSession(hasPreviousSession: true, modal: .init(inChatSearch: true)))
        #expect(!HCWindowCommandPolicy.canSwitchToPreviousSession(hasPreviousSession: false, modal: clear))
        #expect(!HCWindowCommandPolicy.canSwitchToPreviousSession(hasPreviousSession: true, modal: .init(quickSwitcher: true)))
        #expect(!HCWindowCommandPolicy.canSwitchToPreviousSession(hasPreviousSession: true, modal: .init(settingsSheet: true)))

        let (_, scene, store, cleanup) = try makeSceneFixture()
        defer { cleanup() }

        let a1 = makeSession("a1", name: "主会话")
        let b1 = makeSession("b1", name: "运维排障")
        store.workspaces = [wsAlpha, wsBeta]
        store.sessionsByWorkspace = [
            wsAlpha.jid: [a1],
            wsBeta.jid: [b1],
        ]
        scene.selectedWorkspaceJid = wsAlpha.jid
        scene.selectedSessionId = a1.id

        let historyStore = HCSessionSwitchHistoryStore()
        // First transition Alpha/a1 -> Beta/b1 populates [b1, a1].
        historyStore.recordTransition(in: scene, toWorkspaceJid: wsBeta.jid, sessionId: b1.id)
        await scene.selectSession(workspaceJid: wsBeta.jid, sessionId: b1.id, switchToChat: true, loadContent: false)
        #expect(scene.selectedWorkspaceJid == wsBeta.jid)
        #expect(scene.selectedSessionId == b1.id)

        // First ⌘\ switches Beta/b1 -> Alpha/a1.
        let firstJump = await HappyClawWindowCommands.performSwitchToPreviousSession(
            scene: scene,
            store: store,
            historyStore: historyStore
        )
        #expect(firstJump == HCSessionReference(workspaceJid: wsAlpha.jid, sessionId: a1.id))
        #expect(scene.selectedWorkspaceJid == wsAlpha.jid)
        #expect(scene.selectedSessionId == a1.id)

        // Second ⌘\ toggles right back Alpha/a1 -> Beta/b1.
        let secondJump = await HappyClawWindowCommands.performSwitchToPreviousSession(
            scene: scene,
            store: store,
            historyStore: historyStore
        )
        #expect(secondJump == HCSessionReference(workspaceJid: wsBeta.jid, sessionId: b1.id))
        #expect(scene.selectedWorkspaceJid == wsBeta.jid)
        #expect(scene.selectedSessionId == b1.id)

        // If Alpha/a1 is deleted, ⌘\ becomes a safe no-op instead of jumping to a missing session.
        store.sessionsByWorkspace[wsAlpha.jid] = []
        let deletedJump = await HappyClawWindowCommands.performSwitchToPreviousSession(
            scene: scene,
            store: store,
            historyStore: historyStore
        )
        #expect(deletedJump == nil)
        #expect(scene.selectedWorkspaceJid == wsBeta.jid)
        #expect(scene.selectedSessionId == b1.id)
    }

    // MARK: - Review Hardening: Cross-platform Environment Observation, Workspace Removal, Lifecycle & Dedup

    @Test func environmentObservationTracksPlainSceneSelectionAndEvictsOnDisconnectWithoutManualCalls() async throws {
        let (env, scene, store, cleanup) = try makeSceneFixture()
        defer { cleanup() }

        let a1 = makeSession("a1", name: "Alpha 1")
        let b1 = makeSession("b1", name: "Beta 1")
        store.workspaces = [wsAlpha, wsBeta]
        store.sessionsByWorkspace = [
            wsAlpha.jid: [a1],
            wsBeta.jid: [b1],
        ]

        let historyStore = HCSessionSwitchHistoryStore()
        historyStore.attach(to: env)

        // Simulate ordinary macOS sidebar selection (selectSession only, no ChatTitleCapsule / no manual record call).
        await scene.selectSession(workspaceJid: wsAlpha.jid, sessionId: a1.id, switchToChat: true, loadContent: false)
        await Task.yield()
        await scene.selectSession(workspaceJid: wsBeta.jid, sessionId: b1.id, switchToChat: true, loadContent: false)
        await Task.yield()

        // ⌘\ immediately toggles back to Alpha/a1 without any UIKit capsule mounted.
        let toggled = await HappyClawWindowCommands.performSwitchToPreviousSession(
            scene: scene,
            store: store,
            historyStore: historyStore
        )
        #expect(toggled == HCSessionReference(workspaceJid: wsAlpha.jid, sessionId: a1.id))
        #expect(scene.selectedWorkspaceJid == wsAlpha.jid)
        #expect(scene.selectedSessionId == a1.id)

        // Disconnecting the scene automatically evicts its MRU history via SceneRegistry observation.
        scene.disconnect()
        await Task.yield()
        #expect(historyStore.scopeCount == 0)
        #expect(historyStore.trackedSceneBindingCount == 0)
    }

    @Test func previousSessionRejectsRemovedWorkspaceWithStaleSessionBucketAndBoundsEmptySceneBindings() async throws {
        let (env, scene, store, cleanup) = try makeSceneFixture()
        defer { cleanup() }

        let a1 = makeSession("a1", name: "Alpha 1")
        let b1 = makeSession("b1", name: "Beta 1")
        let g1 = makeSession("g1", name: "Gamma 1")
        store.workspaces = [wsAlpha, wsBeta, wsGamma]
        store.sessionsByWorkspace = [
            wsAlpha.jid: [a1],
            wsBeta.jid: [b1],
            wsGamma.jid: [g1],
        ]

        let historyStore = HCSessionSwitchHistoryStore(maxScopes: 2, maxEntriesPerScope: 20)
        historyStore.attach(to: env)

        // Empty-selection scenes must never grow lastAccountByScene bookkeeping beyond maxScopes.
        for _ in 0..<5 {
            let emptyScene = env.makeSceneSession(isMainWindow: false)
            historyStore.recordActiveSession(for: emptyScene)
            emptyScene.disconnect()
        }
        #expect(historyStore.scopeCount == 0)
        #expect(historyStore.trackedSceneBindingCount == 0)

        // Visit Gamma -> Beta -> Alpha.
        await scene.selectSession(workspaceJid: wsGamma.jid, sessionId: g1.id, switchToChat: true, loadContent: false)
        await Task.yield()
        await scene.selectSession(workspaceJid: wsBeta.jid, sessionId: b1.id, switchToChat: true, loadContent: false)
        await Task.yield()
        await scene.selectSession(workspaceJid: wsAlpha.jid, sessionId: a1.id, switchToChat: true, loadContent: false)
        await Task.yield()

        // Remove Beta from store.workspaces while leaving its cached sessionsByWorkspace[wsBeta.jid] bucket intact.
        store.workspaces = [wsAlpha, wsGamma]
        #expect(!HCSessionQuickSwitchSignals.isValidSession(HCSessionReference(workspaceJid: wsBeta.jid, sessionId: b1.id), in: store))
        #expect(HCSessionQuickSwitchSignals.isValidSession(HCSessionReference(workspaceJid: wsGamma.jid, sessionId: g1.id), in: store))

        // ⌘\ must skip removed workspace Beta and land on Gamma/g1.
        let jumped = await HappyClawWindowCommands.performSwitchToPreviousSession(
            scene: scene,
            store: store,
            historyStore: historyStore
        )
        #expect(jumped == HCSessionReference(workspaceJid: wsGamma.jid, sessionId: g1.id))
        #expect(scene.selectedWorkspaceJid == wsGamma.jid)
        #expect(scene.selectedSessionId == g1.id)
    }

    @Test func chatTitleCapsuleMenuExcludesActivePreviousSessionBeforeApplyingFiveSlotCap() {
        let currentSess = makeSession("a0", name: "当前会话")
        let prevPendingSess = makeSession("b0", name: "上一会话且待处理")
        let otherActive = (1...6).map { makeSession("b\($0)", name: "活跃 \($0)") }

        let sessionsByWs: [String: [SessionInfo]] = [
            wsAlpha.jid: [currentSess],
            wsBeta.jid: [prevPendingSess] + otherActive,
        ]
        var mru = HCSessionMRUHistory()
        mru.record(workspaceJid: wsBeta.jid, sessionId: prevPendingSess.id)
        mru.record(workspaceJid: wsAlpha.jid, sessionId: currentSess.id)

        let prevKey = SessionAddress.runtimeJid(workspaceJid: wsBeta.jid, sessionId: prevPendingSess.id)
        let runningKeys = Set(otherActive.map { SessionAddress.runtimeJid(workspaceJid: wsBeta.jid, sessionId: $0.id) })

        let model = ChatTitleCapsuleMenuPolicy.build(
            workspaces: [wsAlpha, wsBeta],
            sessionsByWorkspace: sessionsByWs,
            currentWorkspaceJid: wsAlpha.jid,
            currentSessionId: currentSess.id,
            mru: mru,
            runningKeys: runningKeys,
            pendingKeys: [prevKey]
        )

        // Previous session appears once at the top with combined cross-workspace + status subtitle.
        #expect(model.previousSession?.sessionId == prevPendingSess.id)
        #expect(model.previousSession?.subtitle == "Beta 运维 · 待处理")
        // Active section must NOT duplicate prevPendingSess and must keep all 5 slots for other active sessions.
        #expect(model.activeSessions.count == 5)
        #expect(!model.activeSessions.contains { $0.sessionId == prevPendingSess.id })
        #expect(model.activeSessions.map(\.sessionId) == ["b1", "b2", "b3", "b4", "b5"])
    }
}
#endif
