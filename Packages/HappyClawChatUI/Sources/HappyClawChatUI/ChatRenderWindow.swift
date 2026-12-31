import Foundation

/// 对话页实际渲染的消息窗口：打开会话时只排版末尾一段，向上翻时再在本地逐段放出更早的消息。
///
/// `LazyVStack` 配合 `.defaultScrollAnchor(.bottom)` 打开时会顺序排版全部行（不能估高），
/// 长会话打开慢就慢在这里。窗口用「最早一条可见消息的 id」记位置而不是条数，
/// 新消息到达时顶部不会被挤掉、列表不跳；跳转目标（搜索结果、记住的阅读位置）总会被包含进来。
public struct ChatRenderWindow: Equatable {
    /// 打开会话时渲染的末尾消息条数，也是每次本地放出的条数。
    public static let pageSize = 40
    /// 包含跳转目标时，在目标上方多留的行数，免得目标贴着窗口顶部触发分页。
    public static let targetMargin = 4
    /// 渲染行数上限：超过它、且回到底部空闲时，窗口收回到末尾 `pageSize` 条。
    public static let maxRendered = 120

    public private(set) var sessionKey: String?
    public private(set) var startId: String?
    /// 起点及其后几行的 id。起点被替换（乐观消息、合成回复换成服务端 id）时按仍在的下一行
    /// 定位，不靠条数：固定之后尾部又追加过消息，条数回推会把起点往下挪、从顶部撤掉已渲染的行。
    public private(set) var startNeighborIds: [String] = []
    public static let neighborCount = 8
    /// 固定时从 `startId` 到末尾的条数；`startId` 被删除或换了 id 时按它保住已渲染的行数。
    public private(set) var pinnedSuffixCount = 0

    public init() {}

    /// 当前窗口里的消息（`messages` 的一个后缀）。
    public func visible<Message: Identifiable>(
        _ messages: [Message],
        sessionKey: String?,
        including targetId: String? = nil
    ) -> ArraySlice<Message> where Message.ID == String {
        messages[startIndex(in: messages, sessionKey: sessionKey, including: targetId)...]
    }

    /// 窗口上方还有多少条已在本地、未渲染的消息。
    public func hiddenCount<Message: Identifiable>(
        _ messages: [Message],
        sessionKey: String?,
        including targetId: String? = nil
    ) -> Int where Message.ID == String {
        startIndex(in: messages, sessionKey: sessionKey, including: targetId)
    }

    /// 在本地再放出一页更早的消息；返回是否有消息被放出。
    @discardableResult
    public mutating func revealOlder<Message: Identifiable>(
        _ messages: [Message],
        sessionKey: String?,
        including targetId: String? = nil,
        pageSize: Int = Self.pageSize
    ) -> Bool where Message.ID == String {
        let start = startIndex(in: messages, sessionKey: sessionKey, including: targetId)
        guard start > 0 else { return false }
        let step = max(1, pageSize)
        pin(max(0, start - step), in: messages, sessionKey: sessionKey)
        return true
    }

    /// 网络分页拿到更早一页之后放出一页（而不是全部），长历史不会一次排版上百行。
    public mutating func revealAll<Message: Identifiable>(
        _ messages: [Message],
        sessionKey: String?,
        pageSize: Int = Self.pageSize
    ) where Message.ID == String {
        guard !messages.isEmpty else { return }
        revealOlder(messages, sessionKey: sessionKey, pageSize: pageSize)
    }

    /// 渲染行数超过 `maxRendered` 时收回到末尾 `pageSize` 条；返回是否收回。
    /// 只在停在底部、没有流式输出、手指没在滑时调用，调用方随后重新贴底。
    @discardableResult
    public mutating func collapseToTail<Message: Identifiable>(
        _ messages: [Message],
        sessionKey: String?,
        including targetId: String? = nil
    ) -> Bool where Message.ID == String {
        let start = startIndex(in: messages, sessionKey: sessionKey, including: targetId)
        guard messages.count - start > Self.maxRendered else { return false }
        pin(max(0, messages.count - Self.pageSize), in: messages, sessionKey: sessionKey)
        return true
    }

    /// 把窗口固定在当前起点（打开会话或首批消息到达时调用，已固定则不变）。
    ///
    /// 未固定的窗口按「末尾 pageSize 条」取后缀：每来一条新消息顶部就挤掉一行，条数回落时
    /// （排队发送的回执把乐观消息换成隐藏的跟进消息）又把那一行插回顶部。`LazyVStack`
    /// 在视口上方增删行会让停在底部的列表跳到顶部；固定后新消息只在底部追加。
    public mutating func anchor<Message: Identifiable>(_ messages: [Message], sessionKey: String?) where Message.ID == String {
        guard !messages.isEmpty, sessionKey != self.sessionKey || startId == nil else { return }
        pin(max(0, messages.count - Self.pageSize), in: messages, sessionKey: sessionKey)
    }

    /// 让窗口包含 `targetId`（搜索跳转前调用）。目标不在本地时不变。
    public mutating func include<Message: Identifiable>(
        _ targetId: String,
        in messages: [Message],
        sessionKey: String?
    ) where Message.ID == String {
        let start = startIndex(in: messages, sessionKey: sessionKey, including: targetId)
        guard start < messages.count else { return }
        pin(start, in: messages, sessionKey: sessionKey)
    }

    private mutating func pin<Message: Identifiable>(
        _ index: Int, in messages: [Message], sessionKey: String?
    ) where Message.ID == String {
        self.sessionKey = sessionKey
        startId = messages[index].id
        startNeighborIds = messages[index...].prefix(Self.neighborCount).map(\.id)
        pinnedSuffixCount = messages.count - index
    }

    private func startIndex<Message: Identifiable>(
        in messages: [Message],
        sessionKey: String?,
        including targetId: String?
    ) -> Int where Message.ID == String {
        var start = max(0, messages.count - Self.pageSize)
        if sessionKey == self.sessionKey, startId != nil {
            start = min(start, pinnedStart(in: messages))
        }
        if let targetId, let target = messages.firstIndex(where: { $0.id == targetId }) {
            start = min(start, max(0, target - Self.targetMargin))
        }
        return start
    }

    private func pinnedStart<Message: Identifiable>(in messages: [Message]) -> Int where Message.ID == String {
        for (offset, id) in startNeighborIds.enumerated() {
            if let index = messages.firstIndex(where: { $0.id == id }) { return max(0, index - offset) }
        }
        return max(0, messages.count - pinnedSuffixCount)
    }
}
