/// 消息变化只刷新当前会话的后台工作项，不把切换会话造成的消息数量变化当作同步信号。
struct WorkItemsMessageRefreshTrigger: Equatable {
    let sessionKey: String?
    let messageCount: Int

    func shouldRefresh(after previous: Self) -> Bool {
        guard let sessionKey, sessionKey == previous.sessionKey else { return false }
        return messageCount != previous.messageCount
    }
}
