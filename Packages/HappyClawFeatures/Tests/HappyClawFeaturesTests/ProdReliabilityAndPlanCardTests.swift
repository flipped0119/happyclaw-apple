import Foundation
import Testing
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

@Suite("Prod Reliability, Zombie Spinner Fix, Plan Card & Composer IME")
@MainActor
struct ProdReliabilityAndPlanCardTests {
    // MARK: - 1. Zombie Running Spinner Regression

    @Test("Paginated warm-runner session with SQLite status==running does not show spinner after active_run_snapshot")
    func paginatedWarmRunnerSessionNotRunningAfterActiveRunSnapshot() async throws {
        let suiteName = "hc.test.zombie-spinner.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let workspace = WorkspaceGroup(jid: "web:w1", name: "工作区", folder: "w1", isHome: true)
        let initialSession = SessionInfo(
            id: "s1",
            name: "会话一",
            status: "idle",
            createdAt: "2026-12-25T10:00:00Z",
            lastActiveAt: "2026-12-26T08:00:00Z"
        )
        let warmRunnerPage2JSON = """
        {
          "agents": [
            {
              "id": "s2-warm",
              "name": "历史温热会话",
              "status": "running",
              "created_at": "2026-12-25T09:00:00Z",
              "last_active_at": "2026-12-26T07:00:00Z"
            }
          ],
          "total": 2,
          "hasMore": false
        }
        """

        let transport = ClosureHTTPTransport { request in
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://claw.example.com")!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (Data(warmRunnerPage2JSON.utf8), response)
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transport: transport
        )
        store.workspaces = [workspace]
        store.sessionsByWorkspace["web:w1"] = [initialSession]
        store.sessionPageStateByWorkspace["web:w1"] = SessionPageState(total: 2, hasMore: true)

        let feed = SessionFeedModel(store: store, userDefaults: defaults)
        feed.sync(now: Date(timeIntervalSince1970: 1_798_272_000))

        // Authoritative snapshot arrives with 0 active logical runs.
        await store.handleSocketEventCommitted(.activeRunSnapshot(runs: [], queuedChatJids: []))
        #expect(store.sharedData.hasSyncedActiveRunSnapshot == true)

        // Page 2 loads a warm-runner session whose SQLite row still has status == "running".
        let outcome = await store.loadMoreSessions(workspaceJid: "web:w1")
        #expect(outcome == .loaded)
        #expect(store.sessionsByWorkspace["web:w1"]?.contains(where: { $0.id == "s2-warm" && $0.isRunning }) == true)

        // Must NOT show running spinner in AppStore, SessionFeedModel, or PendingInbox.
        #expect(store.isSessionRunning(workspaceJid: "web:w1", sessionId: "s2-warm") == false)
        feed.sync(now: Date(timeIntervalSince1970: 1_798_272_000))
        let rows = feed.renderedSections.flatMap { $0.entries }.compactMap { entry -> SessionRowViewState? in
            if case let .row(state) = entry { return state }
            return nil
        }
        let warmRow = try #require(rows.first(where: { $0.sessionId == "s2-warm" }))
        #expect(warmRow.trailingStatus == nil)
        #expect(store.inboxItems.contains(where: { $0.kind == PendingInboxItem.Kind.running }) == false)

        // Loaded warm-runner session marked idle by snapshot does NOT flash spinner across a brief disconnect,
        // while `hasSyncedActiveRunSnapshot` still resets to false on disconnect and signOut.
        store.sessionsByWorkspace["web:w1"]?.append(
            SessionInfo(id: "s0-loaded-warm", name: "已加载温热会话", status: "running", createdAt: "2026-12-25T08:00:00Z")
        )
        await store.handleSocketEventCommitted(.activeRunSnapshot(runs: [], queuedChatJids: []))
        #expect(store.sharedData.hasSyncedActiveRunSnapshot == true)
        #expect(store.isSessionRunning(workspaceJid: "web:w1", sessionId: "s0-loaded-warm") == false)

        await store.handleSocketEventCommitted(.disconnected(reason: "network"))
        #expect(store.sharedData.hasSyncedActiveRunSnapshot == false)
        // Previously verified loaded warm-runner stays idle during brief disconnect.
        #expect(store.isSessionRunning(workspaceJid: "web:w1", sessionId: "s0-loaded-warm") == false)

        await store.handleSocketEventCommitted(.activeRunSnapshot(runs: [], queuedChatJids: []))
        #expect(store.sharedData.hasSyncedActiveRunSnapshot == true)
        await store.signOut()
        #expect(store.sharedData.hasSyncedActiveRunSnapshot == false)
    }

    @Test("Single-session run event patches only target row without rebuilding unrelated rows")
    func singleSessionRunEventUsesIncrementalPatch() async throws {
        let suiteName = "hc.test.single-session-patch.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            enableWebSocket: false
        )
        let ws = WorkspaceGroup(jid: "web:w1", name: "工作区", folder: "w1", isHome: true)
        store.workspaces = [ws]
        store.sessionsByWorkspace["web:w1"] = [
            SessionInfo(id: "s1", name: "会话一", status: "idle", createdAt: "2026-12-26T06:00:00Z", lastActiveAt: "2026-12-26T08:00:00Z"),
            SessionInfo(id: "s2", name: "会话二", status: "idle", createdAt: "2026-12-26T05:00:00Z", lastActiveAt: "2026-12-26T07:00:00Z"),
        ]
        await store.handleSocketEventCommitted(.activeRunSnapshot(runs: [], queuedChatJids: []))

        let now = Date(timeIntervalSince1970: 1_798_272_000)
        let feed = SessionFeedModel(store: store, userDefaults: defaults)
        feed.sync(now: now)
        #if DEBUG
        let rebuildsBefore = feed.fullRebuildCount
        let patchesBefore = feed.livePatchCount
        #endif

        let targetKey = SessionAddress.runtimeJid(workspaceJid: "web:w1", sessionId: "s1")
        await store.handleSocketEventCommitted(.runStarted(chatJid: targetKey, runId: "r-1"))
        feed.sync(now: now)

        #if DEBUG
        #expect(feed.fullRebuildCount == rebuildsBefore)
        #expect(feed.livePatchCount == patchesBefore + 1)
        #endif
        let rows = feed.renderedSections.flatMap { $0.entries }.compactMap { entry -> SessionRowViewState? in
            if case let .row(state) = entry { return state }
            return nil
        }
        #expect(rows.first(where: { $0.sessionId == "s1" })?.trailingStatus == .running)
        #expect(rows.first(where: { $0.sessionId == "s2" })?.trailingStatus == nil)
    }

    // MARK: - 2. WebSocket 1008/4001 Auth Failure Closes Session

    @Test("WebSocket 1008 and 4001 close codes expire live account session cleanly", arguments: [1008, 4001])
    func webSocketAuthCloseCodeExpiresLiveSession(closeCode: Int) async throws {
        let suiteName = "hc.test.ws-auth-close.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            enableWebSocket: false
        )
        store.connectionState = .connected(demo: false)
        store.wsConnected = true
        store.sharedData.hasSyncedActiveRunSnapshot = true

        await store.handleSocketEventCommitted(.disconnected(reason: "unauthorized", closeCode: closeCode))
        await store.identityCleanupTask?.value

        #expect(store.wsConnected == false)
        #expect(store.sharedData.hasSyncedActiveRunSnapshot == false)
        if case .signedOut = store.connectionState {
            // expected
        } else {
            Issue.record("Expected connectionState to transition to .signedOut on WS closeCode \(closeCode)")
        }
        #expect(store.authError?.contains("重新登录") == true)
    }

    @Test("Demo mode ignores 1008/4001 close codes and live auth failure preserves pending outbox notice")
    func webSocketAuthCloseCodeDemoIsolationAndOutboxWording() async throws {
        let suiteName = "hc.test.ws-auth-demo.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            enableWebSocket: false
        )
        store.connectionState = .connected(demo: true)
        await store.handleSocketEventCommitted(.disconnected(reason: "unauthorized", closeCode: 1008))
        #expect(store.connectionState == .connected(demo: true))

        // Live session with pending outbox includes preservation notice in authError.
        store.connectionState = .connected(demo: false)
        store.pendingOutgoing["p1"] = PendingOutgoingMessage(
            id: "p1",
            sessionKey: "web:w1#agent:s1",
            content: "未发消息",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-26T08:00:00Z",
            createdAt: Date(timeIntervalSince1970: 1_798_272_000),
            isSending: false
        )
        await store.handleSocketEventCommitted(.disconnected(reason: "unauthorized", closeCode: 4001))
        await store.identityCleanupTask?.value
        #expect(store.authError?.contains("未发送的消息已保留") == true)
    }

    // MARK: - 3. Plan Card State Machine, Task Tool Labels & ActiveTodos Backfill

    @Test("Plan card starts expanded while running, auto-folds on completion, re-opens on tap, and resets on flip or new plan")
    func planCardExpansionStateMachine() {
        var state = HCChatTodoPlanExpansionState()

        let inProgressPlan = HCChatTodoPlanSummary(todos: [
            TodoItem(id: "1", content: "检查连接", status: "completed"),
            TodoItem(id: "2", content: "修复转圈", status: "in_progress"),
        ])
        #expect(inProgressPlan.headerTitle == "计划")
        #expect(inProgressPlan.countText == "1/2")
        #expect(inProgressPlan.isAllDone == false)
        #expect(state.reconcile(with: inProgressPlan) == true)
        #expect(state.isExpanded(for: inProgressPlan) == true)

        // User manually collapses while in progress.
        state.toggle(for: inProgressPlan)
        #expect(state.isExpanded(for: inProgressPlan) == false)

        // Incremental TaskCreate appends item #3 -> keeps user's manual collapse intact.
        let appendedPlan = HCChatTodoPlanSummary(todos: [
            TodoItem(id: "1", content: "检查连接", status: "completed"),
            TodoItem(id: "2", content: "修复转圈", status: "in_progress"),
            TodoItem(id: "3", content: "补充回归测试", status: "pending"),
        ])
        #expect(state.reconcile(with: appendedPlan) == false)
        #expect(state.isExpanded(for: appendedPlan) == false)

        // Plan finishes -> completion flip resets manual toggle and auto-folds.
        let completedPlan = HCChatTodoPlanSummary(todos: [
            TodoItem(id: "1", content: "检查连接", status: "completed"),
            TodoItem(id: "2", content: "修复转圈", status: "completed"),
            TodoItem(id: "3", content: "补充回归测试", status: "completed"),
        ])
        #expect(completedPlan.headerTitle == "计划已完成")
        #expect(completedPlan.countText == "3/3")
        #expect(completedPlan.isAllDone == true)
        #expect(state.reconcile(with: completedPlan) == true)
        #expect(state.isExpanded(for: completedPlan) == false)

        // User taps folded bar to inspect completed steps.
        state.toggle(for: completedPlan)
        #expect(state.isExpanded(for: completedPlan) == true)

        // A brand-new plan arrives -> manual override resets and new in-progress plan opens automatically.
        let nextPlan = HCChatTodoPlanSummary(todos: [
            TodoItem(id: "10", content: "执行 Opus 评审", status: "in_progress"),
        ])
        #expect(state.reconcile(with: nextPlan) == true)
        #expect(state.isExpanded(for: nextPlan) == true)

        // Two distinct positional ID-less TodoWrite plans with different content reset properly.
        let positionalA = HCChatTodoPlanSummary(todos: [TodoItem(id: "todo-0", content: "计划 A", status: "in_progress")])
        _ = state.reconcile(with: positionalA)
        state.toggle(for: positionalA)
        #expect(state.isExpanded(for: positionalA) == false)

        let positionalB = HCChatTodoPlanSummary(todos: [TodoItem(id: "todo-0", content: "计划 B", status: "in_progress")])
        #expect(state.reconcile(with: positionalB) == true)
        #expect(state.isExpanded(for: positionalB) == true)

        // Empty-plan / session reset clears manual override.
        state.toggle(for: positionalB)
        #expect(state.isExpanded(for: positionalB) == false)
        state.reset()
        #expect(state.isExpanded(for: positionalB) == true)
    }

    @Test("HCToolActivityDescriber maps TaskCreate/TaskUpdate/TaskList/TaskGet/TodoWrite to plan labels and category")
    func toolDescriberMapsPlanTools() {
        #expect(HCToolActivityDescriber.toolDisplayTitle(for: "TodoWrite") == "更新计划")
        #expect(HCToolActivityDescriber.toolDisplayTitle(for: "TaskCreate") == "添加任务")
        #expect(HCToolActivityDescriber.toolDisplayTitle(for: "TaskUpdate") == "更新计划")
        #expect(HCToolActivityDescriber.toolDisplayTitle(for: "TaskList") == "查看计划")
        #expect(HCToolActivityDescriber.toolDisplayTitle(for: "TaskGet") == "查看计划")
        #expect(HCToolActivityDescriber.toolDisplayTitle(for: "Bash") == nil)

        let steps = [
            StreamingStep(id: "1", kind: .tool, at: 1, status: .done, toolName: "TaskCreate"),
            StreamingStep(id: "2", kind: .tool, at: 2, status: .done, toolName: "TaskUpdate"),
            StreamingStep(id: "3", kind: .tool, at: 3, status: .done, toolName: "TaskList"),
            StreamingStep(id: "4", kind: .tool, at: 4, status: .done, toolName: "TaskGet"),
            StreamingStep(id: "5", kind: .tool, at: 5, status: .done, toolName: "TodoWrite"),
        ]
        #expect(HCToolActivityDescriber.describe(steps) == "更新计划 5 次")
    }

    @Test("SceneSession.activeTodos backfills settled TaskCreate/TaskUpdate steps after turn finishes")
    func sceneSessionActiveTodosBackfillsTaskSteps() throws {
        let suiteName = "hc.test.scene-todos.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let env = AppEnvironment(keychain: InMemoryCredentialStore(), userDefaults: defaults, enableWebSocket: false)
        let (_, account) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://claw.example.com",
            username: "tester"
        )
        let scene = env.makeSceneSession()
        scene.selectedWorkspaceJid = "web:w1"
        scene.selectedSessionId = "s1"
        let key = SessionAddress.runtimeJid(workspaceJid: "web:w1", sessionId: "s1")

        let settledSteps = [
            StreamingStep(
                id: "tc-1",
                kind: .tool,
                at: 1,
                status: .done,
                toolUseId: "tc-1",
                toolInput: #"{"subject":"升级计划卡"}"#,
                toolName: "TaskCreate",
                resultPreview: "Task #1 created successfully"
            ),
            StreamingStep(
                id: "tu-1",
                kind: .tool,
                at: 2,
                status: .done,
                toolUseId: "tu-1",
                toolInput: #"{"taskId":"1","status":"completed"}"#,
                toolName: "TaskUpdate"
            ),
        ]
        account.store.messagesBySessionKey[key] = [
            ChatMessage(
                id: "m1",
                chatJid: key,
                sender: "assistant",
                senderName: "HappyClaw",
                content: "建立计划",
                timestamp: "2026-12-26T08:00:00Z",
                isFromMe: true,
                steps: [settledSteps[0]]
            ),
            ChatMessage(
                id: "m2",
                chatJid: key,
                sender: "assistant",
                senderName: "HappyClaw",
                content: "已完成",
                timestamp: "2026-12-26T08:00:05Z",
                isFromMe: true,
                steps: [settledSteps[1]]
            ),
        ]

        #expect(scene.activeTodos == [
            TodoItem(id: "1", content: "升级计划卡", status: "completed")
        ])
        #expect(account.store.activeTodos.isEmpty) // store has no selection; scene owns selection.
    }

    // MARK: - 4. Composer IME Clear Edge Case

    @Test("HCComposerIMEPolicy clears lingering empty-string markedText after send while preserving live composition")
    func composerIMEClearBoundary() {
        // After send clears boundText to "", even if fieldText is already "" with a lingering
        // zero-length markedTextRange, unmarkText must still run.
        #expect(
            HCComposerIMEPolicy.externalUpdate(
                boundText: "",
                fieldText: "",
                lastSyncedText: "你好",
                hasMarkedText: true
            ) == .apply(discardComposition: true)
        )
        // Normal fresh empty field with no prior synced text stays .keep.
        #expect(
            HCComposerIMEPolicy.externalUpdate(
                boundText: "",
                fieldText: "",
                lastSyncedText: "",
                hasMarkedText: true
            ) == .keep
        )
        // Live CJK composition running ahead of binding must NOT be disrupted.
        #expect(
            HCComposerIMEPolicy.externalUpdate(
                boundText: "你好",
                fieldText: "你好shijie",
                lastSyncedText: "你好",
                hasMarkedText: true
            ) == .keep
        )
    }
}
