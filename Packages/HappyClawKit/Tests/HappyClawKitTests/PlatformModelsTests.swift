import Foundation
import Testing
@testable import HappyClawKit

@Suite("PlatformModels")
struct PlatformModelsTests {
    @Test("AgentProfile decodes with safe defaults")
    func agentProfileDecodesWithDefaults() throws {
        let json = """
        {
          "id": "ag_01",
          "name": "研究助手",
          "avatar_emoji": "🧭",
          "is_built_in": false,
          "workspace_count": 3
        }
        """
        let profile = try JSONDecoder().decode(AgentProfile.self, from: Data(json.utf8))
        #expect(profile.id == "ag_01")
        #expect(profile.name == "研究助手")
        #expect(profile.avatarEmoji == "🧭")
        #expect(profile.workspaceCount == 3)
        #expect(profile.isBuiltIn == false)
        #expect(profile.tags.isEmpty)
    }

    @Test("AutomationSchedule formats human-readable summaries")
    func automationScheduleDisplaySummary() {
        let cron = AutomationSchedule(kind: "cron", cronExpr: "0 9 * * 1-5")
        #expect(cron.displaySummary == "0 9 * * 1-5")

        let interval = AutomationSchedule(kind: "interval", intervalMs: 900_000)
        #expect(interval.displaySummary == "每 15 分钟")

        let manual = AutomationSchedule(kind: "manual")
        #expect(manual.displaySummary == "手动触发")
    }

    @Test("WorkspaceMemory falls back cleanly on unknown future kinds")
    func workspaceMemoryUnknownKindFallsBackToFact() throws {
        let json = """
        {
          "id": "mem_99",
          "kind": "future_kind",
          "title": "前向兼容字段测试",
          "content": "服务端新增类型时客户端不会崩溃"
        }
        """
        let item = try JSONDecoder().decode(WorkspaceMemoryItem.self, from: Data(json.utf8))
        #expect(item.kind == .fact)
        #expect(item.revision == 1)
    }

    @Test("UsageModelStat aggregates total tokens")
    func usageModelStatComputesTotalTokens() {
        let stat = UsageModelStat(model: "claude-sonnet-4-6", inputTokens: 1200, outputTokens: 800, costUSD: 0.02)
        #expect(stat.totalTokens == 2000)
        #expect(stat.id == "claude-sonnet-4-6")
    }

    @Test("Real HappyClaw server schemas decode cleanly across domains")
    func realServerSchemasDecodeCleanly() throws {
        let agentJSON = """
        {
          "id": "ag_main",
          "name": "HappyClaw",
          "is_default": true,
          "model": "gemini-4-argon-medium",
          "updated_at": "2026-11-09T11:53:22.372Z"
        }
        """
        let agent = try JSONDecoder().decode(AgentProfile.self, from: Data(agentJSON.utf8))
        #expect(agent.isBuiltIn == true)
        #expect(agent.modelSummary == "gemini-4-argon-medium")

        let autoJSON = """
        {
          "id": "auto_1",
          "name": "网关模型巡检",
          "prompt": "",
          "scriptCommand": "npx tsx check.ts",
          "status": "active",
          "silentWhenIdle": true,
          "nextFireAt": "2026-12-05T10:15:00.000Z",
          "lastFiredAt": "2026-12-05T04:15:00.011Z",
          "lastRunStatus": "success"
        }
        """
        let automation = try JSONDecoder().decode(AutomationItem.self, from: Data(autoJSON.utf8))
        #expect(automation.nextRunAt == "2026-12-05T10:15:00.000Z")
        #expect(automation.lastRunAt == "2026-12-05T04:15:00.011Z")
        #expect(automation.prompt == "npx tsx check.ts")

        let runJSON = """
        {
          "id": "run_1",
          "status": "success",
          "firedAt": "2026-12-05T04:15:00.011Z",
          "finishedAt": "2026-12-05T04:15:05.459Z",
          "resultText": "所有检查通过",
          "silenced": true
        }
        """
        let run = try JSONDecoder().decode(AutomationRunRecord.self, from: Data(runJSON.utf8))
        #expect(run.startedAt == "2026-12-05T04:15:00.011Z")
        #expect(run.summary == "所有检查通过")
        #expect(run.silenced == true)

        let memJSON = """
        {
          "id": "wmi_1",
          "kind": "decision",
          "title": "采用 4 层 SwiftPM",
          "content": "分层解耦",
          "revision": 2,
          "updatedAt": "2026-12-01T17:25:22.104Z"
        }
        """
        let mem = try JSONDecoder().decode(WorkspaceMemoryItem.self, from: Data(memJSON.utf8))
        #expect(mem.updatedAt == "2026-12-01T17:25:22.104Z")
        #expect(mem.revision == 2)

        let sessJSON = """
        {
          "id": "sess_1",
          "name": "域名查询",
          "status": "idle",
          "created_at": "2026-12-02T05:19:33.634Z",
          "latest_message": {
            "content": "已查到域名注册信息",
            "timestamp": "2026-12-02T16:03:50.731Z"
          }
        }
        """
        let sess = try JSONDecoder().decode(SessionInfo.self, from: Data(sessJSON.utf8))
        #expect(sess.lastMessagePreview == "已查到域名注册信息")
        #expect(sess.lastActiveAt == "2026-12-02T16:03:50.731Z")
    }

    @Test("ChatMessage decodes attachments from both JSON string and array formats")
    func chatMessageDecodesAttachments() throws {
        let stringEncodedJSON = #"""
        {
          "id": "m-img-1",
          "chat_jid": "web:home#agent:main",
          "sender": "u1",
          "sender_name": "Cosine",
          "content": "",
          "timestamp": "2026-12-06T08:00:00Z",
          "is_from_me": false,
          "attachments": "[{\"type\":\"image\",\"data\":\"AQID\",\"mimeType\":\"image/jpeg\"}]"
        }
        """#
        let msg1 = try JSONDecoder().decode(ChatMessage.self, from: Data(stringEncodedJSON.utf8))
        #expect(msg1.attachments?.count == 1)
        #expect(msg1.attachments?.first?.isImage == true)
        #expect(msg1.attachments?.first?.mimeType == "image/jpeg")
        #expect(msg1.attachments?.first?.decodedData == Data([1, 2, 3]))

        let arrayJSON = #"""
        {
          "id": "m-img-2",
          "chat_jid": "web:home#agent:main",
          "sender": "u1",
          "sender_name": "Cosine",
          "content": "看这张图",
          "timestamp": "2026-12-06T08:01:00Z",
          "is_from_me": false,
          "attachments": [{"type":"image","data":"BAUG","mimeType":"image/png"}]
        }
        """#
        let msg2 = try JSONDecoder().decode(ChatMessage.self, from: Data(arrayJSON.utf8))
        #expect(msg2.attachments?.count == 1)
        #expect(msg2.attachments?.first?.mimeType == "image/png")
        #expect(msg2.attachments?.first?.decodedData == Data([4, 5, 6]))
    }

    @Test("SessionModelSelectionState exposes Web-parity trigger labels, relay passthrough, and efforts")
    func modelSelectionWebParity() {
        let official = ModelOptionItem(
            model: "claude-opus-4-6",
            displayName: "Claude Opus 4.6",
            provider: "Anthropic",
            modelConfigId: "cfg-official",
            connectionKind: .official,
            contextWindow: 1_000_000,
            efforts: ["low", "medium", "high", "max"],
            defaultEffort: "high"
        )
        let relay = ModelOptionItem(
            model: "",
            displayName: "由中转站决定",
            provider: "团队中转",
            modelConfigId: "cfg-relay",
            connectionKind: .thirdParty
        )
        let connections = [
            ModelConnectionOption(id: "cfg-official", name: "Anthropic", kind: .official, defaultModel: "claude-opus-4-6", models: [official]),
            ModelConnectionOption(id: "cfg-relay", name: "团队中转", kind: .thirdParty, defaultModel: "", models: [relay]),
        ]

        #expect(official.formattedContextWindow == "1M")
        #expect(relay.isRelayPassthrough == true)

        let defaultState = SessionModelSelectionState(
            selectedModelConfigId: nil,
            selectedModel: nil,
            selectedEffort: nil,
            defaultSource: .agent,
            defaultModelConfigId: "cfg-official",
            defaultModel: "claude-opus-4-6",
            defaultEffort: "high",
            connections: connections,
            options: [official, relay]
        )
        #expect(defaultState.isCustomSelection == false)
        #expect(defaultState.triggerLabel == "Claude Opus 4.6")
        #expect(defaultState.availableEfforts == ["low", "medium", "high", "max"])
        #expect(defaultState.effectiveEffort == "high")

        let relayState = SessionModelSelectionState(
            selectedModelConfigId: "cfg-relay",
            selectedModel: "",
            selectedEffort: nil,
            defaultModelConfigId: nil,
            defaultModel: nil,
            defaultEffort: nil,
            connections: connections,
            options: [official, relay]
        )
        #expect(relayState.isCustomSelection == true)
        #expect(relayState.isSelected(option: relay) == true)
        #expect(relayState.triggerLabel == "团队中转")
    }
}
