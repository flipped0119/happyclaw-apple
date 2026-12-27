import Foundation
import HappyClawCore
import HappyClawDemo
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

private struct FollowupCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

@MainActor
@Suite("Worker preview and follow-up")
struct WorkItemPreviewAndFollowupTests {
    private func makeAccount(_ transport: StubHTTPTransport) throws -> AccountSession {
        let defaults = try #require(TestDefaults.suite(named: "hc-followup-\(UUID())"))
        let store = AppStore(
            keychain: FollowupCredentials(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            autoRestore: false, enableWebSocket: false
        )
        let url = try #require(URL(string: "https://claw.example"))
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "fixture", transport: transport)
        return AccountSession(transports: store.transports, store: store)
    }

    private var pending: WorkItem {
        WorkItem(
            id: "i", title: "T", status: "open", updatedAt: "2026-12-01T00:00:00Z",
            workspaceJid: "web:w", agentId: "worker", stage: "answer", attention: "?", origin: "delegated"
        )
    }

    @Test(arguments: [true, false])
    func followupRefreshesDetail(steer: Bool) async throws {
        let transport = StubHTTPTransport()
        let methods = LockedBox<[String]>([])
        transport.statusBodyHandler = { request in
            methods.withLock { $0.append(request.httpMethod ?? "") }
            if request.httpMethod == "POST" {
                #expect(request.url?.path == "/api/work-items/i/followup")
                let data = try #require(request.httpBody)
                let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(body["message"] as? String == "继续")
                #expect(body["steer"] as? Bool == steer)
                return (200, """
                {"item":{"id":"i","title":"T","status":"open","stage":"blocked","attention":"?",
                "workspaceJid":"web:w","agentId":"worker","origin":"delegated","updatedAt":"2026-12-02T00:00:00Z"}}
                """)
            }
            #expect(request.url?.path == "/api/work-items/i")
            #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
            return (200, """
            {"item":{"id":"i","title":"T","status":"open","stage":"working","workspaceJid":"web:w",
            "agentId":"worker","origin":"delegated","updatedAt":"2026-12-03T00:00:00Z"},
            "events":[{"id":1,"workItemId":"i","kind":"input","text":"继续","createdAt":"2026-12-03T00:00:00Z"}],
            "recentMessages":[{"id":"m","text":"已收到"}]}
            """)
        }
        let account = try makeAccount(transport)
        let store = account.workItemsStore
        store.merge(pending)
        #expect(store.needsMeItems.count == 1)
        #expect(store.waitingAnswerKeys.count == 1)
        let result = await account.followupWorkItem(id: "i", message: " 继续\n", steer: steer)
        #expect(result == .succeeded)
        #expect(methods.value == ["POST", "GET"])
        #expect(store.detailsByID["i"]?.stage == "working")
        #expect(store.detailsByID["i"]?.attention == nil)
        #expect(store.itemsByWorkspace["web:w"]?.first?.stage == "working")
        #expect(store.allItems.first?.stage == "working")
        #expect(store.needsMeItems.isEmpty)
        #expect(store.waitingAnswerKeys.isEmpty)
        #expect(store.eventsByID["i"]?.first?.text == "继续")
        #expect(store.recentMessagesByID["i"]?.first?.id == "m")
        #expect(store.busyItemIDs.isEmpty)
        await account.close(reason: .cancelled).value
    }

    @Test func refreshFailureAndStaleReads() async {
        let store = WorkItemsStore()
        let scope = AccountTaskScope()
        let event = WorkItemEvent(id: 1, workItemId: "i", kind: "ack", createdAt: "today")
        store.applyDetailPayload(.init(item: pending, events: [event, event]), for: "i")
        var blocked = pending
        blocked.stage = "blocked"
        let result = await store.followupItem(id: "i", message: " 继续 ", scope: scope, send: { text, steer in
            #expect(text == "继续")
            #expect(steer)
            #expect(store.busyItemIDs.contains("i"))
            return WorkItemFollowupResponse(item: blocked)
        }, refreshDetail: {
            throw URLError(.notConnectedToInternet)
        })
        #expect(result == .succeeded)
        #expect(store.detailsByID["i"]?.attention == nil)
        #expect(store.detailsByID["i"]?.stage == "working")
        #expect(store.detailErrors.isEmpty)
        let old = WorkItem(id: "i", title: "old", status: "open", updatedAt: "2026-11-01T00:00:00Z")
        store.applyDetailPayload(.init(item: old), for: "i")
        #expect(store.eventsByID["i"] == [event])
        store.reset()
        #expect(store.eventsByID.isEmpty)
    }

    @Test(arguments: [409, 500, 404, 405, 501])
    func failurePreservesSnapshot(status: Int) async throws {
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            #expect(request.httpMethod == "POST")
            return (status, #"{"error":"服务错误"}"#)
        }
        let account = try makeAccount(transport)
        let store = account.workItemsStore
        let event = WorkItemEvent(id: 1, workItemId: "i", kind: "input", createdAt: "now")
        store.applyDetailPayload(.init(item: pending, events: [event]), for: "i")
        let result = await account.followupWorkItem(id: "i", message: "继续")
        let message = [404, 405, 501].contains(status) ? HappyClawAPIClient.workItemFollowupUnsupportedMessage : "服务错误"
        #expect(result == .failed(message))
        #expect(store.detailErrors["i"] == message)
        #expect(store.detailsByID["i"] == pending)
        #expect(store.eventsByID["i"] == [event])
        #expect(store.busyItemIDs.isEmpty)
        await account.close(reason: .cancelled).value
    }

    @Test func emptyAndBusySkipNetwork() async throws {
        let account = try makeAccount(StubHTTPTransport { _ in
            Issue.record("Unexpected request")
            throw URLError(.badURL)
        })
        let empty = await account.followupWorkItem(id: "i", message: "\n ")
        #expect(empty == .failed("跟进内容不能为空"))
        let store = account.workItemsStore
        #expect(store.busyItemIDs.isEmpty)
        _ = store.beginItemRequest("i")
        let busy = await account.followupWorkItem(id: "i", message: "继续")
        #expect(busy == .busy)
        store.endItemRequest("i")
        await account.close(reason: .cancelled).value
    }

    @Test func cancellationReleasesItem() async {
        let store = WorkItemsStore()
        let scope = AccountTaskScope()
        store.merge(pending)
        let outcome = await store.followupItem(id: "i", message: "继续", scope: scope, send: { _, _ in
            throw CancellationError()
        })
        #expect(outcome == .notSent)
        #expect(store.busyItemIDs.isEmpty)
        #expect(store.detailErrors.isEmpty)
        #expect(store.detailsByID["i"] == pending)
    }

    @Test func timeline() {
        let events = (1...12).map { id in
            WorkItemEvent(
                id: id, workItemId: "i", kind: "report",
                createdAt: String(format: "2026-12-%02dT00:00:00Z", id)
            )
        }
        let latest = WorkItemPreviewPolicy.recentTimelineEvents(from: events)
        #expect(latest.map(\.id) == Array((5...12).reversed()))
        let ties = [
            WorkItemEvent(id: 4, workItemId: "i", kind: "input", createdAt: "z"),
            WorkItemEvent(id: 2, workItemId: "i", kind: "input", createdAt: "a"),
            WorkItemEvent(id: 3, workItemId: "i", kind: "ack", createdAt: "2026-12-01T00:00:00Z"),
            WorkItemEvent(id: 1, workItemId: "i", kind: "ack", createdAt: "2026-12-01T00:00:00Z"),
        ]
        let sorted = WorkItemPreviewPolicy.recentTimelineEvents(from: Array(events.prefix(4)) + ties)
        #expect(sorted.map(\.id) == [3, 1, 4, 2])
        #expect(WorkItemPreviewPolicy.recentTimelineEvents(from: events, limit: -1).isEmpty)
        #expect(WorkItemPreviewPolicy.eventKindLabel(for: "input") == "新消息")
        #expect(WorkItemPreviewPolicy.eventKindLabel(for: "report") == "汇报")
        #expect(WorkItemPreviewPolicy.eventKindLabel(for: " custom ") == "custom")
        #expect(WorkItemPreviewPolicy.reportStateLabel(for: "progress") == "进展")
        #expect(WorkItemPreviewPolicy.reportStateLabel(for: "blocked") == "受阻")
        #expect(WorkItemPreviewPolicy.reportStateLabel(for: " ") == nil)
        #expect(WorkItemPreviewPolicy.canFollowup(pending))
        var ended = pending
        ended.stage = "ended"
        #expect(!WorkItemPreviewPolicy.canFollowup(ended))
    }

    @Test func formLifecycle() {
        var form = WorkerFollowupFormState()
        form.open()
        form.draft = "\n "
        let empty = form.beginSubmission()
        #expect(empty == nil)
        #expect(form.errorMessage == "跟进内容不能为空")
        form.draft = String(repeating: "字", count: 4001)
        let long = form.beginSubmission()
        #expect(long == nil)
        #expect(form.errorMessage == "跟进内容不能超过 4000 字")
        form.draft = String(repeating: "字", count: 4000)
        #expect(form.canSubmit)
        form.selectMode(.queue)
        form.draft = " 跟进 "
        #expect(form.canSubmit)
        let queued = form.beginSubmission()
        #expect(queued?.steer == false)
        #expect(queued?.message == "跟进")
        #expect(!form.canSubmit)
        let duplicate = form.beginSubmission()
        #expect(duplicate == nil)
        form.finishFailure("失败")
        #expect(form.isExpanded && form.draft == " 跟进 ")
        #expect(form.errorMessage == "失败")
        let retry = form.beginSubmission(overrideSteer: true)
        #expect(retry?.steer == true)
        #expect(form.mode == .steer)
        form.finishSuccess()
        #expect(!form.isExpanded && form.draft.isEmpty && !form.isSubmitting)
        form.open()
        form.draft = "取消"
        form.finishFailure("错误")
        form.collapseAndReset()
        #expect(form.errorMessage == nil && form.draft.isEmpty && !form.isExpanded)
    }

    @Test func demoFollowupAndMCP() async throws {
        let hub = DemoHub()
        let client = HappyClawAPIClient(baseURL: DemoHub.baseURL, sessionToken: DemoHub.sessionToken, transport: hub)
        let tasks = try await client.listBackgroundTasks(workspaceJid: "web:home", sessionId: "main")
        let task = try #require(tasks.first { $0.isMCPTask })
        #expect(UnifiedBackgroundWorkPolicy.sdkKindLabel(for: task.taskType) == "MCP 任务")
        #expect(UnifiedBackgroundWorkPolicy.sdkKindSymbolName(for: task.taskType) == "powerplug")
        #expect(UnifiedBackgroundWorkPolicy.makeUnifiedItem(from: task).title == "后台 MCP 任务")
        for steer in [true, false] {
            let response = try await client.followupWorkItem(id: "wi-2", message: " 继续 ", steer: steer)
            #expect(response.delivery == (steer ? .steered : .queued))
            #expect(response.item.stage == "working")
        }
        let detail = try await client.fetchWorkItemDetail(id: "wi-2", forceFresh: true)
        #expect(detail.events.suffix(2).map(\.text) == ["继续", "继续"])
        #expect(Set(detail.events.map(\.id)).count == detail.events.count)
        #expect(detail.events.contains { $0.state == "progress" })
        for (id, status) in [("wi-3", 409), ("wi-4", 400), ("missing", 404)] {
            do {
                _ = try await client.followupWorkItem(id: id, message: "继续")
                Issue.record("Expected rejection")
            } catch let error as HappyClawAPIError {
                #expect(error.statusCode == status)
            }
        }
    }
}
