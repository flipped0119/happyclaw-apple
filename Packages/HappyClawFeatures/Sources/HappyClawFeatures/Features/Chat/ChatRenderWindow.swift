import Foundation

/// 对话页实际渲染的消息窗口：打开会话时只排版末尾一段，向上翻时再在本地逐段放出更早的消息。
///
/// `LazyVStack` 配合 `.defaultScrollAnchor(.bottom)` 打开时会顺序排版全部行（不能估高），
/// 长会话打开慢就慢在这里。窗口用「最早一条可见消息的 id」记位置而不是条数，
/// 新消息到达时顶部不会被挤掉、列表不跳；跳转目标（搜索结果、记住的阅读位置）总会被包含进来。
struct ChatRenderWindow: Equatable {
    /// 打开会话时渲染的末尾消息条数，也是每次本地放出的条数。
    static let pageSize = 40
    /// 包含跳转目标时，在目标上方多留的行数，免得目标贴着窗口顶部触发分页。
    static let targetMargin = 4

    private(set) var sessionKey: String?
    private(set) var startId: String?

    /// 当前窗口里的消息（`messages` 的一个后缀）。
    func visible<Message: Identifiable>(
        _ messages: [Message],
        sessionKey: String?,
        including targetId: String? = nil
    ) -> ArraySlice<Message> where Message.ID == String {
        messages[startIndex(in: messages, sessionKey: sessionKey, including: targetId)...]
    }

    /// 窗口上方还有多少条已在本地、未渲染的消息。
    func hiddenCount<Message: Identifiable>(
        _ messages: [Message],
        sessionKey: String?,
        including targetId: String? = nil
    ) -> Int where Message.ID == String {
        startIndex(in: messages, sessionKey: sessionKey, including: targetId)
    }

    /// 在本地再放出一页更早的消息；返回是否有消息被放出。
    @discardableResult
    mutating func revealOlder<Message: Identifiable>(
        _ messages: [Message],
        sessionKey: String?,
        including targetId: String? = nil
    ) -> Bool where Message.ID == String {
        let start = startIndex(in: messages, sessionKey: sessionKey, including: targetId)
        guard start > 0 else { return false }
        pin(messages[max(0, start - Self.pageSize)].id, sessionKey: sessionKey)
        return true
    }

    /// 放出全部已在本地的消息（例如网络分页拿到更早一页之后）。
    mutating func revealAll<Message: Identifiable>(_ messages: [Message], sessionKey: String?) where Message.ID == String {
        guard let first = messages.first else { return }
        pin(first.id, sessionKey: sessionKey)
    }

    /// 让窗口包含 `targetId`（搜索跳转前调用）。目标不在本地时不变。
    mutating func include<Message: Identifiable>(
        _ targetId: String,
        in messages: [Message],
        sessionKey: String?
    ) where Message.ID == String {
        let start = startIndex(in: messages, sessionKey: sessionKey, including: targetId)
        guard start < messages.count else { return }
        pin(messages[start].id, sessionKey: sessionKey)
    }

    private mutating func pin(_ id: String, sessionKey: String?) {
        self.sessionKey = sessionKey
        startId = id
    }

    private func startIndex<Message: Identifiable>(
        in messages: [Message],
        sessionKey: String?,
        including targetId: String?
    ) -> Int where Message.ID == String {
        var start = max(0, messages.count - Self.pageSize)
        if sessionKey == self.sessionKey, let startId,
           let pinned = messages.firstIndex(where: { $0.id == startId }) {
            start = min(start, pinned)
        }
        if let targetId, let target = messages.firstIndex(where: { $0.id == targetId }) {
            start = min(start, max(0, target - Self.targetMargin))
        }
        return start
    }
}
