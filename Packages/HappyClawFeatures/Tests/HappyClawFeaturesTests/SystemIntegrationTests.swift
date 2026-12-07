import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct SystemTestCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}
@MainActor
struct SystemIntegrationStoreTests {
    private func makeStore() -> AppStore {
        let defaults = UserDefaults(suiteName: "b4-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        return AppStore(keychain: SystemTestCredentials(), userDefaults: defaults,
                        cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false)
    }
    @Test func demoWindowExpandsOnlyTheSelectedWorkspaceUntilToggled() async throws {
        let owner = makeStore().enteringDemoMode()
        let window = owner.makeWindowStore()
        await window.seedWindowSelectionIfNeeded()

        let home = try #require(window.selectedWorkspaceJid)
        let project = try #require(window.workspaces.first { $0.jid != home })
        #expect(window.expandedWorkspaces == [home])
        #expect(owner.isWorkspaceExpanded(project.jid))

        window.toggleWorkspaceExpanded(project.jid)
        #expect(window.expandedWorkspaces == [home, project.jid])
        #expect(window.selectedWorkspaceJid == home)
    }

    @Test func windowsShareModelsButKeepSelectionDraftAndInspectorIndependent() async {
        let owner = makeStore().enteringDemoMode()
        let a = owner.makeWindowStore(); let b = owner.makeWindowStore()
        let ws = owner.workspaces[0]
        let session = owner.sessionsByWorkspace[ws.jid]![0]
        await a.selectSession(workspaceJid: ws.jid, sessionId: session.id)
        a.composerText = "窗口 A 草稿"; a.inspectorPresented = true
        #expect(b.selectedSessionId == nil)
        #expect(b.composerText.isEmpty)
        #expect(!b.inspectorPresented)
        await b.selectSession(workspaceJid: ws.jid, sessionId: session.id)
        b.composerText = "窗口 B 草稿"
        #expect(a.composerText == "窗口 A 草稿")
        a.sessionsByWorkspace[ws.jid] = []
        #expect(b.sessionsByWorkspace[ws.jid]?.isEmpty == true)
        #expect(owner.sessionsByWorkspace[ws.jid]?.isEmpty == true)
        let previous = a.systemIdentityGeneration
        await owner.signOut()
        #expect(!a.isCurrentGeneration(previous))
        #expect(b.connectionState == .signedOut)
        // The scenes are rebuilt for the replacement session and start without the old drafts.
        let next = owner.currentOwner
        #expect(next !== owner)
        let (c, d) = (next.makeWindowStore(), next.makeWindowStore())
        #expect(c.composerText.isEmpty && d.composerText.isEmpty)
    }
    @Test func routeStagesDraftWithoutSendingAndRefusesToOverwrite() async {
        let store = makeStore().enteringDemoMode()
        store.composerText = ""
        let workspace = store.workspaces[0]
        let before = store.messagesBySessionKey
        #expect(await store.performSystemRoute(.newTask(workspace: workspace.jid, prompt: "来自链接", newSession: true)))
        #expect(store.composerText == "来自链接")
        #expect(store.messagesBySessionKey.values.reduce(0) { $0 + $1.count } == before.values.reduce(0) { $0 + $1.count })
        #expect(!(await store.performSystemRoute(.newTask(workspace: workspace.jid, prompt: "覆盖", newSession: true))))
        #expect(store.composerText == "来自链接")
        #expect(await store.performSystemRoute(.pending))
        expectInboxOpened(store)
    }
    @Test func signedOutRouteIsRetainedForLoginAndInvalidSessionIsVisible() async {
        let store = makeStore()
        #expect(!(await store.performSystemRoute(.pending)))
        #expect(store.pendingSystemRoute == .pending)
        let demo = store.enteringDemoMode()
        await demo.consumePendingSystemRoute()
        expectInboxOpened(demo)
        let workspace = demo.workspaces[0]
        #expect(!(await demo.performSystemRoute(.session(workspace: workspace.jid, id: "deleted"))))
        #expect(demo.platformToast == "会话不存在或已删除")
        #expect(demo.systemSnapshot.updatedAt == .distantPast)
        #expect(demo.systemSnapshot.recent.count <= 5)
    }
    @Test func liveActivityRetainsRunIdentityAndFailureAfterTerminalEvent() {
        let store = makeStore().enteringDemoMode()
        let workspace = store.workspaces[0]
        let session = store.sessionsByWorkspace[workspace.jid]![0]
        let key = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: session.id)
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-b4"))
        let active = store.systemActivityStates.first { $0.key == key }!
        #expect(active.running)
        #expect(active.runID.hasSuffix(":run-b4"))
        #expect(active.startedAt != nil)
        store.handleSocketEvent(.agentError(chatJid: key, message: "执行失败"))
        let finished = store.systemActivityStates.first { $0.key == key }!
        #expect(!finished.running)
        #expect(finished.failed)
        #expect(finished.runID == active.runID)
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-next"))
        #expect(store.systemActivityStates.first { $0.key == key }?.failed == false)
    }
    @Test func concurrentWindowSendPreservesItsOwnDraft() async {
        let store = makeStore().enteringDemoMode()
        let window = store.makeWindowStore()
        await window.seedWindowSelectionIfNeeded()
        window.composerText = "另一个窗口的草稿"
        window.sendingSessionKeys.insert(window.activeSessionKey!)
        #expect(!(await window.sendCurrentDraft()))
        #expect(window.composerText == "另一个窗口的草稿")
    }
    @Test func shortcutWithoutNewSessionKeepsTheSelectedConversation() async {
        let store = makeStore().enteringDemoMode()
        let workspace = store.workspaces[0]
        let second = SessionInfo(id: "chosen", name: "当前会话", status: "idle", createdAt: "")
        store.sessionsByWorkspace[workspace.jid, default: []].append(second)
        await store.selectSession(workspaceJid: workspace.jid, sessionId: second.id)
        store.composerText = ""
        #expect(await store.performSystemRoute(.newTask(workspace: workspace.jid, prompt: "复用当前会话", newSession: false)))
        #expect(store.selectedSessionId == second.id)
        #expect(store.composerText == "复用当前会话")
    }
    @Test func completedClearCommandIsSubmittedInsteadOfReapplied() {
        let store = makeStore().enteringDemoMode()
        store.composerText = "/cl"
        let choices = ComposerAutocompleteOverlay.choices(trigger: ComposerAutocompleteTrigger.detect(in: store.composerText), store: store)
        #expect(choices.first?.replacement == "/clear")
        store.composerText = "/clear"
        #expect(ComposerAutocompleteOverlay.choices(trigger: ComposerAutocompleteTrigger.detect(in: store.composerText), store: store).isEmpty)
    }

    @Test func fleetLiveActivityStateAggregatesSessionsWorkItemsAndUnreadCompletions() async throws {
        let store = makeStore().enteringDemoMode()
        let workspace = try #require(store.workspaces.first)
        let s1 = SessionInfo(id: "fleet-s1", name: "灵动岛重构", status: "idle", createdAt: "")
        let s2 = SessionInfo(id: "fleet-s2", name: "接口排查", status: "idle", createdAt: "")
        store.workspaces = [workspace]
        store.sessionsByWorkspace = [workspace.jid: [s1, s2]]

        let key1 = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: s1.id)
        let key2 = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: s2.id)

        // Customize assistant icon + accent and verify avatarLook propagates into fleet snapshot.
        store.appearance.assistantIconStyle = .persona
        store.appearance.brandAccentPreset = .emerald

        // Session 1 starts running with active Todo progress, Session 2 starts and completes -> unread done!
        store.handleSocketEvent(.runStarted(chatJid: key1, runId: "r-1"))
        var reducer1 = store.reducerBySessionKey[key1] ?? StreamTurnReducer()
        reducer1.apply(StreamEventPayload(
            eventType: "todo_update",
            todos: [
                TodoItem(id: "t1", content: "写模型", status: "completed"),
                TodoItem(id: "t2", content: "写视图", status: "in_progress")
            ]
        ))
        store.reducerBySessionKey[key1] = reducer1

        store.handleSocketEvent(.runStarted(chatJid: key2, runId: "r-2"))
        store.handleSocketEvent(.runFinished(chatJid: key2, runId: "r-2"))

        let now = Date()
        let iso = ISO8601DateFormatter()
        let recentA = iso.string(from: now.addingTimeInterval(-120))
        let recentB = iso.string(from: now.addingTimeInterval(-60))

        // Add a delegated work item awaiting approval and one ready.
        store.workspaceWorkItemsByJid[workspace.jid] = [
            WorkItem(
                id: "wi-approve",
                title: "发布 TestFlight",
                status: "open",
                summary: "确认上传构建",
                updatedAt: recentA,
                workspaceJid: workspace.jid,
                agentId: "agent-rel",
                stage: "approval",
                origin: "delegated",
                seq: 1
            ),
            WorkItem(
                id: "wi-ready",
                title: "生成变更说明",
                status: "open",
                summary: "已完成",
                updatedAt: recentB,
                workspaceJid: workspace.jid,
                agentId: "agent-doc",
                stage: "ready",
                origin: "delegated",
                seq: 2
            )
        ]

        let fleet = store.fleetLiveActivityState(now: now)
        #expect(fleet.needsYou == 1)
        #expect(fleet.working == 1)
        #expect(fleet.done == 2)
        #expect(fleet.failed == 0)
        #expect(fleet.phase == .needsYou)
        #expect(fleet.avatarLook.iconStyle == .persona)
        #expect(fleet.avatarLook.accentPreset == .emerald)
        #expect(fleet.items.first?.id == "workitem:wi-approve")
        #expect(fleet.items.first?.kind == .approval)
        let runningRow = try #require(fleet.items.first(where: { $0.id == key1 }))
        #expect(runningRow.progress == HCFleetProgress(done: 1, total: 2))

        // Opening session 2 marks its completion as read and removes it from green `done` count.
        await store.selectSession(workspaceJid: workspace.jid, sessionId: s2.id)
        let afterReading = store.fleetLiveActivityState(now: now)
        #expect(afterReading.done == 1)

        // Replacing the session leaves no unread completions or failures behind.
        let next = try #require(store.environment.replaceSession(ending: store.session, reason: .switch(revokeSession: true)))
        #expect(next.fleetLiveActivityState(now: now).showsNothing)
    }

    @Test func fleetLiveActivityExcludesRecoveredToolErrorsAndExpiresRealRunFailures() async throws {
        let store = makeStore().enteringDemoMode()
        let workspace = try #require(store.workspaces.first)
        let sRecovered = SessionInfo(id: "fleet-recovered", name: "重试成功会话", status: "idle", createdAt: "")
        let sFailed = SessionInfo(id: "fleet-failed", name: "失败会话", status: "idle", createdAt: "")
        store.workspaces = [workspace]
        store.sessionsByWorkspace = [workspace.jid: [sRecovered, sFailed]]

        let keyRecovered = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: sRecovered.id)
        let keyFailed = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: sFailed.id)

        // A session whose tool step returned an error mid-turn, then recovered and finished cleanly,
        // must count as `done` rather than `failed`.
        store.handleSocketEvent(.runStarted(chatJid: keyRecovered, runId: "r-ok"))
        var recoveredReducer = store.reducerBySessionKey[keyRecovered] ?? StreamTurnReducer()
        recoveredReducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "tool-1", toolName: "Bash"))
        recoveredReducer.apply(StreamEventPayload(eventType: "tool_result", toolUseId: "tool-1", isError: true))
        #expect(recoveredReducer.steps.contains { $0.status == .error })
        store.reducerBySessionKey[keyRecovered] = recoveredReducer
        store.handleSocketEvent(.runFinished(chatJid: keyRecovered, runId: "r-ok"))

        let afterRecovered = store.fleetLiveActivityState()
        #expect(afterRecovered.failed == 0)
        #expect(afterRecovered.done == 1)

        // A genuine terminal `.agentError` counts as `failed`, expires after the 30-min window,
        // and clears immediately when the user opens the session.
        store.handleSocketEvent(.runStarted(chatJid: keyFailed, runId: "r-err"))
        store.handleSocketEvent(.agentError(chatJid: keyFailed, message: "连接断开"))

        let now = Date()
        let withFailure = store.fleetLiveActivityState(now: now)
        #expect(withFailure.failed == 1)
        #expect(withFailure.items.contains { $0.id == keyFailed && $0.kind == .failed })

        // Past the recent-failure window, stale errors automatically drop from the island.
        let expired = store.fleetLiveActivityState(
            now: now.addingTimeInterval(AppStore.fleetRecentFailureWindowSeconds + 60)
        )
        #expect(expired.failed == 0)

        // Opening the failed session acknowledges it for the Fleet island WITHOUT erasing run-failure state.
        await store.selectSession(workspaceJid: workspace.jid, sessionId: sFailed.id)
        let afterViewing = store.fleetLiveActivityState(now: now)
        #expect(afterViewing.failed == 0)
        let failedActivityState = try #require(store.systemActivityStates.first { $0.key == keyFailed })
        #expect(failedActivityState.failed == true)
        #expect(failedActivityState.failureAcknowledged == true)

        // A brand-new failure on that session re-surfaces in the Fleet island.
        store.handleSocketEvent(.agentError(chatJid: keyFailed, message: "再次断连"))
        let afterSecondFailure = store.fleetLiveActivityState(now: Date())
        #expect(afterSecondFailure.failed == 1)
    }

    @Test func delegatedWorkItemsAcknowledgeCleanlyAndStayDeterministicWithoutUpdatedAt() async throws {
        let store = makeStore().enteringDemoMode()
        let workspace = try #require(store.workspaces.first)
        let failSession = SessionInfo(id: "agent-fail", name: "失败委托会话", status: "idle", createdAt: "")
        store.workspaces = [workspace]
        store.sessionsByWorkspace = [workspace.jid: [failSession]]

        let now = Date()
        let iso = ISO8601DateFormatter()
        let t1 = iso.string(from: now.addingTimeInterval(-90))
        let t2 = iso.string(from: now.addingTimeInterval(30))

        // Ready work item with missing `updatedAt` + failed work item linked to `agent-fail`.
        store.workspaceWorkItemsByJid[workspace.jid] = [
            WorkItem(
                id: "wi-ready-nil",
                title: "缺少时间戳的完成任务",
                status: "open",
                summary: "已完成",
                updatedAt: nil,
                workspaceJid: workspace.jid,
                agentId: "agent-ready",
                stage: "ready",
                origin: "delegated",
                seq: 1
            ),
            WorkItem(
                id: "wi-fail",
                title: "后台部署失败",
                status: "open",
                summary: "退出码 1",
                updatedAt: t1,
                workspaceJid: workspace.jid,
                agentId: failSession.id,
                stage: "failed",
                origin: "delegated",
                seq: 2
            )
        ]

        // `systemActivityStates` must be strictly deterministic across back-to-back reads (never calling Date()).
        let snapshotA = store.systemActivityStates
        try await Task.sleep(for: .milliseconds(15))
        let snapshotB = store.systemActivityStates
        #expect(snapshotA == snapshotB)

        let initialFleet = store.fleetLiveActivityState(now: now)
        #expect(initialFleet.done == 1)
        #expect(initialFleet.failed == 1)

        // Loading the ready work item acknowledges its completion for the Fleet island.
        await store.loadWorkItem(id: "wi-ready-nil")
        let afterLoad = store.fleetLiveActivityState(now: now)
        #expect(afterLoad.done == 0)
        #expect(afterLoad.failed == 1)

        // Opening the associated session acknowledges the delegated failure.
        await store.selectSession(workspaceJid: workspace.jid, sessionId: failSession.id)
        let afterOpenSession = store.fleetLiveActivityState(now: now)
        #expect(afterOpenSession.failed == 0)

        // A newer failure timestamp on the same work item re-surfaces it cleanly.
        store.workspaceWorkItemsByJid[workspace.jid] = [
            WorkItem(
                id: "wi-fail",
                title: "后台部署再次失败",
                status: "open",
                summary: "超时",
                updatedAt: t2,
                workspaceJid: workspace.jid,
                agentId: failSession.id,
                stage: "failed",
                origin: "delegated",
                seq: 2
            )
        ]
        let afterNewFailure = store.fleetLiveActivityState(now: now.addingTimeInterval(40))
        #expect(afterNewFailure.failed == 1)
    }

    @Test func currentlyViewedSessionSkipsUnreadCompletionAndOmitsUnrenderedWorkingDetail() async throws {
        let store = makeStore().enteringDemoMode()
        let workspace = try #require(store.workspaces.first)
        let viewedSession = SessionInfo(id: "viewed-1", name: "当前查看会话", status: "idle", createdAt: "")
        let backgroundSession = SessionInfo(id: "bg-2", name: "后台会话", status: "idle", createdAt: "")
        store.workspaces = [workspace]
        store.sessionsByWorkspace = [workspace.jid: [viewedSession, backgroundSession]]

        let viewedKey = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: viewedSession.id)
        let bgKey = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: backgroundSession.id)

        // User is actively viewing `viewedSession` in the chat tab.
        await store.selectSession(workspaceJid: workspace.jid, sessionId: viewedSession.id, switchToChat: true)
        #expect(store.activeSessionKey == viewedKey)
        #expect(store.selectedTab == .chat)

        // While running a plain tool without todos, `detail` stays empty to avoid redundant ActivityKit updates.
        store.handleSocketEvent(.runStarted(chatJid: viewedKey, runId: "r-viewed"))
        var reducer = store.reducerBySessionKey[viewedKey] ?? StreamTurnReducer()
        reducer.apply(StreamEventPayload(
            eventType: "tool_use_start",
            toolUseId: "t-bash",
            toolInput: #"{"command":"ls -la"}"#,
            toolName: "Bash"
        ))
        store.reducerBySessionKey[viewedKey] = reducer
        let activeEntry = try #require(store.systemActivityStates.first { $0.key == viewedKey })
        #expect(activeEntry.running == true)
        #expect(activeEntry.detail.isEmpty)

        // Finishing the currently viewed session does NOT add an unread green `done` count.
        store.handleSocketEvent(.runFinished(chatJid: viewedKey, runId: "r-viewed"))
        #expect(store.fleetLiveActivityState().done == 0)

        // Finishing an unviewed background session DOES add an unread completion and exposes an expiration interval.
        store.handleSocketEvent(.runStarted(chatJid: bgKey, runId: "r-bg"))
        store.handleSocketEvent(.runFinished(chatJid: bgKey, runId: "r-bg"))
        let afterBgDone = store.fleetLiveActivityState()
        #expect(afterBgDone.done == 1)
        let nextExpiry = try #require(store.nextFleetExpirationInterval())
        #expect(nextExpiry > 0 && nextExpiry <= AppStore.fleetRecentCompletionWindowSeconds)
    }

    @Test func liveActivitiesDefaultOnMigratesLegacyV1AndPreservesExplicitOptOut() throws {
        let suiteName = "b4-live-activities-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)

        // Fresh install defaults to enabled without eagerly writing defaults during init.
        let freshStore = AppStore(
            keychain: SystemTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        #expect(freshStore.liveActivitiesEnabled == true)
        #expect(defaults.object(forKey: AppStore.liveActivitiesEnabledKey) == nil)

        // Legacy v1 false (auto-persisted by prior builds) migrates to default-on until user opts out.
        defaults.set(false, forKey: "happyclaw.live_activities.v1")
        let upgradedStore = AppStore(
            keychain: SystemTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        #expect(upgradedStore.liveActivitiesEnabled == true)
        #expect(defaults.object(forKey: AppStore.liveActivitiesEnabledKey) == nil)

        // Child window store inherits shared state without overwriting UserDefaults or clobbering owner.
        let childWindow = upgradedStore.makeWindowStore()
        #expect(childWindow.liveActivitiesEnabled == true)
        #expect(defaults.object(forKey: AppStore.liveActivitiesEnabledKey) == nil)

        // Explicit user opt-out persists across relaunch and propagates across windows.
        upgradedStore.liveActivitiesEnabled = false
        #expect(childWindow.liveActivitiesEnabled == false)
        #expect(defaults.object(forKey: AppStore.liveActivitiesEnabledKey) as? Bool == false)

        let relaunchedStore = AppStore(
            keychain: SystemTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        #expect(relaunchedStore.liveActivitiesEnabled == false)
        let relaunchedChild = relaunchedStore.makeWindowStore()
        #expect(relaunchedChild.liveActivitiesEnabled == false)
    }

}

private actor RouteGate {
    var waiting: CheckedContinuation<Void, Never>?
    var started = false
    func suspend() async { started = true; await withCheckedContinuation { waiting = $0 } }
    func release() { waiting?.resume(); waiting = nil }
}
private final class RouteProtocol: URLProtocol, @unchecked Sendable {
    static let gate = RouteGate()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Task { @Sendable [self, request = request] in
            if request.url?.path.hasSuffix("/sessions") == true || request.url?.path.hasSuffix("/agents") == true { await RouteProtocol.gate.suspend() }
            let body = Data(#"{"session":{"id":"created","name":"新会话","status":"idle","created_at":""}}"#.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type":"application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
@MainActor
struct SystemRouteGenerationTests {
    @Test func newTaskReturningAfterLogoutCannotWriteIntoNextIdentity() async {
        let defaults = UserDefaults(suiteName: "b4-route-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [RouteProtocol.self]
        let store = AppStore(keychain: SystemTestCredentials(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), urlSession: URLSession(configuration: config),
                             autoRestore: false, enableWebSocket: false)
        store.connectionState = .connected(demo: false)
        store.workspaces = HappyClawFixtures.workspaces
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://route.example")!, session: store.urlSession)
        let workspace = store.workspaces[0].jid
        // New-session deep links now stop at confirmation. Exercise a late existing-session lookup instead.
        let task = Task { await store.performSystemRoute(.newTask(workspace: workspace, prompt: "过期任务", newSession: false)) }
        for _ in 0..<500 {
            if await RouteProtocol.gate.started { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(await RouteProtocol.gate.started)
        let next = store.environment.replaceSession(ending: store.session, reason: .switch(revokeSession: true))
        #expect(next != nil)
        next?.connectionState = .connected(demo: true)
        next?.composerText = "新身份草稿"
        await RouteProtocol.gate.release()
        #expect(!(await task.value))
        #expect(next?.composerText == "新身份草稿")
        #expect(next?.selectedSessionId == nil)
        #expect(next?.sessionsByWorkspace.isEmpty == true)
    }

    @Test func apnsPushCenterRecognizesCocoaCode3000AndEntitlementErrorsAcrossLocales() async throws {
        let suiteName = "hc-apns-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Locale-independent NSCocoaErrorDomain code 3000 (missing aps-environment entitlement)
        let cocoa3000 = NSError(
            domain: NSCocoaErrorDomain,
            code: 3000,
            userInfo: [NSLocalizedDescriptionKey: "未找到有效的权利字符串"]
        )
        #expect(APNsPushCenter.isMissingEntitlementError(cocoa3000))

        // Fallback matching via debug description or localized description
        let debugFallback = NSError(
            domain: "CustomPushDomain",
            code: -1,
            userInfo: [
                NSLocalizedDescriptionKey: "Registration failed",
                NSDebugDescriptionErrorKey: "no valid “aps-environment” entitlement string found for application"
            ]
        )
        #expect(APNsPushCenter.isMissingEntitlementError(debugFallback))

        // Unrelated transient network error must not be misclassified as missing entitlement
        let transientError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNotConnectedToInternet,
            userInfo: [NSLocalizedDescriptionKey: "似乎已断开与互联网的连接。"]
        )
        #expect(!APNsPushCenter.isMissingEntitlementError(transientError))

        let capableCenter = APNsPushCenter(
            userDefaults: defaults,
            infoDictionaryProvider: { ["HappyClawAPNsEnabled": "YES"] }
        )
        #expect(capableCenter.isBuildPushCapable)
        capableCenter.handleRegistrationError(cocoa3000)
        #expect(capableCenter.lastRegistrationMessage == APNsPushCenter.missingEntitlementMessage)

        capableCenter.handleRegistrationError(transientError)
        #expect(capableCenter.lastRegistrationMessage == "APNs 注册未完成：似乎已断开与互联网的连接。")

        capableCenter.handleRegisteredDeviceToken(Data([0xde, 0xad, 0xbe, 0xef, 0x01, 0x23, 0x45, 0x67]))
        #expect(capableCenter.deviceTokenHex == "deadbeef01234567")

        let disabledCenter = APNsPushCenter(
            userDefaults: defaults,
            infoDictionaryProvider: { ["HappyClawAPNsEnabled": "NO"] }
        )
        #expect(!disabledCenter.isBuildPushCapable)
        #expect(disabledCenter.deviceTokenHex == "deadbeef01234567")
        #expect(!(await disabledCenter.requestAuthorizationAndRegister()))
        #expect(disabledCenter.lastRegistrationMessage == APNsPushCenter.missingEntitlementMessage)
    }
}

/// 收件箱的落点随平台不同：iOS / iPadOS 在对话页内打开（不切标签页），macOS 是平台侧栏里的一项。
@MainActor
private func expectInboxOpened(_ store: AppStore, sourceLocation: SourceLocation = #_sourceLocation) {
    if AppStore.chatHostsInbox {
        #expect(store.selectedTab == .chat, sourceLocation: sourceLocation)
        #expect(store.chatInboxPresented, sourceLocation: sourceLocation)
    } else {
        #expect(store.selectedTab == .platform, sourceLocation: sourceLocation)
        #expect(store.selectedPlatformDestination == .inbox, sourceLocation: sourceLocation)
        #expect(store.platformPath.isEmpty, sourceLocation: sourceLocation)
    }
}
