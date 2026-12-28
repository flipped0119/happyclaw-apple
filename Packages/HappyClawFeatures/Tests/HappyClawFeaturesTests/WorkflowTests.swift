import Foundation
import HappyClawCore
import HappyClawDemo
import HappyClawKit
import Testing
import os
@testable import HappyClawFeatures

@MainActor
private final class WorkItemHold {
    var release: CheckedContinuation<Void, Never>?
}

private final class WorkflowCredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}
@Suite("Batch 2 workflows")
@MainActor
struct WorkflowTests {
    private let transport = StubHTTPTransport()

    func makeStore() -> AppStore {
        let defaults = TestDefaults.suite(named: "b2-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(keychain: WorkflowCredentials(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("b2-\(UUID())"), autoRestore: false, enableWebSocket: false)
        store.activateIdentity(serverURL: "https://a.example", username: "alice")
        store.currentUser = UserPublic(id: "alice", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://a.example")!, sessionToken: "a")
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:w"; store.selectedSessionId = "s"
        return store
    }
    @Test func socketStateIsScopedAndSnapshotClearsWaits() {
        let store = makeStore(); let key = store.activeSessionKey!
        store.handleSocketEvent(.usageLimitWait(UsageLimitWait(chatJid: "web:w", agentId: "s", resumeAt: "later")))
        store.handleSocketEvent(.contextUsage(chatJid: key, usage: ContextUsage(percentage: 45)))
        store.handleSocketEvent(.contextUsage(chatJid: "web:w#agent:other", usage: ContextUsage(percentage: 80)))
        #expect(store.activeContextUsage?.percentage == 45)
        #expect(store.usageLimitWaits[key] != nil)
        store.handleSocketEvent(.usageLimitWait(UsageLimitWait(chatJid: "web:w", agentId: "s", resumeAt: nil)))
        #expect(store.usageLimitWaits[key] == nil)
        store.handleSocketEvent(.usageLimitWait(UsageLimitWait(chatJid: "web:w", agentId: "s", resumeAt: "later")))
        store.sessionsByWorkspace["web:w"] = [SessionInfo(id: "s", name: "会话", status: "running", createdAt: "")]
        store.handleSocketEvent(.runnerState(chatJid: key, state: "running"))
        #expect(store.inboxItems.contains { $0.kind == .running })
        store.handleSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: []))
        #expect(store.usageLimitWaits.isEmpty)
        #expect(!store.inboxItems.contains { $0.kind == .running })
    }
    @Test func automationAndWorkItemEventsUpdateDetails() {
        let store = makeStore()
        store.sharedData.automationsStore.replaceItems([AutomationItem(id: "a", name: "检查")])
        store.handleSocketEvent(.automationRunUpdated(id: "a", run: AutomationRunRecord(id: "r", status: "running")))
        store.handleSocketEvent(.automationRunUpdated(id: "a", run: AutomationRunRecord(id: "r", status: "failed", summary: "外部错误")))
        #expect(store.sharedData.automationsStore.runsByID["a"]?.count == 1)
        #expect(store.pendingInboxCount == 1)
        var work = WorkItem(id: "w", title: "审批", status: "open"); work.stage = "approval"
        store.handleSocketEvent(.workItemUpdated(work))
        #expect(store.pendingInboxCount == 2)
        let ended = WorkItem(id: "w", title: "审批", status: "ended")
        store.handleSocketEvent(.workItemUpdated(ended))
        #expect(store.sharedData.workItemsStore.needsMeItems.isEmpty)
        #expect(store.sharedData.workItemsStore.allItems.map(\.id) == ["w"])
        #expect(store.sharedData.workItemsStore.detailsByID["w"]?.isEnded == true)
        #expect(store.pendingInboxCount == 1)
        store.handleSocketEvent(.automationChanged(id: "a", deleted: true))
        #expect(store.pendingInboxCount == 0)
        #expect(store.sharedData.automationsStore.runsByID["a"] == nil)
    }
    @Test("Old account workflow responses never write into a new identity", arguments: ["runs", "delete"])
    func staleWrites(action: String) async {
        let store = makeStore()
        let start = AsyncStream.makeStream(of: Void.self); let release = AsyncStream.makeStream(of: Void.self)
        transport.statusBodyHandler = { _ in
            start.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"automation":{"id":"old","name":"旧任务"},"runs":[{"id":"old-run","status":"failed"}],"item":{"id":"old","title":"旧内容","content":"旧内容","kind":"fact","revision":2,"status":"ended"},"versions":[],"success":true}"#)
        }
        let message = ChatMessage(id: "old-message", chatJid: "web:w#agent:s", sender: "alice", senderName: "Alice", content: "旧", timestamp: "today", isFromMe: false)
        let operation = Task {
            switch action {
            case "runs": await store.sharedData.automationsStore.loadRuns(id: "old", access: AutomationAccess(store: store))
            default: await store.deleteMessage(message)
            }
        }
        for await _ in start.stream { break }
        store.enterDemoMode()
        let automations = store.sharedData.automationsStore.items; let workItems = store.sharedData.workItemsStore.items
        release.continuation.yield(())
        await operation.value
        #expect(store.sharedData.automationsStore.items == automations)
        #expect(store.sharedData.workItemsStore.items == workItems)
        #expect(store.sharedData.automationsStore.runsByID["old"] == nil)
        #expect(store.domainErrors.isEmpty)
        #expect(store.workflowBusyKeys.isEmpty)
    }
    @Test func demoWorkflowsAreUsableWithoutNetwork() async throws {
        let store = makeStore(); store.enterDemoMode()
        let ledger = store.sharedData.automationsStore
        let access = AutomationAccess(store: store)
        let item = try #require(ledger.items.first)
        await ledger.loadRuns(id: item.id, access: access)
        #expect(ledger.runsByID[item.id]?.isEmpty == false)
        await ledger.markFailuresRead(id: item.id, access: access)
        #expect(ledger.runsByID[item.id]?.filter { $0.isFailure }.allSatisfy { $0.readAt != nil } == true)
        await ledger.runNow(item, access: access)
        #expect(ledger.runsByID[item.id]?.first?.status == "succeeded")
    }
    @Test func workActionsAndMessageDeletionExposeFailures() async {
        let store = makeStore()
        let account = AccountSession(transports: store.transports, store: store)
        let work = WorkItem(id: "work", title: "任务", status: "open")
        account.workItemsStore.applyOverview([work])
        let key = store.activeSessionKey!
        let message = ChatMessage(id: "m", chatJid: key, sender: "alice", senderName: "Alice", content: "内容", timestamp: "today", isFromMe: false)
        store.messagesBySessionKey[key] = [message]
        transport.statusBodyHandler = { _ in (403, #"{"error":"没有权限"}"#) }
        await account.actOnWorkItem(work, approve: true)
        #expect(account.workItemsStore.items == [work])
        #expect(account.workItemsStore.detailErrors[work.id]?.contains("没有权限") == true)
        #expect(account.workItemsStore.busyItemIDs.isEmpty)
        await store.deleteMessage(message)
        #expect(store.messagesBySessionKey[key] == [message])
        #expect(store.chatError != nil)
        transport.statusBodyHandler = { _ in (200, #"{"success":true}"#) }
        await store.deleteMessage(message)
        #expect(store.messagesBySessionKey[key]?.isEmpty == true)
        transport.statusBodyHandler = nil
    }
    @Test func listStopReachesKnownWorkItemsOnly() async {
        let store = makeStore()
        let account = AccountSession(transports: store.transports, store: store)
        transport.statusBodyHandler = { request in
            guard request.httpMethod == "POST" else { return (200, #"{"items":[]}"#) }
            return (200, #"{"item":{"id":"work","title":"任务","status":"ended","stage":"stopped"}}"#)
        }
        // Unknown to the store (a stale row): nothing is sent.
        #expect(await account.stopWorkItem(id: "missing") == .unknown)
        var known = WorkItem(id: "work", title: "任务", status: "open")
        known.stage = "working"
        account.workItemsStore.merge(known)
        #expect(await account.stopWorkItem(id: "work") == .stopped)
        #expect(account.workItemsStore.item(id: "work")?.stage == "stopped")
        #expect(account.workItemsStore.busyItemIDs.isEmpty)
        #expect(store.platformToast == nil)
        transport.statusBodyHandler = nil
    }
    @Test func listStopFailureShowsToastAndKeepsTheTask() async {
        let store = makeStore()
        let account = AccountSession(transports: store.transports, store: store)
        let posts = OSAllocatedUnfairLock(initialState: 0)
        transport.statusBodyHandler = { request in
            guard request.httpMethod == "POST" else { return (200, #"{"items":[]}"#) }
            posts.withLock { $0 += 1 }
            return (500, #"{"error":"worker busy"}"#)
        }
        var known = WorkItem(id: "work", title: "任务", status: "open")
        known.stage = "working"
        account.workItemsStore.merge(known)
        let outcome = await account.stopWorkItem(id: "work")
        guard case .failed = outcome else {
            Issue.record("expected a failed stop, got \(outcome)")
            return
        }
        #expect(posts.withLock { $0 } == 1)
        // Nothing was changed before the answer, so the task still reads as running.
        #expect(account.workItemsStore.item(id: "work")?.stage == "working")
        #expect(account.workItemsStore.busyItemIDs.isEmpty)
        await account.stopWorkItemFromList(id: "work")
        #expect(store.platformToast?.hasPrefix("停止任务失败") == true)
        #expect(account.workItemsStore.item(id: "work")?.stage == "working")
        // A stale row (item unknown) also tells the person instead of failing silently.
        store.platformToast = nil
        await account.stopWorkItemFromList(id: "missing")
        #expect(store.platformToast?.hasPrefix("停止任务失败") == true)
        #expect(posts.withLock { $0 } == 2)
        transport.statusBodyHandler = nil
    }
    @Test func listStopWhileAnotherRequestIsInFlightSaysSo() async {
        let store = makeStore()
        let account = AccountSession(transports: store.transports, store: store)
        let posts = OSAllocatedUnfairLock(initialState: 0)
        transport.statusBodyHandler = { request in
            if request.httpMethod == "POST" { posts.withLock { $0 += 1 } }
            return (200, #"{"items":[]}"#)
        }
        var known = WorkItem(id: "work", title: "任务", status: "open")
        known.stage = "working"
        account.workItemsStore.merge(known)
        // Another request (a detail load) holds the item until released.
        let hold = WorkItemHold()
        let holding = Task { @MainActor in
            await account.workItemsStore.requestItem(id: "work", scope: account.taskScope) {
                await withCheckedContinuation { hold.release = $0 }
                return known
            }
        }
        for _ in 0..<100 where hold.release == nil { await Task.yield() }
        #expect(account.workItemsStore.busyItemIDs.contains("work"))
        #expect(await account.stopWorkItem(id: "work") == .busy)
        await account.stopWorkItemFromList(id: "work")
        #expect(store.platformToast?.hasPrefix("停止任务失败") == true)
        hold.release?.resume()
        #expect(await holding.value == .succeeded)
        // Nothing was sent while the other request held the item.
        #expect(posts.withLock { $0 } == 0)
        #expect(account.workItemsStore.item(id: "work")?.stage == "working")
        transport.statusBodyHandler = nil
    }
    @Test func listStopAfterTheAccountClosedStaysQuiet() async {
        let store = makeStore()
        let account = AccountSession(transports: store.transports, store: store)
        var known = WorkItem(id: "work", title: "任务", status: "open")
        known.stage = "working"
        account.workItemsStore.merge(known)
        account.taskScope.cancelAll()
        #expect(await account.stopWorkItem(id: "work") == .notSent)
        await account.stopWorkItemFromList(id: "work")
        #expect(store.platformToast == nil)
    }
    @Test func stopOutcomeMessages() {
        #expect(WorkItemStopOutcome.stopped.failureMessage == nil)
        #expect(WorkItemStopOutcome.notSent.failureMessage == nil)
        #expect(WorkItemStopOutcome.busy.failureMessage?.hasPrefix("停止任务失败") == true)
        #expect(WorkItemStopOutcome.failed("  ").failureMessage == "停止任务失败，请稍后重试")
        #expect(WorkItemStopOutcome.failed("网络断开").failureMessage == "停止任务失败：网络断开")
        #expect(WorkItemStopOutcome.unknown.failureMessage?.contains("失败") == true)
    }
    @Test func listedWorkerLoadReportsWhetherItWasAnswered() async {
        let store = makeStore()
        let account = AccountSession(transports: store.transports, store: store)
        account.workItemsStore.throttleInterval = 0
        transport.statusBodyHandler = { _ in (500, #"{"error":"busy"}"#) }
        #expect(await account.loadWorkItemsForListedWorkers(workspaceJid: "web:w") == false)
        transport.statusBodyHandler = { _ in (404, #"{"error":"not found"}"#) }
        #expect(await account.loadWorkItemsForListedWorkers(workspaceJid: "web:w"))
        transport.statusBodyHandler = { _ in (200, #"{"items":[{"id":"i","title":"任务","status":"open","agentId":"wk","workspaceJid":"web:w"}]}"#) }
        #expect(await account.loadWorkItemsForListedWorkers(workspaceJid: "web:w"))
        #expect(account.workItemsStore.itemsByWorkspace["web:w"]?.map(\.id) == ["i"])
        // Throttled: the call only schedules a later load, so it is not answered.
        account.workItemsStore.throttleInterval = 600
        #expect(await account.loadWorkItemsForListedWorkers(workspaceJid: "web:w") == false)
        account.workItemsStore.throttleInterval = 0
        store.apiClient = nil
        #expect(await account.loadWorkItemsForListedWorkers(workspaceJid: "web:w") == false)
        transport.statusBodyHandler = nil
    }
    @Test func liveRunStatusWinsOverInFlightLedgerFetch() async {
        let store = makeStore()
        store.sharedData.automationsStore.replaceItems([AutomationItem(id: "a", name: "任务")])
        let start = AsyncStream.makeStream(of: Void.self); let release = AsyncStream.makeStream(of: Void.self)
        transport.statusBodyHandler = { _ in
            start.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"runs":[{"id":"r","status":"running"},{"id":"older","status":"success"}]}"#)
        }
        let request = Task { await store.sharedData.automationsStore.loadRuns(id: "a", access: AutomationAccess(store: store)) }
        for await _ in start.stream { break }
        await store.handleSocketEventCommitted(.automationRunUpdated(id: "a", run: AutomationRunRecord(id: "r", status: "failed", summary: "失败")))
        release.continuation.yield(())
        await request.value
        #expect(store.sharedData.automationsStore.runsByID["a"]?.first?.status == "failed")
        #expect(store.sharedData.automationsStore.runsByID["a"]?.count == 2)
    }
    @Test func detailCacheRetainsApprovedItemAfterPendingListRefresh() async {
        let store = makeStore()
        let account = AccountSession(transports: store.transports, store: store)
        transport.statusBodyHandler = { request in
            if request.httpMethod == "POST" {
                return (200, #"{"item":{"id":"work","title":"任务","status":"open","stage":"working"}}"#)
            }
            if request.url!.path == "/api/automations" { return (200, #"{"automations":[]}"#) }
            return (200, #"{"items":[]}"#)
        }
        await account.actOnWorkItem(WorkItem(id: "work", title: "任务", status: "open"), approve: true)
        await store.loadAutomationsAndWorkItemsIfNeeded(force: true)
        #expect(account.workItemsStore.items.isEmpty)
        #expect(account.workItemsStore.detailsByID["work"]?.stage == "working")
    }

    @Test func foregroundInboxRestoresSettledQuestionsAcrossWorkspaces() async {
        let store = makeStore()
        store.workspaces = [WorkspaceGroup(jid: "web:w", name: "A", folder: "a"), WorkspaceGroup(jid: "web:b", name: "B", folder: "b")]
        store.sessionsByWorkspace = ["web:w": [SessionInfo(id: "s", name: "A", createdAt: "")], "web:b": [SessionInfo(id: "b", name: "B", createdAt: "")]]
        transport.statusBodyHandler = { request in
            if request.url!.path.contains("turn-traces") {
                return (200, #"{"turn_id":"turn","steps":[{"id":"q","kind":"tool","at":0,"status":"done","toolName":"AskUserQuestion","questions":[{"question":"选哪个？","options":["A","B"]}]}]}"#)
            }
            if request.url!.path.contains("web:b") { return (200, #"{"messages":[{"id":"a","chat_jid":"web:b#agent:b","sender":"bot","sender_name":"Bot","content":"请确认","timestamp":"2026-12-06T00:00:00Z","is_from_me":true,"turn_id":"turn","has_trace":true}]}"#) }
            return (200, #"{"messages":[]}"#)
        }
        await store.refreshInboxQuestions()
        #expect(store.inboxItems.contains { $0.title == "选哪个？" && $0.target == .session("web:b#agent:b") })
        #expect(store.domainErrors["inboxQuestions"] == nil)
    }

    @Test func inboxSessionNavigationOpensTheChatDetail() async {
        let store = makeStore(); store.enterDemoMode()
        let workspace = store.workspaces[0].jid
        let session = HappyClawFixtures.sessions[0].id
        store.selectedTab = .platform
        await store.openInboxSession(SessionAddress.runtimeJid(workspaceJid: workspace, sessionId: session))
        #expect(store.selectedTab == .chat)
        #expect(store.pendingOpenChatDetail)
        #expect(store.selectedWorkspaceJid == workspace)
        #expect(store.selectedSessionId == session)
    }

}

extension WorkflowTests {
    @Test func inboxCountsOneBrokenAutomationAndClearsItInOneAction() async {
        let store = makeStore()
        let account = AccountSession(transports: store.transports, store: store)
        transport.statusBodyHandler = { request in
            #expect(request.url?.path == "/api/automations/a/runs/read")
            let body = try? JSONDecoder().decode([String: [String]].self, from: request.httpBody ?? Data())
            #expect(body?["runIds"]?.sorted() == ["r1", "r2"])
            return (200, "{}")
        }
        store.handleSocketEvent(.runnerState(chatJid: "web:w#agent:s", state: "running"))
        #expect(store.pendingInboxCount == 0)
        account.automationsStore.replaceItems([AutomationItem(id: "a", name: "检查")])
        for id in ["r1", "r2"] {
            store.handleSocketEvent(.automationRunUpdated(id: "a", run: AutomationRunRecord(id: id, status: "failed")))
        }
        #expect(store.pendingInboxCount == 1)
        #expect(store.inboxItems.first?.occurrenceCount == 2)
        let capturedIDs = store.inboxItems.first?.unreadFailureRunIDs ?? []
        #expect(capturedIDs.sorted() == ["r1", "r2"])
        // A new failure arriving after the user tapped "mark read" must stay unread.
        store.handleSocketEvent(.automationRunUpdated(id: "a", run: AutomationRunRecord(id: "r3", status: "failed")))
        await account.markAutomationFailuresRead(id: "a", runIDs: capturedIDs)
        #expect(store.pendingInboxCount == 1)
        #expect(store.inboxItems.first?.unreadFailureRunIDs == ["r3"])
        await account.close(reason: .cancelled).value
    }
}
