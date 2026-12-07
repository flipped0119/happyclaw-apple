import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private final class WorkflowCredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}
private final class WorkflowProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async -> (Int, String))?
    private var loadingTask: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        loadingTask = Task { @Sendable [self, request = request] in
            let (status, text) = await WorkflowProtocol.handler?(request) ?? (200, "{}")
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { loadingTask?.cancel() }
}
@Suite("Batch 2 workflows", .serialized)
@MainActor
struct WorkflowTests {
    func makeStore() -> AppStore {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [WorkflowProtocol.self]
        let defaults = UserDefaults(suiteName: "b2-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(keychain: WorkflowCredentials(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), urlSession: URLSession(configuration: config),
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("b2-\(UUID())"), autoRestore: false, enableWebSocket: false)
        store.activateIdentity(serverURL: "https://a.example", username: "alice")
        store.currentUser = UserPublic(id: "alice", username: "alice")
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://a.example")!, sessionToken: "a", session: store.urlSession)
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
        store.automations = [AutomationItem(id: "a", name: "检查")]
        store.handleSocketEvent(.automationRunUpdated(id: "a", run: AutomationRunRecord(id: "r", status: "running")))
        store.handleSocketEvent(.automationRunUpdated(id: "a", run: AutomationRunRecord(id: "r", status: "failed", summary: "外部错误")))
        #expect(store.automationRunsById["a"]?.count == 1)
        #expect(store.pendingInboxCount == 1)
        var work = WorkItem(id: "w", title: "审批", status: "open"); work.stage = "approval"
        store.handleSocketEvent(.workItemUpdated(work))
        #expect(store.pendingInboxCount == 2)
        let ended = WorkItem(id: "w", title: "审批", status: "ended")
        store.handleSocketEvent(.workItemUpdated(ended))
        #expect(store.workItems.count == 1)
        #expect(store.pendingInboxCount == 1)
        store.handleSocketEvent(.automationChanged(id: "a", deleted: true))
        #expect(store.pendingInboxCount == 0)
        #expect(store.automationRunsById["a"] == nil)
    }
    @Test func memoryConflictPreservesDraftAndConfirmedRevision() async {
        let store = makeStore()
        let item = WorkspaceMemoryItem(id: "m", kind: .fact, title: "标题", content: "原文", revision: 4)
        store.memoryItems = [item]
        WorkflowProtocol.handler = { _ in (409, #"{"error":"revision conflict"}"#) }
        defer { WorkflowProtocol.handler = nil }
        #expect(await store.saveMemory(item, workspaceJid: "web:w", title: "新标题", content: "新内容") == nil)
        #expect(store.memoryItems == [item])
        #expect(store.domainErrors["memoryAction"]?.contains("重新加载") == true)
        #expect(store.workflowBusyKeys.isEmpty)
    }
    @Test func memoryWriteDoesNotPolluteAnotherWorkspace() async {
        let store = makeStore()
        let item = WorkspaceMemoryItem(id: "m", kind: .fact, title: "A", content: "A", revision: 1)
        store.memoryItems = [WorkspaceMemoryItem(id: "m", kind: .fact, title: "B", content: "B")]
        store.selectedWorkspaceJid = "web:b"
        WorkflowProtocol.handler = { _ in (200, #"{"item":{"id":"m","title":"A2","content":"A2","kind":"fact","revision":2}}"#) }
        defer { WorkflowProtocol.handler = nil }
        let saved = await store.saveMemory(item, workspaceJid: "web:w", title: "A2", content: "A2")
        #expect(saved?.revision == 2)
        #expect(store.memoryItems.first?.title == "B")
    }
    @Test("Old account workflow responses never write into a new identity", arguments: ["runs", "automation", "nativeCreate", "memory", "work", "delete", "versions"])
    func staleWrites(action: String) async {
        let store = makeStore()
        let start = AsyncStream.makeStream(of: Void.self); let release = AsyncStream.makeStream(of: Void.self)
        WorkflowProtocol.handler = { _ in
            start.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"automation":{"id":"old","name":"旧任务"},"runs":[{"id":"old-run","status":"failed"}],"item":{"id":"old","title":"旧内容","content":"旧内容","kind":"fact","revision":2,"status":"ended"},"versions":[],"success":true}"#)
        }
        defer { WorkflowProtocol.handler = nil }
        let item = WorkspaceMemoryItem(id: "old", kind: .fact, title: "旧", content: "旧")
        let message = ChatMessage(id: "old-message", chatJid: "web:w#agent:s", sender: "alice", senderName: "Alice", content: "旧", timestamp: "today", isFromMe: false)
        let operation = Task {
            switch action {
            case "runs": await store.loadAutomationRuns(id: "old")
            case "automation":
                var draft = AutomationDraft(); draft.name = "旧"; draft.prompt = "旧"; draft.workspaceJid = "web:w"
                _ = await store.saveAutomation(draft)
            case "nativeCreate":
                _ = await store.createAutomation(name: "旧任务", prompt: "检查", scheduleKind: "cron", cronExpr: "0 9 * * *")
            case "memory": _ = await store.saveMemory(item, workspaceJid: "web:w", title: "旧2", content: "旧2")
            case "work": await store.actOnWorkItem(WorkItem(id: "old", title: "旧", status: "open"), approve: false)
            case "versions": _ = await store.loadMemoryVersions(item, workspaceJid: "web:w")
            default: await store.deleteMessage(message)
            }
        }
        for await _ in start.stream { break }
        store.enterDemoMode()
        let demo = store.currentOwner
        let memories = demo.memoryItems; let automations = demo.automations; let workItems = demo.workItems
        release.continuation.yield(())
        await operation.value
        #expect(demo.memoryItems == memories)
        #expect(demo.automations == automations)
        #expect(demo.workItems == workItems)
        #expect(demo.automationRunsById["old"] == nil)
        #expect(demo.domainErrors.isEmpty)
        #expect(demo.workflowBusyKeys.isEmpty)
    }
    @Test func demoWorkflowsAreUsableWithoutNetwork() async throws {
        let store = makeStore().enteringDemoMode()
        var draft = AutomationDraft(); draft.name = "演示检查"; draft.prompt = "检查"; draft.workspaceJid = store.selectedWorkspaceJid!
        #expect(await store.saveAutomation(draft))
        let item = try #require(store.automations.first { $0.name == "演示检查" })
        await store.loadAutomationRuns(id: item.id)
        #expect(store.automationRunsById[item.id]?.isEmpty == false)
        await store.markAutomationFailuresRead(id: item.id)
        #expect(store.automationRunsById[item.id]?.filter { $0.isFailure }.allSatisfy { $0.readAt != nil } == true)
        await store.runAutomationNow(item)
        #expect(store.automationRunsById[item.id]?.first?.status == "succeeded")
        #expect(await store.deleteAutomation(item))
        #expect(!store.automations.contains { $0.id == item.id })
        #expect(!store.canBrowseHostMounts)
    }
    @Test func workActionsAndMessageDeletionExposeFailures() async {
        let store = makeStore()
        let work = WorkItem(id: "work", title: "任务", status: "open")
        store.workItems = [work]
        let key = store.activeSessionKey!
        let message = ChatMessage(id: "m", chatJid: key, sender: "alice", senderName: "Alice", content: "内容", timestamp: "today", isFromMe: false)
        store.messagesBySessionKey[key] = [message]
        WorkflowProtocol.handler = { _ in (403, #"{"error":"没有权限"}"#) }
        await store.actOnWorkItem(work, approve: true)
        #expect(store.workItems == [work])
        #expect(store.domainErrors["workItem-work"] != nil)
        await store.deleteMessage(message)
        #expect(store.messagesBySessionKey[key] == [message])
        #expect(store.chatError != nil)
        WorkflowProtocol.handler = { _ in (200, #"{"success":true}"#) }
        await store.deleteMessage(message)
        #expect(store.messagesBySessionKey[key]?.isEmpty == true)
        WorkflowProtocol.handler = nil
    }
    @Test func liveRunStatusWinsOverInFlightLedgerFetch() async {
        let store = makeStore()
        store.automations = [AutomationItem(id: "a", name: "任务")]
        let start = AsyncStream.makeStream(of: Void.self); let release = AsyncStream.makeStream(of: Void.self)
        WorkflowProtocol.handler = { _ in
            start.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"runs":[{"id":"r","status":"running"},{"id":"older","status":"success"}]}"#)
        }
        defer { WorkflowProtocol.handler = nil }
        let request = Task { await store.loadAutomationRuns(id: "a") }
        for await _ in start.stream { break }
        store.handleSocketEvent(.automationRunUpdated(id: "a", run: AutomationRunRecord(id: "r", status: "failed", summary: "失败")))
        release.continuation.yield(())
        await request.value
        #expect(store.automationRunsById["a"]?.first?.status == "failed")
        #expect(store.automationRunsById["a"]?.count == 2)
    }
    @Test func detailCacheRetainsApprovedItemAfterPendingListRefresh() async {
        let store = makeStore()
        WorkflowProtocol.handler = { request in
            if request.httpMethod == "POST" {
                return (200, #"{"item":{"id":"work","title":"任务","status":"open","stage":"working"}}"#)
            }
            if request.url!.path == "/api/automations" { return (200, #"{"automations":[]}"#) }
            return (200, #"{"items":[]}"#)
        }
        defer { WorkflowProtocol.handler = nil }
        await store.actOnWorkItem(WorkItem(id: "work", title: "任务", status: "open"), approve: true)
        await store.loadAutomationsAndWorkItemsIfNeeded(force: true)
        #expect(store.workItems.isEmpty)
        #expect(store.workItemDetailsById["work"]?.stage == "working")
    }

    @Test func foregroundInboxRestoresSettledQuestionsAcrossWorkspaces() async {
        let store = makeStore()
        store.workspaces = [WorkspaceGroup(jid: "web:w", name: "A", folder: "a"), WorkspaceGroup(jid: "web:b", name: "B", folder: "b")]
        store.sessionsByWorkspace = ["web:w": [SessionInfo(id: "s", name: "A", createdAt: "")], "web:b": [SessionInfo(id: "b", name: "B", createdAt: "")]]
        WorkflowProtocol.handler = { request in
            if request.url!.path.contains("turn-traces") {
                return (200, #"{"turn_id":"turn","steps":[{"id":"q","kind":"tool","at":0,"status":"done","toolName":"AskUserQuestion","questions":[{"question":"选哪个？","options":["A","B"]}]}]}"#)
            }
            if request.url!.path.contains("web:b") { return (200, #"{"messages":[{"id":"a","chat_jid":"web:b#agent:b","sender":"bot","sender_name":"Bot","content":"请确认","timestamp":"2026-12-06T00:00:00Z","is_from_me":true,"turn_id":"turn","has_trace":true}]}"#) }
            return (200, #"{"messages":[]}"#)
        }
        defer { WorkflowProtocol.handler = nil }
        await store.refreshInboxQuestions()
        #expect(store.inboxItems.contains { $0.title == "选哪个？" && $0.target == .session("web:b#agent:b") })
        #expect(store.domainErrors["inboxQuestions"] == nil)
    }

    @Test func inboxSessionNavigationOpensTheChatDetail() async {
        let store = makeStore().enteringDemoMode()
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
