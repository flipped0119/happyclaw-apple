import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

struct PendingQuestionsMergeTests {
    private let key = "web:w#agent:s"
    private func reply(turn: String) -> ChatMessage {
        ChatMessage(id: "a-\(turn)", chatJid: key, sender: "bot", senderName: "Bot", content: "请确认", timestamp: "1", isFromMe: true, turnId: turn)
    }
    private var answer: ChatMessage {
        ChatMessage(id: "u", chatJid: key, sender: "me", senderName: "我", content: "是", timestamp: "2", isFromMe: false)
    }

    @Test func withoutServerListLocalScanDecides() {
        let local = [key: PendingInbox.LocalSettledQuestion(title: "是否发布？", ingestSequence: 7)]
        #expect(PendingInbox.mergedSettledQuestions(local: local, server: nil, messagesByKey: [:]) == [key: "是否发布？"])
    }

    @Test func serverListDropsRestQuestionsItDoesNotList() {
        let local = [key: PendingInbox.LocalSettledQuestion(title: "旧问题", ingestSequence: 7)]
        #expect(PendingInbox.mergedSettledQuestions(local: local, server: [:], messagesByKey: [:]).isEmpty)
    }

    @Test func socketOnlyQuestionNewerThanServerListStays() {
        let local = [key: PendingInbox.LocalSettledQuestion(title: "新问题", ingestSequence: nil)]
        #expect(PendingInbox.mergedSettledQuestions(local: local, server: [:], messagesByKey: [:]) == [key: "新问题"])
    }

    @Test func serverQuestionShownUntilAnsweredLocally() {
        let server = [key: PendingInbox.ServerOpenQuestion(title: "是否发布？", turnId: "t")]
        #expect(PendingInbox.mergedSettledQuestions(local: [:], server: server, messagesByKey: [:]) == [key: "是否发布？"])
        #expect(PendingInbox.mergedSettledQuestions(local: [:], server: server, messagesByKey: [key: [reply(turn: "t")]]) == [key: "是否发布？"])
        #expect(PendingInbox.mergedSettledQuestions(local: [:], server: server, messagesByKey: [key: [reply(turn: "t"), answer]]).isEmpty)
    }

    @Test func settledQuestionCarriesIngestSequence() {
        let question = StreamingStep(id: "q", kind: .tool, status: .done, toolName: "AskUserQuestion", questions: [StepQuestion(question: "是否发布？", options: ["是"])])
        let local = PendingInbox.settledQuestion(messages: [reply(turn: "t")], stepsByTurn: ["t": [question]])
        #expect(local == PendingInbox.LocalSettledQuestion(title: "是否发布？", ingestSequence: nil))
    }

    /// Regression (build 229 freeze): the badge resolved the trace of every turn in every session
    /// on each streamed batch. Only the replies after the last user message are looked up now.
    @Test func settledQuestionLooksUpTrailingTurnsOnly() {
        let question = StreamingStep(id: "q", kind: .tool, status: .done, toolName: "AskUserQuestion", questions: [StepQuestion(question: "是否发布？", options: ["是"])])
        var history: [ChatMessage] = []
        for index in 0..<500 { history.append(reply(turn: "old-\(index)")); history.append(answer) }
        history.append(reply(turn: "t1"))
        history.append(reply(turn: "t2"))
        var lookups: [String] = []
        let local = PendingInbox.settledQuestion(messages: history) { turn in
            lookups.append(turn)
            return turn == "t1" ? [question] : nil
        }
        #expect(local?.title == "是否发布？")
        #expect(lookups == ["t2", "t1"])
    }
}
