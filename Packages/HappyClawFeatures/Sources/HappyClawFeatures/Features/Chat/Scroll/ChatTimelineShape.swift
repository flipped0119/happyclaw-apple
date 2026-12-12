import Foundation

/// 对话列表尾部的形状：渲染窗口末尾若干行的 id，以及正在回复的那一行是否显示。
///
/// 只看末尾 id 是否变化（`messagesArrived`）会漏掉「不在末尾追加」的变化：插队引导（steer）
/// 或立即发送排队消息时，隐藏在队列里的那条用户消息按原时间戳出现在已有行之间，
/// 正在回复的行被撤下、换成中断时保存的片段。`LazyVStack` 在视口里插入或撤下行后，
/// 停在底部的列表会被顶离底部，内容区还没重新排版，屏幕上一片空白。
struct ChatTimelineShape: Equatable {
    /// 参与比较的末尾行数；更早的行在视口外，变化不影响贴底。
    static let trackedTailCount = 24

    let tailIds: [String]
    let showsLiveTurn: Bool

    init<Messages: Collection>(rendered: Messages, showsLiveTurn: Bool) where Messages.Element: Identifiable, Messages.Element.ID == String {
        tailIds = rendered.suffix(Self.trackedTailCount).map(\.id)
        self.showsLiveTurn = showsLiveTurn
    }

    init(tailIds: [String], showsLiveTurn: Bool) {
        self.tailIds = Array(tailIds.suffix(Self.trackedTailCount))
        self.showsLiveTurn = showsLiveTurn
    }

    /// 从 `old` 变到 `new` 是否不只是在末尾追加：有行插到已有行之间、被撤下或换了顺序，
    /// 或者正在回复的行被撤下。纯追加（发消息、新回复、新一轮开始）交给 `messagesArrived`。
    static func isReshaped(from old: ChatTimelineShape, to new: ChatTimelineShape) -> Bool {
        if old.showsLiveTurn && !new.showsLiveTurn { return true }
        guard old.tailIds != new.tailIds else { return false }
        // 末尾追加时 old 最早的几行会滑出 suffix：找 old 中仍在 new 里的最早一行，它必须是
        // new 的第一行，且 old 从它开始原样是 new 的前缀，否则就是中间插入、删除或重排。
        guard let first = old.tailIds.firstIndex(where: { new.tailIds.contains($0) }),
              let start = new.tailIds.firstIndex(of: old.tailIds[first]) else {
            return !old.tailIds.isEmpty
        }
        let kept = old.tailIds[first...]
        let head = new.tailIds[start...].prefix(kept.count)
        return start != 0 || !head.elementsEqual(kept)
    }
}
