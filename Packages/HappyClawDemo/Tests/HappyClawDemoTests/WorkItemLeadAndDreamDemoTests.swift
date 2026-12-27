import Foundation
import HappyClawCore
import HappyClawDemo
import HappyClawKit
import Testing

@Suite("DemoHub · WorkItem Lead 详情与 Memory Auto Dream 路由")
struct WorkItemLeadAndDreamDemoTests {
    @Test("DemoHub 返回 WorkItem Lead 字段与 recentMessages，并遵守 messageLimit")
    func demoHubWorkItemDetailAndRecentMessages() async throws {
        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0))
        let client = hub.makeAPIClient()

        let detail = try await client.fetchWorkItemDetail(id: "wi-1", includeMessages: true, messageLimit: 1)
        #expect(detail.item.id == "wi-1")
        #expect(detail.item.lastEvidence != nil)
        #expect(detail.item.resolvedEvidenceStatus == .present)
        #expect(detail.item.artifacts?.isEmpty == false)
        #expect(detail.item.originSessionName != nil)
        #expect(detail.item.model == "claude-opus-4-6")
        #expect(detail.item.effort == "high")
        #expect(detail.item.delegationDepth == 1)
        #expect(detail.recentMessages.count == 1)

        let fullDetail = try await client.fetchWorkItemDetail(id: "wi-3", includeMessages: true, messageLimit: 10)
        #expect(fullDetail.item.resolvedEvidenceStatus == .missing)
        #expect(WorkItemPolicy.isMissingEvidence(fullDetail.item))
        #expect(fullDetail.recentMessages.count == 2)

        let withoutMessages = try await client.fetchWorkItemDetail(id: "wi-1", includeMessages: false)
        #expect(withoutMessages.recentMessages.isEmpty)

        // Stopping preserves model/originSessionName while marking stopped & clearing missing-evidence status
        let stopped = try await client.actOnWorkItem(id: "wi-1", approve: false)
        #expect(stopped.outcome == "stopped")
        #expect(stopped.model == "claude-opus-4-6")
        #expect(stopped.originSessionName != nil)
        #expect(stopped.resolvedEvidenceStatus == .notApplicable)
    }

    @Test("DemoHub 提供 /api/memory/workspaces/:jid/dream 只读状态路由")
    func demoHubMemoryDreamRoute() async throws {
        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0))
        let client = hub.makeAPIClient()

        let status = try #require(try await client.fetchWorkspaceMemoryDreamStatus(workspaceJid: "web:home"))
        #expect(status.workspaceJid == "web:home")
        #expect(status.config.enabled == true)
        #expect(status.config.mode == .auto)
        #expect(status.effectiveStatus == .changed)
        #expect(status.runs.count == 1)
        #expect(status.runs[0].summary?.isEmpty == false)
    }
}
