import Foundation
import HappyClawKit

public struct PendingInboxItem: Identifiable, Sendable, Equatable {
    public enum Kind: Int, Sendable { case question, approval, failure, running }
    public enum Target: Sendable, Equatable { case session(String), workItem(String), automation(String) }
    public let id: String
    public let kind: Kind
    public let title: String
    public let subtitle: String
    public let target: Target
}
public enum PendingInbox {
    public static func build(workspaces: [WorkspaceGroup], sessions: [String: [SessionInfo]],
                             reducers: [String: StreamTurnReducer], runnerStates: [String: String],
                             workItems: [WorkItem], automations: [AutomationItem],
                             runs: [String: [AutomationRunRecord]], settledQuestions: [String: String] = [:]) -> [PendingInboxItem] {
        var result: [PendingInboxItem] = []
        var questionSessions: Set<String> = []
        func sessionName(_ key: String) -> String {
            let (jid, sid) = SessionAddress.split(key)
            let workspace = workspaces.first { $0.jid == jid }?.name ?? jid
            return workspace + " · " + (sessions[jid]?.first { $0.id == sid }?.name ?? "会话")
        }
        for (key, reducer) in reducers where reducer.isStreaming {
            if let question = reducer.steps.last(where: { $0.toolName == "AskUserQuestion" && $0.status == .running }) {
                questionSessions.insert(key)
                result.append(PendingInboxItem(id: "question-" + key, kind: .question,
                    title: question.questions?.first?.question ?? "智能体等待你回答", subtitle: sessionName(key), target: .session(key)))
            }
        }
        for (key, question) in settledQuestions where !questionSessions.contains(key) {
            questionSessions.insert(key)
            result.append(PendingInboxItem(id: "question-" + key, kind: .question,
                title: question, subtitle: sessionName(key), target: .session(key)))
        }
        for item in workItems where !item.isEnded {
            let key = item.workspaceJid.flatMap { jid in item.agentId.map { SessionAddress.runtimeJid(workspaceJid: jid, sessionId: $0) } }
            if item.stage == "answer", let key, !questionSessions.contains(key) {
                questionSessions.insert(key)
                result.append(PendingInboxItem(id: "work-question-" + item.id, kind: .question, title: item.attention ?? item.title,
                    subtitle: item.workspaceName ?? "工作项提问", target: .workItem(item.id)))
            } else if item.needsApproval {
                result.append(PendingInboxItem(id: "approval-" + item.id, kind: .approval, title: item.title,
                    subtitle: item.workspaceName ?? "待批准工作项", target: .workItem(item.id)))
            }
        }
        for automation in automations {
            // Recent ledger page only; read failures disappear from the pending count.
            for run in (runs[automation.id] ?? []).prefix(50) where run.isFailure && run.readAt == nil {
                result.append(PendingInboxItem(id: "failure-" + automation.id + "-" + run.id, kind: .failure, title: automation.name,
                    subtitle: run.failure ?? run.summary ?? "运行失败", target: .automation(automation.id)))
            }
        }
        var running = Set(runnerStates.filter { $0.value == "running" }.keys)
        running.formUnion(reducers.filter { $0.value.isStreaming }.keys)
        for (jid, list) in sessions {
            for session in list where session.status == "running" {
                let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: session.id)
                if runnerStates[key] != "idle" { running.insert(key) }
            }
        }
        for key in running where !questionSessions.contains(key) {
            result.append(PendingInboxItem(id: "running-" + key, kind: .running, title: "正在运行", subtitle: sessionName(key), target: .session(key)))
        }
        return result.sorted { $0.kind.rawValue == $1.kind.rawValue ? $0.id < $1.id : $0.kind.rawValue < $1.kind.rawValue }
    }
    /// There is no separate answer channel: the next user message answers an AskUserQuestion.
    public static func unansweredQuestion(messages: [ChatMessage], stepsByTurn: [String: [StreamingStep]]) -> String? {
        for message in messages.reversed() where !message.isHiddenFollowUpInTimeline {
            if !message.isFromMe { return nil }
            let steps = message.turnId.flatMap { stepsByTurn[$0] } ?? message.steps ?? []
            if let question = steps.last(where: { $0.toolName == "AskUserQuestion" && !($0.questions?.isEmpty ?? true) }) {
                return question.questions?.first?.question
            }
        }
        return nil
    }

}
