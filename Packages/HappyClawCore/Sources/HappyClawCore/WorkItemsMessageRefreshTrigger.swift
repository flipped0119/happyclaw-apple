/// 消息变化只刷新当前会话的后台工作项，不把切换会话造成的消息数量变化当作同步信号。
public struct WorkItemsMessageRefreshTrigger: Equatable, Sendable {
    public let sessionKey: String?
    public let messageCount: Int

    public init(sessionKey: String?, messageCount: Int) {
        self.sessionKey = sessionKey
        self.messageCount = messageCount
    }

    public func shouldRefresh(after previous: Self) -> Bool {
        guard let sessionKey, sessionKey == previous.sessionKey else { return false }
        return messageCount != previous.messageCount
    }
}
