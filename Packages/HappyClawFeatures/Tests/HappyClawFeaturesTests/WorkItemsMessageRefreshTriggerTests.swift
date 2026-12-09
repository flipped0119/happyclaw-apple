import Testing
@testable import HappyClawFeatures

struct WorkItemsMessageRefreshTriggerTests {
    @Test("同一会话收到消息会刷新；切换会话、工作区或清空选择不会重复刷新")
    func workItemMessageRefreshIgnoresSessionSwitches() {
        let before = WorkItemsMessageRefreshTrigger(sessionKey: "web:team#agent:a", messageCount: 4)
        let received = WorkItemsMessageRefreshTrigger(sessionKey: "web:team#agent:a", messageCount: 5)
        let switchedSession = WorkItemsMessageRefreshTrigger(sessionKey: "web:team#agent:b", messageCount: 14)
        let switchedWorkspace = WorkItemsMessageRefreshTrigger(sessionKey: "web:other#agent:a", messageCount: 3)
        let noSelection = WorkItemsMessageRefreshTrigger(sessionKey: nil, messageCount: 0)
        #expect(received.shouldRefresh(after: before))
        #expect(!before.shouldRefresh(after: before))
        #expect(!switchedSession.shouldRefresh(after: received))
        #expect(!switchedWorkspace.shouldRefresh(after: received))
        #expect(!noSelection.shouldRefresh(after: received))
        #expect(!received.shouldRefresh(after: noSelection))
    }
}
