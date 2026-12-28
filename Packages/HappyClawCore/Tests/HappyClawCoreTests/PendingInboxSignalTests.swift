import HappyClawCore
import HappyClawKit
import Testing

struct PendingInboxSignalTests {
    @Test func countsAutomationsOnceWithinLatestPage() {
        var read = AutomationRunRecord(id: "read", status: "failed")
        read.readAt = "today"
        let failures = (1...50).map { AutomationRunRecord(id: String($0), status: "failed", summary: "错误 \($0)") }
        let a = AutomationItem(id: "a", name: "a")
        let rows = PendingInbox.build(workspaces: [], sessions: [:], reducers: [:], runnerStates: ["session": "running"],
            workItems: [], automations: [a, a, AutomationItem(id: "b", name: "b"), AutomationItem(id: "c", name: "c")],
            runs: ["a": [read] + failures, "b": failures, "c": [read]])
        let alerts = rows.filter { $0.kind == .failure }
        #expect(alerts.map(\.id) == ["failure-a", "failure-b"])
        #expect(alerts.map(\.occurrenceCount) == [49, 50])
        #expect(alerts.first?.subtitle == "错误 1")
        #expect(PendingInbox.actionableCount(in: rows) == 2)
        #expect(PendingInbox.runningCount(in: rows) == 1)
    }

    @Test func includesOrphanAndBlockedQuestionsOnlyOnce() {
        var reducer = StreamTurnReducer()
        reducer.start()
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "ask", toolName: "AskUserQuestion",
                                         questions: [StepQuestion(question: "继续？", options: ["是"])]))
        let rows = PendingInbox.build(workspaces: [], sessions: [:], reducers: ["web:w#agent:s": reducer],
            runnerStates: [:], workItems: [
                .init(id: "a", title: "a", status: "waiting_human", stage: "answer"),
                .init(id: "b", title: "b", status: "open", workspaceJid: "web:w", stage: "blocked"),
                .init(id: "c", title: "c", status: "open", workspaceJid: "web:w", agentId: "s", stage: "blocked"),
                .init(id: "d", title: "d", status: "open", workspaceJid: "web:w", agentId: "d", lastReport: "blocked"),
                .init(id: "e", title: "e", status: "open", attention: "需要回复"),
                .init(id: "f", title: "f", status: "ended", attention: "已处理"),
                .init(id: "g", title: "g", status: "open", attention: "  "),
                .init(id: "h", title: "h", status: "open", stage: "approval", attention: "审批")
            ], automations: [], runs: [:])
        #expect(rows.filter { $0.kind == .question }.map(\.target) == [
            .session("web:w#agent:s"), .workItem("a"), .workItem("b"), .workItem("d"), .workItem("e")
        ])
        #expect(rows.last?.kind == .approval)
        #expect(PendingInbox.actionableCount(in: rows) == 6)
    }

    @Test func badgeBoundaries() {
        #expect([-1, 0, 1, 99, 100, 999].map(PendingInbox.badgeText) == [nil, nil, "1", "99", "99+", "99+"])
    }
}
