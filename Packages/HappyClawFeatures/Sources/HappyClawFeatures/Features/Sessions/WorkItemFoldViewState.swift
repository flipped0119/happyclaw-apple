import Foundation
import HappyClawCore
import HappyClawKit

/// Render state of the lines a parent conversation row carries for its folded background-task
/// workers (`WorkItemSessionFolding.Line`). Pure values: the row views never read a store.
public enum WorkItemFoldEntryViewState: Identifiable, Equatable, Sendable {
    case disclosure(WorkItemDisclosureViewState)
    case child(WorkItemChildRowViewState)
    case endedToggle(WorkItemEndedToggleViewState)

    public var id: String {
        switch self {
        case .disclosure(let state): return state.id
        case .child(let state): return state.id
        case .endedToggle(let state): return state.id
        }
    }

    public var parentRowId: String {
        switch self {
        case .disclosure(let state): return state.parentRowId
        case .child(let state): return state.parentRowId
        case .endedToggle(let state): return state.parentRowId
        }
    }

    /// The last line of its group draws the separator to the next conversation.
    public var isLastInGroup: Bool {
        switch self {
        case .disclosure(let state): return state.isLastInGroup
        case .child(let state): return state.isLastInGroup
        case .endedToggle(let state): return state.isLastInGroup
        }
    }

    /// The disclosure line asks for you: the parent group rises into 等你回复.
    public var needsYou: Bool {
        if case .disclosure(let state) = self { return state.needsYouCount > 0 }
        return false
    }
}

/// "后台任务 3 · 1 个待你处理" under the parent row; toggles the group.
public struct WorkItemDisclosureViewState: Identifiable, Equatable, Sendable {
    public enum Emphasis: Equatable, Sendable {
        case needsYou
        case running
        case quiet
    }

    public let id: String
    public let parentRowId: String
    public let total: Int
    public let needsYouCount: Int
    public let activeCount: Int
    public let endedCount: Int
    public let isExpanded: Bool
    public let isLastInGroup: Bool

    public init(parentRowId: String, rollup: WorkItemSessionFolding.Rollup, isExpanded: Bool, isLastInGroup: Bool) {
        self.id = "\(parentRowId)::work-items"
        self.parentRowId = parentRowId
        self.total = rollup.total
        self.needsYouCount = rollup.needsYouCount
        self.activeCount = rollup.activeCount
        self.endedCount = rollup.endedCount
        self.isExpanded = isExpanded
        self.isLastInGroup = isLastInGroup
    }

    public var emphasis: Emphasis {
        if needsYouCount > 0 { return .needsYou }
        if activeCount > 0 { return .running }
        return .quiet
    }

    public var title: String { "后台任务 \(total)" }

    /// The rollup after the title; `nil` when every task ended (quiet).
    public var rollupText: String? {
        switch emphasis {
        case .needsYou: return "\(needsYouCount) 个待你处理"
        case .running: return "\(activeCount) 个进行中"
        case .quiet: return nil
        }
    }

    public var accessibilityLabel: String {
        var parts = ["后台任务 \(total) 个"]
        if needsYouCount > 0 { parts.append("\(needsYouCount) 个待你处理") }
        if activeCount > 0 { parts.append("\(activeCount) 个进行中") }
        if endedCount > 0 { parts.append("\(endedCount) 个已结束") }
        return parts.joined(separator: "，")
    }

    public var accessibilityValue: String { isExpanded ? "已展开" : "已收起" }
    public var accessibilityId: String { "work-item-fold-\(parentRowId)" }
}

/// One folded worker session under its parent.
public struct WorkItemChildRowViewState: Identifiable, Equatable, Sendable {
    public let id: String
    public let parentRowId: String
    public let runtimeKey: String
    public let workspaceJid: String
    public let sessionId: String
    public let itemId: String
    public let seq: Int
    public let title: String
    public let stageLabel: String
    public let symbolName: String
    public let tone: WorkItemPresentation.Tone
    public let showsActivityDot: Bool
    /// The question waiting on you, or the latest summary for an unfinished task.
    public let detail: String?
    public let timeLabel: String?
    public let phase: WorkItemSessionFolding.Phase
    public let isSelected: Bool
    /// A stop request is in flight.
    public let isBusy: Bool
    public let isLastInGroup: Bool
    /// The conversation that delegated the task, read by VoiceOver.
    public let parentTitle: String
    public let isUnread: Bool

    public var seqLabel: String? { seq > 0 ? "#\(seq)" : nil }
    public var isEnded: Bool { phase == .ended }
    public var canStop: Bool { !isEnded }

    public var accessibilityLabel: String {
        [seqLabel.map { "后台任务 \($0)" } ?? "后台任务", title, stageLabel, timeLabel, isUnread ? "未读" : nil]
            .compactMap { $0 }
            .joined(separator: "，")
    }

    public var accessibilityId: String {
        UnifiedFeedOrdering.accessibilityIdentifier(workspaceJid: workspaceJid, sessionId: sessionId)
    }

    public var accessibilityHint: String {
        let parent = parentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return "由「\(parent.isEmpty ? "对话" : parent)」派出，轻点两下打开任务会话"
    }
}

/// "已结束 2": hides finished workers in an expanded group that still has unfinished ones.
public struct WorkItemEndedToggleViewState: Identifiable, Equatable, Sendable {
    public let id: String
    public let parentRowId: String
    public let count: Int
    public let isExpanded: Bool
    public let isLastInGroup: Bool

    public init(parentRowId: String, count: Int, isExpanded: Bool, isLastInGroup: Bool) {
        self.id = "\(parentRowId)::work-items-ended"
        self.parentRowId = parentRowId
        self.count = count
        self.isExpanded = isExpanded
        self.isLastInGroup = isLastInGroup
    }

    public var title: String { "已结束 \(count)" }
    public var accessibilityValue: String { isExpanded ? "已展开" : "已收起" }
    public var accessibilityId: String { "work-item-fold-ended-\(parentRowId)" }
}

extension SessionRowLiveInput {
    /// Lines under `parentRowId` for its folded children (`WorkItemSessionFolding.lines`).
    func makeWorkItemFoldEntries(
        parentRowId: String,
        parentTitle: String,
        children: [WorkItemSessionFolding.Child],
        expansion: WorkItemFoldExpansion,
        busyItemIds: Set<String>,
        keepsSelectedVisible: Bool = true,
        boundaries: SessionTimeDisplay.Boundaries,
        calendar: Calendar
    ) -> [WorkItemFoldEntryViewState] {
        var alwaysVisible: Set<String> = []
        // A worker session waiting on an answer counts as waiting on you even before its work
        // item says so (live state, like the conversation rows' 等你回答).
        let children = WorkItemSessionFolding.orderedChildren(children.map { child in
            let key = SessionAddress.runtimeJid(workspaceJid: child.row.workspaceJid, sessionId: child.row.session.id)
            if keepsSelectedVisible, key == selectedKey { alwaysVisible.insert(child.id) }
            return waitingAnswerKeys.contains(key) ? child.waitingOnYou() : child
        })
        let lines = WorkItemSessionFolding.lines(
            for: children,
            expanded: expansion.isExpanded(parentRowId),
            endedExpanded: expansion.isExpanded(WorkItemFoldExpansion.endedKey(parentRowId)),
            alwaysVisible: alwaysVisible
        )
        return lines.enumerated().map { index, line in
            let isLast = index == lines.count - 1
            switch line {
            case .disclosure(let rollup, let expanded):
                return .disclosure(WorkItemDisclosureViewState(
                    parentRowId: parentRowId, rollup: rollup, isExpanded: expanded, isLastInGroup: isLast
                ))
            case .endedToggle(let count, let expanded):
                return .endedToggle(WorkItemEndedToggleViewState(
                    parentRowId: parentRowId, count: count, isExpanded: expanded, isLastInGroup: isLast
                ))
            case .child(let child):
                return .child(makeWorkItemChildState(
                    child, parentRowId: parentRowId, parentTitle: parentTitle,
                    isBusy: busyItemIds.contains(child.item.id),
                    isLast: isLast, boundaries: boundaries, calendar: calendar
                ))
            }
        }
    }

    private func makeWorkItemChildState(
        _ child: WorkItemSessionFolding.Child,
        parentRowId: String,
        parentTitle: String,
        isBusy: Bool,
        isLast: Bool,
        boundaries: SessionTimeDisplay.Boundaries,
        calendar: Calendar
    ) -> WorkItemChildRowViewState {
        let row = child.row
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: row.workspaceJid, sessionId: row.session.id)
        var presentation = WorkItemPolicy.presentation(for: child.item)
        if child.phase == .needsYou, presentation.visualState != .needsHuman {
            // The session asked a question its work item does not show yet.
            presentation = WorkItemPresentation(
                visualState: .needsHuman, symbolName: "questionmark.bubble.fill", stageLabel: "等你回答",
                tone: .warning, showsActivityDot: true, previewText: presentation.previewText
            )
        }
        // The time the children are ordered by (the task's last change), else the session's.
        let itemTime = WorkItemSessionFolding.updatedTime(child.item)
        let timestamp = itemTime > 0
            ? itemTime
            : (row.activityTimestamp > 0 ? row.activityTimestamp : SessionTimestampCache.shared.time(of: row.session))
        let title = child.item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = child.phase == .ended ? nil : SessionPreviewText.plain(presentation.previewText)
        return WorkItemChildRowViewState(
            id: row.id,
            parentRowId: parentRowId,
            runtimeKey: runtimeKey,
            workspaceJid: row.workspaceJid,
            sessionId: row.session.id,
            itemId: child.item.id,
            seq: child.item.seq,
            title: title.isEmpty ? row.session.name : title,
            // Any request in flight for the item (stop, approve, or loading its detail) shows as
            // 处理中 and holds the stop until it answers.
            stageLabel: isBusy && child.phase != .ended ? "处理中" : presentation.stageLabel,
            symbolName: presentation.symbolName,
            tone: presentation.tone,
            showsActivityDot: presentation.showsActivityDot,
            detail: detail?.isEmpty == true ? nil : detail,
            timeLabel: SessionTimeDisplay.relativeFormat(timestamp: timestamp, boundaries: boundaries, calendar: calendar),
            phase: child.phase,
            isSelected: selectedKey == runtimeKey,
            isBusy: isBusy,
            isLastInGroup: isLast,
            parentTitle: parentTitle,
            isUnread: unreadKeys.contains(runtimeKey)
        )
    }
}
