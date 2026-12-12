import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

@MainActor
struct InboxQuestionsStoreTests {
    @Test func fallbackScanTakesMostRecentSessionsOnly() {
        let ws = WorkspaceGroup(jid: "web:w", name: "W", folder: "w", isHome: false, isMyHome: false)
        let sessions = (0..<30).map { i in
            SessionInfo(id: "s\(i)", name: "\(i)", kind: "conversation", createdAt: "2026-12-01T00:00:00Z",
                        lastActiveAt: String(format: "2026-12-01T00:%02d:00Z", i))
        }
        let skip: Set<String> = [SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: "s29")]
        let picked = InboxQuestionsStore.recentAddresses(workspaces: [ws], sessionsByWorkspace: [ws.jid: sessions], skip: skip, limit: 20)
        #expect(picked.count == 20)
        #expect(picked.first?.1 == "s28")
        #expect(picked.last?.1 == "s9")
    }

    @Test func serverListAndUnsupportedRecheck() {
        let store = InboxQuestionsStore()
        let now = Date()
        #expect(store.shouldTryEndpoint(now: now))
        store.markUnsupported(now: now)
        #expect(store.serverQuestions == nil)
        #expect(!store.shouldTryEndpoint(now: now.addingTimeInterval(60)))
        #expect(store.shouldTryEndpoint(now: now.addingTimeInterval(InboxQuestionsStore.unsupportedRecheck)))
        store.applyServer([PendingQuestionInfo(chatJid: "web:w#agent:s", workspaceJid: "web:w", sessionId: "s", turnId: "t",
                                               questions: [StepQuestion(question: "发布？", options: ["是"])])])
        #expect(store.serverQuestions?["web:w#agent:s"] == PendingInbox.ServerOpenQuestion(title: "发布？", turnId: "t"))
        store.applyServer([PendingQuestionInfo(chatJid: "web:w#agent:s", workspaceJid: "web:w", sessionId: "s", questions: [])])
        #expect(store.serverQuestions?["web:w#agent:s"]?.title == "智能体等待你回答")
    }

    @Test func traceTTL() {
        let store = InboxQuestionsStore()
        let now = Date()
        #expect(!store.isTraceFresh("k", now: now))
        store.noteTraceFetched("k", now: now)
        #expect(store.isTraceFresh("k", now: now.addingTimeInterval(60)))
        #expect(!store.isTraceFresh("k", now: now.addingTimeInterval(InboxQuestionsStore.traceTTL)))
    }
}
