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
    public let occurrenceCount: Int
    public let unreadFailureRunIDs: [String]

    public init(id: String, kind: Kind, title: String, subtitle: String, target: Target,
                occurrenceCount: Int = 1, unreadFailureRunIDs: [String] = []) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.target = target
        self.occurrenceCount = occurrenceCount
        self.unreadFailureRunIDs = unreadFailureRunIDs
    }
}
public enum PendingInbox {
    public static func actionableCount(in items: [PendingInboxItem]) -> Int {
        items.count - runningCount(in: items)
    }

    public static func runningCount(in items: [PendingInboxItem]) -> Int {
        items.lazy.filter { $0.kind == .running }.count
    }

    public static func badgeText(for count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : String(count)
    }

    public static func build(workspaces: [WorkspaceGroup], sessions: [String: [SessionInfo]],
                             reducers: [String: StreamTurnReducer], runnerStates: [String: String],
                             workItems: [WorkItem], automations: [AutomationItem],
                             runs: [String: [AutomationRunRecord]], settledQuestions: [String: String] = [:],
                             hasSyncedActiveRunSnapshot: Bool = false) -> [PendingInboxItem] {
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
                let title = HCPlainMarkdownFormatter.displayText(question.questions?.first?.question) ?? "智能体等待你回答"
                result.append(PendingInboxItem(id: "question-" + key, kind: .question,
                    title: title, subtitle: sessionName(key), target: .session(key)))
            }
        }
        for (key, question) in settledQuestions where !questionSessions.contains(key) {
            questionSessions.insert(key)
            let title = HCPlainMarkdownFormatter.displayText(question as String?) ?? "智能体等待你回答"
            result.append(PendingInboxItem(id: "question-" + key, kind: .question,
                title: title, subtitle: sessionName(key), target: .session(key)))
        }
        for item in workItems where !WorkItemPolicy.isEnded(item) {
            let key = item.workspaceJid.flatMap { jid in item.agentId.map { SessionAddress.runtimeJid(workspaceJid: jid, sessionId: $0) } }
            let blocked = item.stage == "blocked" || item.lastReport == "blocked"
                || item.attention?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            if item.stage == "answer" || (blocked && !item.needsApproval) {
                if let key, !questionSessions.insert(key).inserted { continue }
                let title = HCPlainMarkdownFormatter.displayText(item.attention)
                    ?? HCPlainMarkdownFormatter.displayText(item.title as String?)
                    ?? "工作项提问"
                result.append(PendingInboxItem(id: "work-question-" + item.id, kind: .question, title: title,
                    subtitle: item.workspaceName ?? "工作项提问", target: .workItem(item.id)))
            } else if item.needsApproval {
                let title = HCPlainMarkdownFormatter.displayText(item.title as String?) ?? "待批准工作项"
                result.append(PendingInboxItem(id: "approval-" + item.id, kind: .approval,
                    title: title,
                    subtitle: item.workspaceName ?? "待批准工作项", target: .workItem(item.id)))
            }
        }
        var seenAutomations = Set<String>()
        for automation in automations where seenAutomations.insert(automation.id).inserted {
            // Recent ledger page only; read failures disappear from the pending count.
            let failures = (runs[automation.id] ?? []).prefix(50).filter { $0.isFailure && $0.readAt == nil }
            if let run = failures.first {
                let subtitle = HCPlainMarkdownFormatter.displayText(run.failure)
                    ?? HCPlainMarkdownFormatter.displayText(run.summary)
                    ?? "运行失败"
                result.append(PendingInboxItem(
                    id: "failure-" + automation.id, kind: .failure, title: automation.name,
                    subtitle: subtitle, target: .automation(automation.id),
                    occurrenceCount: failures.count, unreadFailureRunIDs: failures.map(\.id)
                ))
            }
        }
        var running = Set(runnerStates.filter { $0.value == "running" }.keys)
        running.formUnion(reducers.filter { $0.value.isStreaming }.keys)
        if !hasSyncedActiveRunSnapshot {
            for (jid, list) in sessions {
                for session in list where session.status == "running" {
                    let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: session.id)
                    if runnerStates[key] != "idle" { running.insert(key) }
                }
            }
        }
        for key in running where !questionSessions.contains(key) {
            result.append(PendingInboxItem(id: "running-" + key, kind: .running, title: "正在运行", subtitle: sessionName(key), target: .session(key)))
        }
        return result.sorted { $0.kind.rawValue == $1.kind.rawValue ? $0.id < $1.id : $0.kind.rawValue < $1.kind.rawValue }
    }
    /// There is no separate answer channel: the next user message answers an AskUserQuestion.
    public static func unansweredQuestion(messages: [ChatMessage], stepsByTurn: [String: [StreamingStep]]) -> String? {
        settledQuestion(messages: messages, stepsByTurn: stepsByTurn)?.title
    }

    /// The unanswered question and the `ingest_sequence` of the message that asked it (nil for a row that
    /// only arrived over the socket, i.e. newer than any REST read).
    public static func settledQuestion(messages: [ChatMessage], stepsByTurn: [String: [StreamingStep]]) -> LocalSettledQuestion? {
        settledQuestion(messages: messages) { stepsByTurn[$0] }
    }

    /// Looks steps up only for the trailing replies it reads (it stops at the last user message), so
    /// a caller need not resolve every turn of a long history first: the inbox badge did that for
    /// every message of every session on each streamed batch.
    public static func settledQuestion(
        messages: [ChatMessage], steps stepsForTurn: (String) -> [StreamingStep]?
    ) -> LocalSettledQuestion? {
        for message in messages.reversed() where !message.isHiddenFollowUpInTimeline {
            if !message.isFromMe { return nil }
            let steps = message.turnId.flatMap(stepsForTurn) ?? message.steps ?? []
            if let question = steps.last(where: { $0.toolName == "AskUserQuestion" && !($0.questions?.isEmpty ?? true) }) {
                return LocalSettledQuestion(title: question.questions?.first?.question, ingestSequence: message.ingestSequence)
            }
        }
        return nil
    }

    public struct LocalSettledQuestion: Sendable, Equatable {
        public let title: String?
        public let ingestSequence: Int?
        public init(title: String?, ingestSequence: Int?) { self.title = title; self.ingestSequence = ingestSequence }
    }

    public struct ServerOpenQuestion: Sendable, Equatable {
        public let title: String
        public let turnId: String?
        public init(title: String, turnId: String?) { self.title = title; self.turnId = turnId }
    }

    /// Questions to list as settled. Without a server list (`server == nil`: an older server) the local scan
    /// decides alone, as before. With one, the server says which questions are open: a local question counts
    /// only for a session the server lists, or when it arrived over the socket after the last REST read; a
    /// server question is dropped once a later user message is known locally (answered before the next poll).
    public static func mergedSettledQuestions(
        local: [String: LocalSettledQuestion],
        server: [String: ServerOpenQuestion]?,
        messagesByKey: [String: [ChatMessage]]
    ) -> [String: String] {
        var result: [String: String] = [:]
        guard let server else {
            for (key, question) in local { if let title = question.title { result[key] = title } }
            return result
        }
        for (key, question) in local {
            guard let title = question.title else { continue }
            if server[key] != nil || question.ingestSequence == nil { result[key] = title }
        }
        for (key, question) in server where result[key] == nil {
            if !isAnsweredLocally(turnId: question.turnId, messages: messagesByKey[key] ?? []) { result[key] = question.title }
        }
        return result
    }

    /// A user message follows the reply of `turnId`: the question was answered.
    public static func isAnsweredLocally(turnId: String?, messages: [ChatMessage]) -> Bool {
        guard let turnId, let index = messages.lastIndex(where: { $0.turnId == turnId && $0.isFromMe }) else { return false }
        return messages[messages.index(after: index)...].contains { !$0.isFromMe && !$0.isHiddenFollowUpInTimeline }
    }

}
