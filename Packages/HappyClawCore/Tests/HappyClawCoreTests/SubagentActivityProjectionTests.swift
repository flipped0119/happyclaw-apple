import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

@Suite("Subagent activity")
struct SubagentActivityProjectionTests {
    private func task(_ status: SessionBackgroundTaskStatus = .running) -> SessionBackgroundTask {
        .init(id: "a", taskType: "local_agent", title: "Explore", status: status,
              startedAt: 1, updatedAt: 2, lastToolName: "Read", subagentType: "Explore")
    }

    @Test("Concurrent tools, skill labels, progress, completion and notification")
    func lifecycle() {
        var live = HCLiveSubagentTaskState(taskId: "a")
        live.apply(.init(eventType: "tool_use_start", toolUseId: "1", toolName: "Skill",
                         skillName: "audit", toolInputSummary: "ci", subagentType: "Plan"), nowMs: 1)
        live.apply(.init(eventType: "tool_use_start", toolUseId: "2", toolName: "Bash"), nowMs: 2)
        live.apply(.init(eventType: "tool_progress", toolUseId: "1", toolInputSummary: "tests", elapsedSeconds: 2.3), nowMs: 3)
        #expect(live.activeTools.count == 2)
        #expect(live.activeTools.first?.skillName == "audit")
        #expect(live.activeTools.first?.elapsedSeconds == 2.3)
        #expect(live.activeTools.first?.toolInputSummary == "tests")
        #expect(live.lastToolName == "Bash")
        #expect(live.recentTools.first?.isSkill == true)
        #expect(live.recentTools.first?.text.contains("audit") == true)
        #expect(live.subagentType == "Plan")
        live.apply(.init(eventType: "tool_use_end", toolUseId: "1"), nowMs: 4)
        #expect(live.activeTools.map(\.id) == ["2"])
        live.apply(.init(eventType: "tool_result", toolUseId: "2"), nowMs: 5)
        #expect(live.activeTools.isEmpty)
        live.apply(.init(eventType: "tool_use_start", toolUseId: "3", toolName: "Read"), nowMs: 6)
        live.apply(.init(eventType: "task_notification", taskId: "a", taskResult: " done "), nowMs: 7)
        #expect(live.activeTools.isEmpty)
        #expect(live.finalResult == "done")
        #expect(live.updatedAtMs == 7)
    }

    @Test("Live tool completion supersedes a stale active trace", arguments: ["tool_use_end", "tool_result"])
    func completedToolDoesNotReappear(eventType: String) {
        let trace = BackgroundTaskSubagentTrace(activeTools: [.init(toolUseId: "1", toolName: "Read")])
        var live = HCLiveSubagentTaskState(taskId: "a")
        func projected() -> [BackgroundTaskSubagentTool] {
            HCSubagentActivityProjection.project(task: task(), liveState: live, serverTrace: trace).activeTools
        }
        #expect(projected() == trace.activeTools)
        live.apply(.init(eventType: eventType, toolUseId: "1"), nowMs: 1)
        #expect(live.endedToolIds.contains("1"))
        #expect(projected().isEmpty)
        live.apply(.init(eventType: "tool_use_start", toolUseId: "1", toolName: "Write"), nowMs: 2)
        #expect(live.endedToolIds.isEmpty)
        #expect(projected().first?.toolName == "Write")
        live.apply(.init(eventType: "task_notification"), nowMs: 3)
        #expect(projected().isEmpty)
    }

    @Test("Legacy plain-text logs fill only missing trace and live output")
    func legacyOutputFallback() {
        let live = HCLiveSubagentTaskState(taskId: "a")
        let legacy = HCSubagentActivityProjection.project(
            task: task(), liveState: live, serverTrace: nil, fallbackOutputText: " legacy log\n"
        )
        #expect(legacy.hasContent)
        #expect(!legacy.isFromLiveStream)
        #expect(legacy.primaryOutputText == "legacy log")
        let blank = HCSubagentActivityProjection.project(
            task: task(), liveState: nil, serverTrace: nil, fallbackOutputText: " \n"
        )
        #expect(!blank.hasContent)
        let retained = HCSubagentActivityProjection.project(
            task: task(), liveState: live, serverTrace: .init(finalResult: "done"), fallbackOutputText: "log"
        )
        #expect(retained.primaryOutputText == "done")
        #expect(retained.textTail.isEmpty)
    }

    @Test("Bounded tails preserve newest text and first 16K of final result")
    func bounds() {
        var live = HCLiveSubagentTaskState(taskId: "a")
        for index in 0..<25 {
            live.apply(.init(eventType: "tool_use_start", toolUseId: "\(index)", toolName: "Read"), nowMs: 1)
        }
        #expect(live.activeTools.count == 10)
        #expect(live.activeTools.first?.id == "15")
        #expect(live.recentTools.count == 20)
        #expect(Set(live.recentTools.map(\.id)).count == 20)
        let long = String(repeating: "读", count: 16_001)
        for type in ["thinking_delta", "text_delta"] {
            live.apply(.init(eventType: type, text: long), nowMs: 2)
            live.apply(.init(eventType: type, text: "尾"), nowMs: 3)
        }
        #expect(live.thinkingTail.count == 4_000)
        #expect(live.thinkingTail.hasSuffix("尾"))
        #expect(live.textTail.count == 8_000)
        #expect(live.textTail.hasSuffix("尾"))
        live.apply(.init(eventType: "task_notification", taskResult: "首" + long), nowMs: 4)
        #expect(live.finalResult?.count == 16_000)
        #expect(live.finalResult?.hasPrefix("首") == true)
    }

    @Test("Field-level fallback after re-entry, terminal filtering and result precedence")
    func fallback() {
        let trace = BackgroundTaskSubagentTrace(
            activeTools: [.init(toolUseId: "1", toolName: "Read")],
            recentTools: [.init(id: "r", text: "recent")], thinkingTail: "thought",
            textTail: " server ", finalResult: " retained "
        )
        var live = HCLiveSubagentTaskState(taskId: "a")
        live.apply(.init(eventType: "text_delta", text: " live "), nowMs: 2)
        live.apply(.init(eventType: "thinking_delta", text: "   "), nowMs: 3)
        let running = HCSubagentActivityProjection.project(task: task(), liveState: live, serverTrace: trace)
        #expect(running.activeTools == trace.activeTools)
        #expect(running.recentTools == trace.recentTools)
        #expect(running.thinkingTail == "thought")
        #expect(running.textTail == " live ")
        #expect(running.subagentType == "Explore")
        #expect(running.lastToolName == "Read")
        #expect(running.isFromLiveStream)
        let ended = task(.completed)
        let retained = HCSubagentActivityProjection.project(task: ended, liveState: live, serverTrace: trace)
        #expect(retained.activeTools.isEmpty)
        #expect(retained.primaryOutputText == "retained")
        let body = BackgroundTaskSubagentTrace(textTail: " server ", finalResult: " ")
        #expect(HCSubagentActivityProjection.project(task: ended, liveState: live, serverTrace: body).primaryOutputText == "live")
        let reopened = HCSubagentActivityProjection.project(task: ended, liveState: nil, serverTrace: body)
        #expect(reopened.primaryOutputText == "server")
        #expect(reopened.hasContent)
        #expect(!reopened.isFromLiveStream)
        live.apply(.init(eventType: "task_notification", taskResult: " final "), nowMs: 4)
        #expect(HCSubagentActivityProjection.project(task: ended, liveState: live, serverTrace: trace).primaryOutputText == "final")
        let empty = HCSubagentActivityProjection.project(task: ended, liveState: nil, serverTrace: nil)
        #expect(!empty.hasContent)
        #expect(empty.primaryOutputText == nil)
    }
}
