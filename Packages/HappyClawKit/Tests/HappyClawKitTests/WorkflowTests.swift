import Foundation
import Testing
@testable import HappyClawKit

private final class WorkflowURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handle: (@Sendable (URLRequest, Data?) -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096); var data = Data()
            while stream.hasBytesAvailable { let count = stream.read(&bytes, maxLength: bytes.count); if count <= 0 { break }; data.append(bytes, count: count) }
            body = data
        }
        let (status, text) = Self.handle?(request, body) ?? (200, "{}")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Batch 2 wire contracts", .serialized)
struct WorkflowTests {
    func client() -> HappyClawAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WorkflowURLProtocol.self]
        return HappyClawAPIClient(baseURL: URL(string: "https://test.example")!, sessionToken: "token", session: URLSession(configuration: config))
    }
    @Test func automationCreateAndPatch() async throws {
        var draft = AutomationDraft()
        draft.name = "检查"; draft.prompt = "检查项目"; draft.workspaceJid = "web:one"
        let requests1 = WireRequestLog()
        let validate1: (URLRequest, Data?) -> (Int, String) = { request, data in
            let body = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any]
            #expect(body?["name"] as? String == "检查")
            #expect(body?["sessionMode"] as? String == "fresh")
            #expect((body?["schedule"] as? [String: Any])?["intervalMs"] as? Int == 3_600_000)
            if request.httpMethod == "POST" {
                #expect(request.url?.path == "/api/automations")
                #expect(body?["workspaceJid"] as? String == "web:one")
                #expect(body?["expectedRevision"] == nil)
            } else {
                #expect(request.httpMethod == "PATCH")
                #expect(body?["expectedRevision"] as? Int == 7)
                #expect(body?["workspaceJid"] == nil)
                #expect(body?["stopWhen"] is NSNull)
                #expect(body?["endAt"] is NSNull)
                #expect(body?["preRunCheck"] == nil)
                #expect(body?["model"] == nil)
            }
            return (200, #"{"automation":{"id":"a","name":"检查","revision":8,"sessionMode":"fresh","execution":"agent"}}"#)
        }
        defer {
            #expect(!requests1.requests.isEmpty)
            for (req, body) in requests1.requests { _ = validate1(req, body) }
        }
        WorkflowURLProtocol.handle = { request, data in
            requests1.append(request, data)
            let body = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any]

            if request.httpMethod == "POST" {

            } else {

            }
            return (200, #"{"automation":{"id":"a","name":"检查","revision":8,"sessionMode":"fresh","execution":"agent"}}"#)
        }
        defer { WorkflowURLProtocol.handle = nil }
        let api = client()
        _ = try await api.saveAutomation(draft)
        let updated = try await api.saveAutomation(draft, id: "a", expectedRevision: 7)
        #expect(updated.revision == 8)
        #expect(updated.sessionMode == "fresh")
    }
    @Test func actionRoutesAndEmptyResponses() async throws {
        let requests2 = WireRequestLog()
        let validate2: (URLRequest, Data?) -> (Int, String) = { request, data in
            let path = request.url!.path
            if path.hasSuffix("/approve") || path.hasSuffix("/stop") {
                #expect(request.httpMethod == "POST")
                return (200, #"{"item":{"id":"work","title":"任务","status":"open","stage":"working","workspaceJid":"web:one","agentId":"session","lastSummary":"继续执行"}}"#)
            }
            if path.contains("/messages/") {
                #expect(request.httpMethod == "DELETE")
                #expect(request.url!.absoluteString.contains("%23agent%3A"))
                return (200, #"{"success":true}"#)
            }
            if path.hasSuffix("/agent-profile") {
                let body = try? JSONSerialization.jsonObject(with: data!) as? [String: String]
                #expect(body?["agent_profile_id"] == "profile")
                #expect(request.httpMethod == "PATCH")
                return (200, "{}")
            }
            if request.httpMethod == "DELETE" { #expect(request.url?.query == "sessions=keep") }
            else {
                #expect(path.hasSuffix("/runs/run/cancel") || path.hasSuffix("/runs/read"))
                #expect(request.httpMethod == "POST")
            }
            return (204, "")
        }
        defer {
            #expect(!requests2.requests.isEmpty)
            for (req, body) in requests2.requests { _ = validate2(req, body) }
        }
        WorkflowURLProtocol.handle = { request, data in
            requests2.append(request, data)
            let path = request.url!.path
            if path.hasSuffix("/approve") || path.hasSuffix("/stop") {

                return (200, #"{"item":{"id":"work","title":"任务","status":"open","stage":"working","workspaceJid":"web:one","agentId":"session","lastSummary":"继续执行"}}"#)
            }
            if path.contains("/messages/") {

                return (200, #"{"success":true}"#)
            }
            if path.hasSuffix("/agent-profile") {
                let body = try? JSONSerialization.jsonObject(with: data!) as? [String: String]

                return (200, "{}")
            }
            if request.httpMethod == "DELETE" {  }
            else {

            }
            return (204, "")
        }
        defer { WorkflowURLProtocol.handle = nil }
        let api = client()
        let item = try await api.actOnWorkItem(id: "work", approve: true)
        #expect(item.stage == "working")
        #expect(item.summary == "继续执行")
        _ = try await api.actOnWorkItem(id: "work", approve: false)
        try await api.deleteAutomation(id: "a")
        try await api.cancelAutomationRun(id: "a", runId: "run")
        try await api.markAutomationRunsRead(id: "a", runIds: ["run"])
        try await api.deleteMessage(chatJid: "web:one#agent:session", messageId: "m/1")
        try await api.bindAgentProfile(workspaceJid: "web:one", profileId: "profile")
    }
    @Test func sessionAndMountCreationFields() async throws {
        let requests3 = WireRequestLog()
        let validate3: (URLRequest, Data?) -> (Int, String) = { request, data in
            let body = (try? JSONSerialization.jsonObject(with: data!)) as? [String: Any]
            if request.url!.path.hasSuffix("/sessions") {
                #expect(body?["modelConfigId"] as? String == "config")
                #expect(body?["model"] as? String == "model")
                #expect(body?["worktree"] as? Bool == true)
                #expect(body?["interaction_mode"] == nil)
                #expect(body?["work_mode"] == nil)
                return (200, #"{"session":{"id":"new","name":"测试"}}"#)
            }
            #expect(body?["agent_profile_id"] as? String == "profile")
            #expect(body?["execution_mode"] as? String == "container")
            let mount = (body?["additional_mounts"] as? [[String: Any]])?.first
            #expect(mount?["host_path"] as? String == "/srv/data")
            #expect(mount?["container_path"] as? String == "data")
            #expect(mount?["readonly"] as? Bool == true)
            return (200, #"{"jid":"web:new","group":{"name":"测试","folder":"test"}}"#)
        }
        defer {
            #expect(!requests3.requests.isEmpty)
            for (req, body) in requests3.requests { _ = validate3(req, body) }
        }
        WorkflowURLProtocol.handle = { request, data in
            requests3.append(request, data)
            let body = (try? JSONSerialization.jsonObject(with: data!)) as? [String: Any]
            if request.url!.path.hasSuffix("/sessions") {

                return (200, #"{"session":{"id":"new","name":"测试"}}"#)
            }

            let mount = (body?["additional_mounts"] as? [[String: Any]])?.first

            return (200, #"{"jid":"web:new","group":{"name":"测试","folder":"test"}}"#)
        }
        defer { WorkflowURLProtocol.handle = nil }
        let api = client()
        _ = try await api.createSession(workspaceJid: "web:one", name: "测试", model: ModelOptionItem(model: "model", displayName: "模型", modelConfigId: "config"), worktree: true)
        _ = try await api.createWorkspace(name: "测试", executionMode: "container", agentProfileId: "profile", additionalMounts: [HostMount(hostPath: "/srv/data", containerPath: "data")])
    }
    @Test func memoryAndBrowseFields() async throws {
        let requests4 = WireRequestLog()
        let validate4: (URLRequest, Data?) -> (Int, String) = { request, data in
            if request.url!.path.contains("/browse/") {
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
                #expect(query.contains(URLQueryItem(name: "purpose", value: "mount")))
                return (200, #"{"mountingEnabled":true,"directories":[{"name":"data","path":"/srv/data","hasChildren":false,"selectable":true}]}"#)
            }
            if request.url!.path.hasSuffix("/versions") {
                #expect(request.url!.query == "cursor=next")
                return (200, #"{"versions":[{"id":"mem","title":null,"kind":"fact","content":"旧内容","revision":1}],"nextCursor":"older"}"#)
            }
            if request.httpMethod == "PATCH" {
                let body = (try? JSONSerialization.jsonObject(with: data!)) as? [String: Any]
                #expect(body?["expectedRevision"] as? Int == 4)
            }
            return (200, #"{"item":{"id":"mem","title":"完整记忆","content":"全文","kind":"fact","revision":5}}"#)
        }
        defer {
            #expect(!requests4.requests.isEmpty)
            for (req, body) in requests4.requests { _ = validate4(req, body) }
        }
        WorkflowURLProtocol.handle = { request, data in
            requests4.append(request, data)
            if request.url!.path.contains("/browse/") {
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!

                return (200, #"{"mountingEnabled":true,"directories":[{"name":"data","path":"/srv/data","hasChildren":false,"selectable":true}]}"#)
            }
            if request.url!.path.hasSuffix("/versions") {

                return (200, #"{"versions":[{"id":"mem","title":null,"kind":"fact","content":"旧内容","revision":1}],"nextCursor":"older"}"#)
            }
            if request.httpMethod == "PATCH" {
                let body = (try? JSONSerialization.jsonObject(with: data!)) as? [String: Any]

            }
            return (200, #"{"item":{"id":"mem","title":"完整记忆","content":"全文","kind":"fact","revision":5}}"#)
        }
        defer { WorkflowURLProtocol.handle = nil }
        let api = client()
        #expect(try await api.fetchMemoryItem(workspaceJid: "web:one", itemId: "mem").content == "全文")
        #expect(try await api.updateMemoryItem(workspaceJid: "web:one", itemId: "mem", expectedRevision: 4, content: "全文").revision == 5)
        let page = try await api.fetchMemoryVersions(workspaceJid: "web:one", itemId: "mem", cursor: "next")
        #expect(page.versions.first?.title == "未命名记忆")
        #expect(page.nextCursor == "older")
        #expect(try await api.browseHostDirectories().directories.first?.selectable == true)
    }
    @Test func workflowSocketFrames() throws {
        let parse = HappyClawWebSocketClient.parseFrame
        if case let .usageLimitWait(wait) = parse(#"{"type":"usage_limit_wait","chatJid":"web:w","agentId":"s","resumeAt":"2026-12-06T10:00:00Z","waitCount":2}"#) {
            #expect(wait.sessionKey == "web:w#agent:s"); #expect(wait.waitCount == 2)
        } else { Issue.record("missing wait") }
        if case let .usageLimitWait(wait) = parse(#"{"type":"usage_limit_wait","chatJid":"web:w","agentId":"s","resumeAt":null}"#) { #expect(wait.resumeAt == nil) }
        else { Issue.record("missing wait clear") }
        if case let .contextUsage(key, usage) = parse(#"{"type":"context_usage","chatJid":"web:w","agentId":"s","usedTokens":40,"contextWindow":100,"percentage":40}"#) {
            #expect(key == "web:w#agent:s"); #expect(usage.percentage == 40)
        } else { Issue.record("missing context") }
        if case let .workItemUpdated(item) = parse(#"{"type":"work_item_updated","workspaceJid":"web:w","item":{"id":"i","title":"任务","status":"open","stage":"approval","lastSummary":"待确认"}}"#) { #expect(item.needsApproval) }
        else { Issue.record("missing work item") }
        if case let .automationChanged(id, deleted) = parse(#"{"type":"automation_changed","automationId":"a","deleted":true}"#) { #expect(id == "a"); #expect(deleted) }
        else { Issue.record("missing automation change") }
        if case let .automationRunUpdated(id, run) = parse(#"{"type":"automation_run_updated","automationId":"a","run":{"id":"r","status":"failed","error":"失败原因","sessionJid":"web:w#agent:s"}}"#) {
            #expect(id == "a"); #expect(run.summary == "失败原因"); #expect(run.isFailure)
        } else { Issue.record("missing automation run") }
        if case let .runnerState(key, state) = parse(#"{"type":"runner_state","chatJid":"web:w#agent:s","state":"idle"}"#) { #expect(key == "web:w#agent:s"); #expect(state == "idle") }
        else { Issue.record("missing runner") }
        #expect(parse(#"{"type":"runner_state","chatJid":"web:w","state":"invalid"}"#) == nil)
        #expect(parse(#"{"type":"work_item_updated","item":{}}"#) == nil)
        #expect(parse(#"{"type":"usage_limit_wait"}"#) == nil)
    }
    @Test func snapshotAndTodoRecovery() throws {
        let raw = #"{"type":"stream_event","chatJid":"web:w","agentId":"s","event":{"eventType":"tool_use_start","toolName":"TodoWrite","toolUseId":"t","todos":[{"id":"1","content":"检查","status":"in_progress"}]}}"#
        var reducer = StreamTurnReducer()
        guard case let .streamEvent(_, event) = HappyClawWebSocketClient.parseFrame(raw) else { Issue.record("missing todos"); return }
        reducer.apply(event)
        #expect(reducer.todos.count == 1)
        let snapshot = #"{"type":"stream_snapshot","chatJid":"web:w","agentId":"s","snapshot":{"todos":[{"id":"1","content":"检查","status":"completed"}],"activeTools":[{"toolUseId":"q","toolName":"AskUserQuestion","toolInput":{"questions":[{"question":"选哪个？","options":[{"label":"A"}]}]}}]}}"#
        guard case let .streamSnapshot(_, _, value) = HappyClawWebSocketClient.parseFrame(snapshot) else { Issue.record("missing snapshot"); return }
        reducer.applySnapshot(value)
        #expect(reducer.todos.first?.status == "completed")
        #expect(reducer.steps.first(where: { $0.toolName == "AskUserQuestion" })?.questions?.first?.question == "选哪个？")
        reducer.applySnapshot(StreamSnapshotPayload())
        #expect(reducer.steps.first(where: { $0.toolName == "AskUserQuestion" })?.status == .done)
        reducer.reset()
        #expect(reducer.todos.isEmpty)
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolInput: #"{"todos":[{"id":"2","content":"后续","status":"pending"}]}"#, toolName: "TodoWrite"))
        #expect(reducer.todos.first?.id == "2")
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", todos: []))
        #expect(reducer.todos.isEmpty)
        guard case let .activeRunSnapshot(_, _, waits) = HappyClawWebSocketClient.parseFrame(#"{"type":"active_run_snapshot","runs":[],"usageLimitWaits":[{"chatJid":"web:w","agentId":"s","resumeAt":"later"}]}"#) else { Issue.record("missing waits snapshot"); return }
        #expect(waits.first?.sessionKey == "web:w#agent:s")
        let noIds = #"{"type":"stream_event","chatJid":"web:w","agentId":"s","event":{"eventType":"todo_update","todos":[{"content":"第一步","status":"completed"},{"content":"第二步","status":"pending"}]}}"#
        guard case let .streamEvent(_, noIdEvent) = HappyClawWebSocketClient.parseFrame(noIds) else { Issue.record("missing raw TodoWrite input"); return }
        reducer.apply(noIdEvent)
        #expect(reducer.todos.map(\.id) == ["todo-0", "todo-1"])
        #expect(reducer.todos.first?.status == "completed")
    }
    @Test func draftValidation() {
        var draft = AutomationDraft()
        #expect(draft.validationError() != nil)
        draft.name = "检查"; draft.prompt = "检查项目"; draft.workspaceJid = "web:w"
        #expect(draft.validationError() == nil)
        draft.schedule = AutomationSchedule(kind: "interval", intervalMs: 59_999)
        #expect(draft.validationError() != nil)
        draft.schedule = AutomationSchedule(kind: "cron", cronExpr: "0 9 * * *", timezone: "invalid")
        #expect(draft.validationError() != nil)
        draft.schedule = AutomationSchedule(kind: "cron", cronExpr: "0 9 * * *", timezone: "Asia/Shanghai")
        #expect(draft.validationError() == nil)
        draft.schedule = AutomationSchedule(kind: "once", runAt: "2026-12-06T10:00:00Z")
        #expect(draft.validationError(now: Date(timeIntervalSince1970: 0)) == nil)
        #expect(draft.validationError(now: .distantFuture) != nil)
    }
}
