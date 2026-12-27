import Foundation
import Testing
@testable import HappyClawKit

@Suite("WorkItem Lead 模式 & Workspace Memory Auto Dream 协议解码")
struct WorkItemLeadAndDreamTests {
    private let baseURL = URL(string: "https://claw.example.com")!

    private func makeClient(transport: StubHTTPTransport) -> HappyClawAPIClient {
        HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", transport: transport)
    }

    // MARK: - WorkItem Backward Compatibility & Lead Fields

    @Test("WorkItem 向后兼容旧版最小缓存，并同时支持 camelCase 与 snake_case Lead 字段及 mandate.delegationDepth")
    func workItemBackwardCompatAndLeadFields() throws {
        let legacyJSON = #"{"id":"w-old","title":"旧任务","status":"open"}"#
        let legacy = try JSONDecoder().decode(WorkItem.self, from: Data(legacyJSON.utf8))
        #expect(legacy.id == "w-old")
        #expect(legacy.lastEvidence == nil)
        #expect(legacy.evidenceStatus == nil)
        #expect(legacy.artifacts == nil)
        #expect(legacy.originSessionName == nil)
        #expect(legacy.model == nil)
        #expect(legacy.effort == nil)
        #expect(legacy.delegationDepth == nil)
        #expect(legacy.lastReport == nil)
        #expect(legacy.outcome == nil)
        #expect(legacy.resolvedEvidenceStatus == .notApplicable)

        let snakeJSON = """
        {
          "id": "w-snake",
          "title": "Snake 兼容",
          "status": "ended",
          "outcome": "completed",
          "origin": "delegated",
          "last_report": "ready",
          "last_summary": "完成",
          "last_evidence": "swift test -> passed",
          "evidence_status": "present",
          "artifacts_json": "[\\"a.swift\\",\\"b.swift\\"]",
          "origin_session_name": "主会话",
          "worker_model": "claude-opus-4-6",
          "worker_effort": "high",
          "mandate": { "delegation_depth": 3 }
        }
        """
        let snake = try JSONDecoder().decode(WorkItem.self, from: Data(snakeJSON.utf8))
        #expect(snake.summary == "完成")
        #expect(snake.lastReport == "ready")
        #expect(snake.outcome == "completed")
        #expect(snake.lastEvidence == "swift test -> passed")
        #expect(snake.evidenceStatus == "present")
        #expect(snake.resolvedEvidenceStatus == .present)
        #expect(snake.artifacts == ["a.swift", "b.swift"])
        #expect(snake.originSessionName == "主会话")
        #expect(snake.model == "claude-opus-4-6")
        #expect(snake.effort == "high")
        #expect(snake.delegationDepth == 3)

        // Round-trip encode/decode preserves every Lead field
        let encoded = try JSONEncoder().encode(snake)
        let roundTripped = try JSONDecoder().decode(WorkItem.self, from: encoded)
        #expect(roundTripped == snake)
    }

    @Test("WorkEvidenceStatus 缺失时按服务端规则推导，未知值安全回退为 not_applicable")
    func evidenceStatusDerivationAndUnknownFallback() throws {
        let missing = WorkItem(
            id: "w-miss", title: "缺证据", status: "ended",
            origin: "delegated", lastEvidence: "   ", lastReport: "ready", outcome: "completed"
        )
        #expect(missing.resolvedEvidenceStatus == .missing)

        let present = WorkItem(
            id: "w-ok", title: "有证据", status: "ended",
            origin: "delegated", lastEvidence: "npm test passed", lastReport: "ready", outcome: "completed"
        )
        #expect(present.resolvedEvidenceStatus == .present)

        let stopped = WorkItem(
            id: "w-stop", title: "已停止", status: "ended",
            origin: "delegated", lastEvidence: nil, lastReport: "ready", outcome: "stopped"
        )
        #expect(stopped.resolvedEvidenceStatus == .notApplicable)

        let teamItem = WorkItem(
            id: "w-team", title: "团队项", status: "ended",
            origin: "team", lastEvidence: nil, lastReport: "ready", outcome: "completed"
        )
        #expect(teamItem.resolvedEvidenceStatus == .notApplicable)

        let unknownEnum = try JSONDecoder().decode(WorkEvidenceStatus.self, from: Data(#""future_status""#.utf8))
        #expect(unknownEnum == .notApplicable)

        // Unknown future non-empty evidenceStatus on WorkItem must NOT fall back to derive() and trigger false .missing!
        let futureServerItem = WorkItem(
            id: "w-waived", title: "未来豁免态", status: "ended",
            origin: "delegated", lastEvidence: nil, evidenceStatus: "waived",
            lastReport: "ready", outcome: "completed"
        )
        #expect(futureServerItem.resolvedEvidenceStatus == .notApplicable)
    }

    @Test("GET /api/work-items/:id 携带 includeMessages 与 messageLimit，兼容旧服务端缺省字段与畸形消息")
    func fetchWorkItemDetailContractAndFallback() async throws {
        let transport = StubHTTPTransport()
        let fixtureData = try ServerFixture.payloadData("work-item.detail.full.json")
        transport.handler = { request in
            #expect(request.url?.path == "/api/work-items/wi_lead_detail_1")
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            #expect(items.first(where: { $0.name == "includeMessages" })?.value == "1")
            #expect(items.first(where: { $0.name == "messageLimit" })?.value == "30")
            return StubHTTPTransport.response(for: request, status: 200, data: fixtureData)
        }
        let client = makeClient(transport: transport)
        let detail = try await client.fetchWorkItemDetail(id: "wi_lead_detail_1", includeMessages: true, messageLimit: 99)
        #expect(detail.item.id == "wi_lead_detail_1")
        #expect(detail.item.resolvedEvidenceStatus == .present)
        #expect(detail.item.lastEvidence?.contains("8/8 SwiftPM") == true)
        #expect(detail.item.artifacts?.count == 2)
        #expect(detail.item.originSessionName == "主对话 · Lead 调度")
        #expect(detail.item.model == "claude-opus-4-6")
        #expect(detail.item.effort == "high")
        #expect(detail.item.delegationDepth == 2)
        #expect(detail.item.lastReport == "ready")
        #expect(detail.item.outcome == "completed")
        #expect(detail.recentMessages.count == 2)
        #expect(detail.recentMessages[0].role == "user")
        #expect(detail.recentMessages[1].senderName == "Worker")

        // Legacy server without recentMessages + malformed element resilience
        let legacyBody = Data(#"{"item":{"id":"wi-legacy","title":"旧服务端","status":"open"}}"#.utf8)
        transport.handler = { request in
            StubHTTPTransport.response(for: request, status: 200, data: legacyBody)
        }
        let legacyDetail = try await client.fetchWorkItemDetail(id: "wi-legacy")
        #expect(legacyDetail.item.id == "wi-legacy")
        #expect(legacyDetail.recentMessages.isEmpty)

        let partialBody = Data(#"{"item":{"id":"wi-partial","title":"部分畸形","status":"open"},"recentMessages":[{"broken":true},{"id":"ok-1","role":"assistant","text":"有效消息"}]}"#.utf8)
        transport.handler = { request in
            StubHTTPTransport.response(for: request, status: 200, data: partialBody)
        }
        let partialDetail = try await client.fetchWorkItemDetail(id: "wi-partial")
        #expect(partialDetail.recentMessages.count == 1)
        #expect(partialDetail.recentMessages[0].id == "ok-1")
        #expect(partialDetail.recentMessages[0].senderName == "Worker")

        // Non-array recentMessages degrades safely to [] without failing detail decode
        let badTypeBody = Data(#"{"item":{"id":"wi-bad-type","title":"类型容错","status":"open"},"recentMessages":"not-an-array"}"#.utf8)
        transport.handler = { request in
            StubHTTPTransport.response(for: request, status: 200, data: badTypeBody)
        }
        let badTypeDetail = try await client.fetchWorkItemDetail(id: "wi-bad-type")
        #expect(badTypeDetail.item.id == "wi-bad-type")
        #expect(badTypeDetail.recentMessages.isEmpty)

        // Snake_case recent_messages + sender_name/content/created_at fallback + duplicate ID deduplication
        let snakeMessagesBody = Data("""
        {
          "item": { "id": "wi-snake-msg", "title": "Snake 消息", "status": "open" },
          "recent_messages": [
            { "id": "m-dup", "role": "user", "sender_name": "Lead", "content": "首次内容", "created_at": "2026-12-26T00:01:00Z" },
            { "id": "m-dup", "role": "user", "sender_name": "Lead", "content": "重复内容", "created_at": "2026-12-26T00:01:00Z" },
            { "id": "m-2", "role": "assistant", "content": "已完成", "created_at": "2026-12-26T00:02:00Z" }
          ]
        }
        """.utf8)
        transport.handler = { request in
            StubHTTPTransport.response(for: request, status: 200, data: snakeMessagesBody)
        }
        let snakeDetail = try await client.fetchWorkItemDetail(id: "wi-snake-msg")
        #expect(snakeDetail.recentMessages.map(\.id) == ["m-dup", "m-2"])
        #expect(snakeDetail.recentMessages[0].senderName == "Lead")
        #expect(snakeDetail.recentMessages[0].text == "首次内容")
        #expect(snakeDetail.recentMessages[0].timestamp == "2026-12-26T00:01:00Z")
        #expect(snakeDetail.recentMessages[1].senderName == "Worker")
    }

    // MARK: - Workspace Memory Auto Dream Status

    @Test("GET /api/memory/workspaces/:jid/dream 契约样本解码与未知枚举容错")
    func workspaceMemoryDreamContractDecoding() async throws {
        let transport = StubHTTPTransport()
        let fixtureData = try ServerFixture.payloadData("memory.dream.full.json")
        transport.handler = { request in
            #expect(request.url?.path.removingPercentEncoding == "/api/memory/workspaces/web:home-u1/dream")
            return StubHTTPTransport.response(for: request, status: 200, data: fixtureData)
        }
        let client = makeClient(transport: transport)
        let status = try #require(try await client.fetchWorkspaceMemoryDreamStatus(workspaceJid: "web:home-u1"))
        #expect(status.workspaceJid == "web:home-u1")
        #expect(status.config.enabled == true)
        #expect(status.config.mode == .propose)
        #expect(status.config.modelConfigId == "cfg-dream")
        #expect(status.config.model == "claude-sonnet-4-6")
        #expect(status.config.minHours == 24)
        #expect(status.config.minSessions == 3)
        #expect(status.state.lastConsolidatedAt == "2026-12-25T16:30:00.000Z")
        #expect(status.state.lastStatus == .changed)
        #expect(status.state.running == false)
        #expect(status.effectiveStatus == .changed)
        #expect(status.metrics?.activeMemoryCount == 24)
        #expect(status.metrics?.pendingSessions == 2)
        #expect(status.metrics?.gate?.reason == "insufficient_sessions")
        #expect(status.runs.count == 1)
        #expect(status.runs[0].stats?.updated == 2)
        #expect(status.runs[0].undoState == .available)

        // Unknown future enums & malformed run entry degrade safely
        let forwardJSON = """
        {
          "workspaceJid": "web:future",
          "config": { "enabled": true, "mode": "future_mode" },
          "state": { "lastStatus": "future_state", "running": true },
          "runs": [
            { "missing_id": true },
            { "id": "r-1", "status": "future_run", "undoState": "future_undo" }
          ]
        }
        """
        let forward = try JSONDecoder().decode(WorkspaceMemoryDreamStatus.self, from: Data(forwardJSON.utf8))
        #expect(forward.config.mode == .unknown)
        #expect(forward.state.lastStatus == .unknown)
        #expect(forward.effectiveStatus == .running)
        #expect(forward.runs.count == 1)
        #expect(forward.runs[0].status == .unknown)
        #expect(forward.runs[0].undoState == .unknown)

        // Snake-case MemoryDreamRunStats decoding
        let snakeStatsJSON = """
        {
          "active_before": 10,
          "active_after": 8,
          "sessions_scanned": 4,
          "messages_inspected": 30,
          "created": 1,
          "updated": 2,
          "superseded": 1,
          "forgotten": 2,
          "proposed": 0,
          "dropped_invalid": 1,
          "dropped_unverified": 2,
          "circuit_broken": true
        }
        """
        let snakeStats = try JSONDecoder().decode(MemoryDreamRunStats.self, from: Data(snakeStatsJSON.utf8))
        #expect(snakeStats.activeBefore == 10)
        #expect(snakeStats.activeAfter == 8)
        #expect(snakeStats.sessionsScanned == 4)
        #expect(snakeStats.messagesInspected == 30)
        #expect(snakeStats.droppedInvalid == 1)
        #expect(snakeStats.droppedUnverified == 2)
        #expect(snakeStats.circuitBroken == true)
    }

    @Test("Auto Dream defaults to opt-in proposals and normalizes model overrides")
    func dreamModelOverrides() throws {
        let defaults = try JSONDecoder().decode(MemoryDreamConfig.self, from: Data("{}".utf8))
        #expect(defaults == MemoryDreamConfig())
        #expect(!defaults.enabled)
        #expect(defaults.mode == .propose)
        let snake = Data(#"{"model_config_id":" cfg ","model":" small "}"#.utf8)
        let override = try JSONDecoder().decode(MemoryDreamConfig.self, from: snake)
        #expect(override.modelConfigId == "cfg")
        #expect(override.model == "small")
        #expect(override.mode == .propose)
        let encoded = try JSONEncoder().encode(override)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["modelConfigId"] as? String == "cfg")
        #expect(object["model"] as? String == "small")
        #expect(object["model_config_id"] == nil)
        let whitespace = Data(#"{"modelConfigId":"   ","model":"\n"}"#.utf8)
        #expect(try JSONDecoder().decode(MemoryDreamConfig.self, from: whitespace) == defaults)
        #expect(MemoryDreamConfig(modelConfigId: " ", model: "\t") == defaults)
    }

    @Test("Auto Dream 接口对 403/404/503 安全返回 nil，对 500 保留可恢复错误", arguments: [403, 404, 405, 501, 503])
    func workspaceMemoryDreamGracefulNilStatuses(statusCode: Int) async throws {
        let transport = StubHTTPTransport()
        transport.handler = { request in
            StubHTTPTransport.response(
                for: request,
                status: statusCode,
                data: Data(#"{"error":"unavailable"}"#.utf8)
            )
        }
        let client = makeClient(transport: transport)
        let result = try await client.fetchWorkspaceMemoryDreamStatus(workspaceJid: "web:alpha")
        #expect(result == nil)
    }

    @Test("Auto Dream preserves conflicts, invalid overrides and internal errors", arguments: [409, 422, 500])
    func workspaceMemoryDreamThrowsOnServerFailure(statusCode: Int) async throws {
        let transport = StubHTTPTransport()
        transport.handler = { request in
            StubHTTPTransport.response(
                for: request,
                status: statusCode,
                data: Data(#"{"error":"dream error"}"#.utf8)
            )
        }
        let client = makeClient(transport: transport)
        do {
            _ = try await client.fetchWorkspaceMemoryDreamStatus(workspaceJid: "web:alpha")
            Issue.record("Expected a server error")
        } catch let HappyClawAPIError.serverError(status, message, _, _, _) {
            #expect(status == statusCode)
            #expect(message == "dream error")
        }
    }
}
