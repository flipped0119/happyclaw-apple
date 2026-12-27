import Foundation

/// 对话列表尾部的形状：渲染窗口末尾若干行的 id，以及正在回复的那一行是否显示。
///
/// 只看末尾 id 是否变化（`messagesArrived`）会漏掉「不在末尾追加」的变化：插队引导（steer）
/// 或立即发送排队消息时，隐藏在队列里的那条用户消息按原时间戳出现在已有行之间，
/// 正在回复的行被撤下、换成中断时保存的片段。`LazyVStack` 在视口里插入或撤下行后，
/// 停在底部的列表会被顶离底部，内容区还没重新排版，屏幕上一片空白。
public struct ChatTimelineShape: Equatable {
    /// 参与比较的末尾行数；更早的行在视口外，变化不影响贴底。
    public static let trackedTailCount = 24

    public let sessionKey: String?
    public let tailIds: [String]
    public let showsLiveTurn: Bool

    public init<Messages: Collection>(sessionKey: String?, rendered: Messages, showsLiveTurn: Bool) where Messages.Element: Identifiable, Messages.Element.ID == String {
        self.init(sessionKey: sessionKey, tailIds: rendered.suffix(Self.trackedTailCount).map(\.id), showsLiveTurn: showsLiveTurn)
    }

    public init(sessionKey: String? = nil, tailIds: [String], showsLiveTurn: Bool) {
        self.sessionKey = sessionKey
        self.tailIds = Array(tailIds.suffix(Self.trackedTailCount))
        self.showsLiveTurn = showsLiveTurn
    }

    /// 从 `old` 变到 `new` 是否不只是在末尾追加：有行插到已有行之间、被撤下或换了顺序，
    /// 或者正在回复的行被撤下而末尾没有接上新行。纯追加（发消息、新回复、回复正常结束）、
    /// 在顶部补上更早的行和切换会话（由会话定位负责）都不算。
    public static func isReshaped(from old: ChatTimelineShape, to new: ChatTimelineShape) -> Bool {
        guard old.sessionKey == new.sessionKey, old != new else { return false }
        if old.tailIds.isEmpty { return false }
        // 只有最后一行换了 id（本地回显换成服务端 id）：位置不变，交给 `messagesArrived`。
        if old.tailIds.count == new.tailIds.count, old.tailIds.dropLast() == new.tailIds.dropLast(),
           old.showsLiveTurn == new.showsLiveTurn { return false }
        // old 中仍在 new 里的最早一行；末尾追加时更早的行会滑出 suffix。
        guard let first = old.tailIds.firstIndex(where: { new.tailIds.contains($0) }),
              let start = new.tailIds.firstIndex(of: old.tailIds[first]) else { return true }
        let kept = old.tailIds[first...]
        // old 从这一行起必须原样连续出现在 new 里；它前面多出的行只能是顶部补上的更早消息
        // （此时 old 没有行滑出），否则就是中间插入、删除或重排。
        guard new.tailIds[start...].prefix(kept.count).elementsEqual(kept),
              start == 0 || first == 0 else { return true }
        let appended = new.tailIds.count > start + kept.count
        // 正在回复的行撤下：回复正常结束时末尾会接上最终消息；没有新行接上就是被中断。
        return old.showsLiveTurn && !new.showsLiveTurn && !appended
    }
}
