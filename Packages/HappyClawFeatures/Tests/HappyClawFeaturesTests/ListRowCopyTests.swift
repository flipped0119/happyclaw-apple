import Foundation
import Testing
import HappyClawKit
@testable import HappyClawFeatures

@Suite("List row copy")
struct ListRowCopyTests {
    @Test("An enabled automation reads as enabled, not as currently running")
    func automationStatusLabel() {
        #expect(AutomationsFeatureView.statusLabel(isActive: true) == "已启用")
        #expect(AutomationsFeatureView.statusLabel(isActive: false) == "已暂停")
    }

    @Test("The accessibility-size automation meta line joins schedule, quiet mode and next run")
    func automationMetaLine() {
        let plain = AutomationItem(id: "a", name: "日报")
        #expect(AutomationsFeatureView.metaLine(plain) == "计划任务")
        let quiet = AutomationItem(id: "b", name: "巡检", silentWhenIdle: true)
        #expect(AutomationsFeatureView.metaLine(quiet) == "计划任务 · 安静模式")
        let next = AutomationItem(id: "c", name: "周报", nextRunAt: "2026-12-14T01:00:00Z")
        #expect(AutomationsFeatureView.metaLine(next).hasPrefix("计划任务 · 下次 "))
    }

    @Test("The agent meta line falls back to the default model and keeps one separator")
    func agentMetaLine() {
        #expect(AgentsFeatureView.metaLine(model: nil, workspaceCount: 2) == "默认模型 · 2 个工作区")
        #expect(AgentsFeatureView.metaLine(model: "claude-opus-5-5", workspaceCount: 0) == "claude-opus-5-5 · 0 个工作区")
    }
}
