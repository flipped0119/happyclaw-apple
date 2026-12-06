import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

struct WorkflowTests {
    @Test func expandedHitAreaDoesNotMoveVisualCenter() {
        let small = CGRect(x: 10, y: 20, width: 18, height: 24)
        let target = HCMinimumHitTarget.rect(for: small)
        #expect(target.size == CGSize(width: 44, height: 44))
        #expect(target.midX == small.midX)
        #expect(target.midY == small.midY)
        #expect(target.contains(small))
        let wide = CGRect(x: -20, y: 0, width: 100, height: 30)
        #expect(HCMinimumHitTarget.rect(for: wide) == CGRect(x: -20, y: -7, width: 100, height: 44))
        let large = CGRect(x: 0, y: 0, width: 120, height: 60)
        #expect(HCMinimumHitTarget.rect(for: large) == large)
        #expect(HCMinimumHitTarget.rect(for: small, minimum: 0) == small)
    }
    @Test func waitCountdownHandlesFractionalDatesAndOverdue() {
        let now = Date(timeIntervalSince1970: 0)
        #expect(HCUsageWaitText.message(resumeAt: "1970-01-01T01:01:01.000Z", now: now).contains("1 小时 2 分钟"))
        #expect(HCUsageWaitText.message(resumeAt: "1970-01-01T00:00:01Z", now: now).contains("1 分钟"))
        #expect(HCUsageWaitText.message(resumeAt: "1970-01-01T00:00:00Z", now: now).contains("即将继续"))
        #expect(HCUsageWaitText.message(resumeAt: "invalid", now: now) == "已达用量上限，等待恢复")
    }
    @Test func inboxDeduplicatesQuestionsAndRunningSessions() {
        let key = "web:w#agent:s"
        var reducer = StreamTurnReducer(); reducer.start()
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "ask", toolName: "AskUserQuestion", questions: [StepQuestion(question: "确认？", options: ["确认"])]))
        var work = WorkItem(id: "work", title: "工作项", status: "open")
        work.workspaceJid = "web:w"; work.agentId = "s"; work.stage = "answer"; work.attention = "确认？"
        var approval = WorkItem(id: "approval", title: "待批准", status: "open"); approval.stage = "approval"
        let automation = AutomationItem(id: "a", name: "检查")
        var read = AutomationRunRecord(id: "read", status: "failed"); read.readAt = "today"
        let rows = PendingInbox.build(workspaces: [WorkspaceGroup(jid: "web:w", name: "工作区", folder: "w")],
            sessions: ["web:w": [SessionInfo(id: "s", name: "会话", status: "running", createdAt: ""), SessionInfo(id: "s2", name: "另一个", status: "running", createdAt: "")]],
            reducers: [key: reducer], runnerStates: [key: "running"], workItems: [work, approval], automations: [automation],
            runs: ["a": [AutomationRunRecord(id: "failed", status: "failed", summary: "连接失败"), read]])
        #expect(rows.filter { $0.kind == .question }.count == 1)
        #expect(rows.filter { $0.kind == .approval }.count == 1)
        #expect(rows.filter { $0.kind == .failure }.count == 1)
        #expect(rows.filter { $0.kind == .running }.count == 1)
        #expect(rows.first?.target == .session(key))
        #expect(rows.first?.subtitle == "工作区 · 会话")
    }
    @Test func idleSnapshotOverridesStaleSessionAndEndedWorkItems() {
        var ended = WorkItem(id: "ended", title: "已结束", status: "ended"); ended.stage = "approval"
        let rows = PendingInbox.build(workspaces: [], sessions: ["web:w": [SessionInfo(id: "s", name: "会话", status: "running", createdAt: "")]],
            reducers: [:], runnerStates: ["web:w#agent:s": "idle"], workItems: [ended], automations: [], runs: [:])
        #expect(rows.isEmpty)
    }
    @Test func settledQuestionRemainsPendingUntilNextUserMessage() {
        let question = StreamingStep(id: "q", kind: .tool, status: .done, toolName: "AskUserQuestion", questions: [StepQuestion(question: "是否发布？", options: ["是", "否"])])
        let reply = ChatMessage(id: "a", chatJid: "web:w#agent:s", sender: "bot", senderName: "Bot", content: "请确认", timestamp: "1", isFromMe: true, turnId: "turn")
        let answer = ChatMessage(id: "u", chatJid: reply.chatJid, sender: "me", senderName: "我", content: "是", timestamp: "2", isFromMe: false)
        #expect(PendingInbox.unansweredQuestion(messages: [reply], stepsByTurn: ["turn": [question]]) == "是否发布？")
        #expect(PendingInbox.unansweredQuestion(messages: [reply, answer], stepsByTurn: ["turn": [question]]) == nil)
        let rows = PendingInbox.build(workspaces: [], sessions: [:], reducers: [:], runnerStates: [:], workItems: [], automations: [], runs: [:], settledQuestions: [reply.chatJid: "是否发布？"])
        #expect(rows.count == 1)
        #expect(rows.first?.target == .session(reply.chatJid))
    }

}
