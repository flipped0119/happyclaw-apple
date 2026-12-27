import Foundation
import Testing
@testable import HappyClawKit

@Suite("SDK Background Tasks Contract & API", .timeLimit(.minutes(1)))
struct BackgroundTasksContractTests {
    private static func makeHTTPResponse(url: URL, status: Int) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ))
    }

    @Test("decodes proposed/background-tasks.full.json fixture completely")
    func decodeBackgroundTasksFixture() throws {
        struct Envelope: Decodable { let tasks: [SessionBackgroundTask] }
        let data = try ServerFixture.data("proposed/background-tasks.full.json")
        let decoded = try JSONDecoder().decode(Envelope.self, from: data)
        #expect(decoded.tasks.count == 3)

        let bash = decoded.tasks[0]
        #expect(bash.id == "task-bash-01")
        #expect(bash.taskType == "local_bash")
        #expect(bash.title == "npm test -- --run")
        #expect(bash.command == "npm test -- --run src/background-tasks.test.ts")
        #expect(bash.status == .running)
        #expect(bash.status.isRunning)
        #expect(bash.startedAt == 1_766_700_000_000)
        #expect(bash.updatedAt == 1_766_700_012_000)
        #expect(bash.endedAt == nil)
        #expect(bash.summary == "Running 14 tests in src/background-tasks.test.ts")
        #expect(bash.hasOutputFile == true)
        #expect(bash.lastToolName == "Bash")
        #expect(bash.usage == SessionBackgroundTaskUsage(totalTokens: 4200, toolUses: 3, durationMs: 12000))

        let monitor = decoded.tasks[1]
        #expect(monitor.id == "task-monitor-02")
        #expect(monitor.taskType == "monitor")
        #expect(monitor.status == .completed)
        #expect(!monitor.status.isRunning)
        #expect(monitor.endedAt == 1_766_699_950_000)
        #expect(monitor.hasOutputFile == false)
        #expect(monitor.usage == nil)
        #expect(bash.hasLiveOutput)
        #expect(bash.supportsLiveShellOutput)
        #expect(monitor.supportsLiveShellOutput)
        let agent = try #require(decoded.tasks.last)
        #expect(agent.isSubagentTask)
        #expect(agent.hasSubagentTrace)
        #expect(agent.subagentType == "Explore")
        #expect(!agent.supportsLiveShellOutput)
    }

    @Test("decodes proposed/background-task-output.full.json fixture completely")
    func decodeBackgroundTaskOutputFixture() throws {
        let data = try ServerFixture.data("proposed/background-task-output.full.json")
        let tail = try JSONDecoder().decode(BackgroundTaskOutputTail.self, from: data)
        #expect(tail.text.contains("PASS src/background-tasks.test.ts"))
        #expect(tail.truncated == false)
        #expect(tail.totalBytes == 83)
        #expect(tail.missing == false)
        #expect(tail.binary == false)
        #expect(!tail.waiting)
        #expect(tail.liveSource == .sdkControl)
        let trace = try #require(tail.subagentTrace)
        #expect(trace.hasContent)
        #expect(trace.activeTools == [.init(toolUseId: "t1", toolName: "Read", toolInputSummary: "test.log", elapsedSeconds: 1.25)])
        #expect(trace.recentTools.first?.isSkill == true)
        #expect(trace.thinkingTail == "检查结果")
        #expect(trace.textTail == "通过 14 项")
        #expect(trace.finalResult == "全部通过")
    }

    @Test("snake_case trace tolerates broken peers and encodes canonical camelCase")
    func tolerantTrace() throws {
        let taskData = Data(#"{"id":"a","task_type":"in_process_teammate","subagent_type":"Plan","has_live_output":true,"has_subagent_trace":true}"#.utf8)
        let task = try JSONDecoder().decode(SessionBackgroundTask.self, from: taskData)
        #expect(task.isSubagentTask)
        #expect(task.hasLiveOutput)
        #expect(task.hasSubagentTrace)
        #expect(task.subagentType == "Plan")
        let raw = """
        {"waiting":true,"live_source":" SDK_CONTROL ","subagent_trace":{
          "active_tools":[null,{},{"tool_use_id":"id","tool_name":"Skill","skill_name":"audit",
            "tool_input_summary":"ci","elapsed_seconds":4}],
          "recent_tools":[false,{},{"text":"read"}],"thinking_tail":"thinking","text_tail":"body","final_result":"done"
        }}
        """
        let tail = try JSONDecoder().decode(BackgroundTaskOutputTail.self, from: Data(raw.utf8))
        #expect(tail.waiting)
        #expect(tail.liveSource == .sdkControl)
        let trace = try #require(tail.subagentTrace)
        #expect(trace.activeTools == [.init(toolUseId: "id", toolName: "Skill", skillName: "audit", toolInputSummary: "ci", elapsedSeconds: 4)])
        #expect(trace.recentTools.count == 2)
        #expect(trace.recentTools.first?.text == "")
        #expect(trace.recentTools.first?.kind == "tool")
        #expect(trace.recentTools.first?.id != trace.recentTools.last?.id)
        #expect(trace.thinkingTail == "thinking")
        #expect(trace.textTail == "body")
        #expect(trace.finalResult == "done")
        let encoded = try JSONEncoder().encode(tail)
        #expect(try JSONDecoder().decode(BackgroundTaskOutputTail.self, from: encoded) == tail)
        let json = String(decoding: encoded, as: UTF8.self)
        for key in ["liveSource", "subagentTrace", "activeTools", "toolUseId", "skillName", "elapsedSeconds", "finalResult"] {
            #expect(json.contains("\"\(key)\""))
        }
        let taskJSON = String(decoding: try JSONEncoder().encode(task), as: UTF8.self)
        for key in ["subagentType", "hasLiveOutput", "hasSubagentTrace"] {
            #expect(taskJSON.contains("\"\(key)\""))
        }
        #expect(!BackgroundTaskSubagentTrace(thinkingTail: "\n", textTail: " ", finalResult: "\t").hasContent)
    }

    @Test("unknown sources round-trip verbatim and task categories match the SDK")
    func sourceAndTypes() throws {
        #expect(BackgroundTaskLiveSource(rawValue: " FiLe ") == .file)
        let unknown = BackgroundTaskLiveSource.unknown(" New SDK ")
        #expect(try JSONDecoder().decode(BackgroundTaskLiveSource.self, from: JSONEncoder().encode(unknown)) == unknown)
        for kind in ["local_agent", "remote_agent", "in_process_teammate", "local_bash", "monitor", "monitor_ci", "monitoring", "workflow"] {
            let task = SessionBackgroundTask(id: "t", taskType: kind, title: "", status: .running, startedAt: 0, updatedAt: 0)
            #expect(task.isSubagentTask == ["local_agent", "remote_agent", "in_process_teammate"].contains(kind))
            #expect(task.supportsLiveShellOutput == ["local_bash", "monitor", "monitor_ci"].contains(kind))
        }
    }

    @Test("stream_event carries subagent metadata, result and numeric progress", arguments: ["3", "1.5"])
    func subagentFrames(seconds: String) throws {
        let raw = """
        {"type":"stream_event","chatJid":"web:home","event":{"eventType":"task_notification",
         "taskId":"a","subagentType":"Explore","elapsedSeconds":\(seconds),"taskResult":"final"}}
        """
        guard case let .streamEvent(_, payload) = try #require(HappyClawWebSocketClient.parseFrame(raw)) else {
            Issue.record("Missing stream event")
            return
        }
        #expect(payload.elapsedSeconds == Double(seconds))
        #expect(payload.subagentType == "Explore")
        #expect(payload.taskResult == "final")
    }

    @Test("unknown status falls back cleanly and snake_case / missing optional fields stay backward-compatible")
    func backwardCompatibilityAndUnknownStatus() throws {
        let raw = #"""
        {
          "id": "task-future-01",
          "task_type": "local_workflow",
          "title": "Nightly workflow",
          "status": "paused_for_quota",
          "started_at": 1766700000123.0,
          "updated_at": 1766700005123.0,
          "has_output_file": true,
          "last_tool_name": "Workflow",
          "usage": {
            "total_tokens": 900,
            "tool_uses": 4,
            "duration_ms": 5000
          }
        }
        """#
        let task = try JSONDecoder().decode(SessionBackgroundTask.self, from: Data(raw.utf8))
        #expect(task.id == "task-future-01")
        #expect(task.taskType == "local_workflow")
        #expect(task.status == .unknown("paused_for_quota"))
        #expect(task.status.rawValue == "paused_for_quota")
        #expect(!task.status.isRunning)
        #expect(task.hasOutputFile == true)
        #expect(task.lastToolName == "Workflow")
        #expect(task.usage == SessionBackgroundTaskUsage(totalTokens: 900, toolUses: 4, durationMs: 5000))

        // Round-trip encode/decode preserves unknown status raw value
        let reEncoded = try JSONEncoder().encode(task)
        let roundTripped = try JSONDecoder().decode(SessionBackgroundTask.self, from: reEncoded)
        #expect(roundTripped == task)

        // Minimal legacy/sparse payload with missing optional fields
        let minimal = try JSONDecoder().decode(
            SessionBackgroundTask.self,
            from: Data(#"{"id":"t-min"}"#.utf8)
        )
        #expect(minimal.id == "t-min")
        #expect(minimal.taskType == "unknown")
        #expect(minimal.title == "")
        #expect(minimal.status == .unknown(""))
        #expect(minimal.hasOutputFile == false)
        #expect(minimal.startedAt == 0)

        let minimalTail = try JSONDecoder().decode(
            BackgroundTaskOutputTail.self,
            from: Data(#"{"total_bytes":128,"binary":true}"#.utf8)
        )
        #expect(minimalTail.text == "")
        #expect(minimalTail.truncated == false)
        #expect(minimalTail.totalBytes == 128)
        #expect(minimalTail.binary == true)
        #expect(!minimal.hasLiveOutput)
        #expect(!minimal.hasSubagentTrace)
        #expect(minimal.subagentType == nil)
        #expect(!minimalTail.waiting)
        #expect(minimalTail.liveSource == nil)
        #expect(minimalTail.subagentTrace == nil)

        // Out-of-range finite JSON doubles must not trap Int/Int64 conversion
        let hugeNumbers = try JSONDecoder().decode(
            SessionBackgroundTask.self,
            from: Data(#"{"id":"t-huge","startedAt":1e25,"updatedAt":1e25,"usage":{"totalTokens":1e25,"toolUses":1e25,"durationMs":1e25}}"#.utf8)
        )
        #expect(hugeNumbers.id == "t-huge")
        #expect(hugeNumbers.startedAt == 0)
        #expect(hugeNumbers.usage == SessionBackgroundTaskUsage(totalTokens: 0, toolUses: 0, durationMs: 0))

        let floatTail = try JSONDecoder().decode(
            BackgroundTaskOutputTail.self,
            from: Data(#"{"text":"ok","totalBytes":256.0}"#.utf8)
        )
        #expect(floatTail.totalBytes == 256)
        let hugeTail = try JSONDecoder().decode(
            BackgroundTaskOutputTail.self,
            from: Data(#"{"text":"ok","totalBytes":1e25}"#.utf8)
        )
        #expect(hugeTail.totalBytes == 0)
    }

    @Test("parses WS background_tasks_updated fixture and handles runtimeJid / resilient decoding")
    func parseBackgroundTasksUpdatedWebSocketFrame() throws {
        let rawFixture = try ServerFixture.text("proposed/ws.background-tasks-updated.json")
        let event = try #require(HappyClawWebSocketClient.parseFrame(rawFixture))
        guard case let .backgroundTasksUpdated(chatJid, agentId, tasks) = event else {
            Issue.record("Expected .backgroundTasksUpdated, got \(event)")
            return
        }
        #expect(chatJid == "web:home")
        #expect(agentId == "main")
        #expect(tasks.count == 1)
        #expect(tasks[0].id == "task-bash-01")
        #expect(tasks[0].status == .running)

        // Runtime JID without separate agentId field
        let runtimeFrame = #"{"type":"background_tasks_updated","chatJid":"web:proj#agent:sess-2","tasks":[]}"#
        let emptyEvent = try #require(HappyClawWebSocketClient.parseFrame(runtimeFrame))
        guard case let .backgroundTasksUpdated(ws2, sid2, emptyTasks) = emptyEvent else {
            Issue.record("Expected .backgroundTasksUpdated for empty list")
            return
        }
        #expect(ws2 == "web:proj")
        #expect(sid2 == "sess-2")
        #expect(emptyTasks.isEmpty)

        // One malformed + one valid item drops only malformed
        let partialFrame = """
        {"type":"background_tasks_updated","chatJid":"web:home","agentId":"main","tasks":[{"bad":true},{"id":"ok-1","taskType":"local_bash","title":"echo ok","status":"running","startedAt":100,"updatedAt":200,"hasOutputFile":false}]}
        """
        let partialEvent = try #require(HappyClawWebSocketClient.parseFrame(partialFrame))
        guard case let .backgroundTasksUpdated(_, _, partialTasks) = partialEvent else {
            Issue.record("Expected resilient .backgroundTasksUpdated")
            return
        }
        #expect(partialTasks.map(\.id) == ["ok-1"])

        // All malformed non-empty array returns nil so caller does not wipe valid state
        let allBad = #"{"type":"background_tasks_updated","chatJid":"web:home","agentId":"main","tasks":[{"missingId":1}]}"#
        #expect(HappyClawWebSocketClient.parseFrame(allBad) == nil)
    }

    @Test("REST listBackgroundTasks succeeds and gracefully degrades 404 (route-missing vs resource-missing)")
    func listBackgroundTasksSuccessAnd404Degradation() async throws {
        let baseURL = try #require(URL(string: "https://hc.example"))
        let fixtureData = try ServerFixture.data("proposed/background-tasks.full.json")
        let capturedPaths = LockedBox<[String]>([])
        let mode = LockedBox<String>("ok")

        let transport = StubHTTPTransport { request in
            let url = try #require(request.url)
            capturedPaths.withLock { $0.append(url.path) }
            switch mode.value {
            case "ok":
                return (fixtureData, try Self.makeHTTPResponse(url: url, status: 200))
            case "route404":
                return (Data(#"{"error":"Not Found"}"#.utf8), try Self.makeHTTPResponse(url: url, status: 404))
            case "session404":
                return (Data(#"{"error":"Session not found"}"#.utf8), try Self.makeHTTPResponse(url: url, status: 404))
            case "catchall200":
                return (Data(#"{"html":"fallback"}"#.utf8), try Self.makeHTTPResponse(url: url, status: 200))
            default:
                return (Data(#"{"error":"Internal error"}"#.utf8), try Self.makeHTTPResponse(url: url, status: 500))
            }
        }
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)

        let tasks = try await client.listBackgroundTasks(workspaceJid: "web:home", sessionId: "main")
        #expect(tasks.count == 3)
        #expect(capturedPaths.value.last == "/api/groups/web:home/agents/main/background-tasks")

        mode.value = "route404"
        let route404Outcome = try await client.fetchBackgroundTasksOutcome(workspaceJid: "web:home", sessionId: "main")
        #expect(route404Outcome.tasks.isEmpty)
        #expect(route404Outcome.endpointUnsupported == true)
        let route404List = try await client.listBackgroundTasks(workspaceJid: "web:home", sessionId: "main")
        #expect(route404List.isEmpty)

        mode.value = "session404"
        let session404Outcome = try await client.fetchBackgroundTasksOutcome(workspaceJid: "web:home", sessionId: "gone")
        #expect(session404Outcome.tasks.isEmpty)
        #expect(session404Outcome.endpointUnsupported == false)

        mode.value = "catchall200"
        let catchallOutcome = try await client.fetchBackgroundTasksOutcome(workspaceJid: "web:home", sessionId: "main")
        #expect(catchallOutcome.tasks.isEmpty)
        #expect(catchallOutcome.endpointUnsupported == true)

        mode.value = "error500"
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await client.listBackgroundTasks(workspaceJid: "web:home", sessionId: "main")
        }
    }

    @Test("REST fetchBackgroundTaskOutput returns tail on 200, nil on 404, and throws on 403")
    func fetchBackgroundTaskOutputContract() async throws {
        let baseURL = try #require(URL(string: "https://hc.example"))
        let fixtureData = try ServerFixture.data("proposed/background-task-output.full.json")
        let statusBox = LockedBox<Int>(200)

        let transport = StubHTTPTransport { request in
            let url = try #require(request.url)
            let code = statusBox.value
            if code == 200 {
                return (fixtureData, try Self.makeHTTPResponse(url: url, status: 200))
            }
            return (Data(#"{"error":"Background task output not available"}"#.utf8), try Self.makeHTTPResponse(url: url, status: code))
        }
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)

        let tail = try await client.fetchBackgroundTaskOutput(
            workspaceJid: "web:home",
            sessionId: "main",
            taskId: "task-bash-01"
        )
        #expect(tail?.totalBytes == 83)
        #expect(tail?.text.contains("PASS") == true)

        statusBox.value = 404
        let missing = try await client.fetchBackgroundTaskOutput(
            workspaceJid: "web:home",
            sessionId: "main",
            taskId: "task-bash-01"
        )
        #expect(missing == nil)

        statusBox.value = 403
        await #expect(throws: HappyClawAPIError.self) {
            _ = try await client.fetchBackgroundTaskOutput(
                workspaceJid: "web:home",
                sessionId: "main",
                taskId: "task-bash-01"
            )
        }
    }
}
