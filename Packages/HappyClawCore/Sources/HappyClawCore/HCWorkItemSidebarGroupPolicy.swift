import HappyClawKit

public struct HCWorkItemSidebarGroup: Equatable, Sendable {
    public let sessions: [SessionInfo]
    public var count: Int { sessions.count }

    public init(sessions: [SessionInfo]) {
        self.sessions = sessions
    }

    public func contains(sessionId: String) -> Bool {
        sessions.contains { $0.id == sessionId }
    }
}

public enum HCWorkItemSidebarListItem: Identifiable, Equatable, Sendable {
    case session(SessionInfo)
    case workItems(HCWorkItemSidebarGroup)

    public var id: String {
        switch self {
        case let .session(session): "session::\(session.id)"
        case .workItems: "work_items"
        }
    }
}

public struct HCWorkItemSidebarGroupDisplayState: Equatable, Sendable {
    public let containsActive: Bool
    public let isExpanded: Bool
    public let isForceExpanded: Bool
    public let visibleSessions: [SessionInfo]
    public let hiddenCount: Int
    public let runningCount: Int
    public var runningLabel: String? {
        switch runningCount {
        case 0: nil
        case 1: "后台任务运行中"
        default: "\(runningCount) 个后台任务运行中"
        }
    }
    public var nextVisibleLimit: Int { visibleSessions.count + HCWorkItemSidebarGroupPolicy.showMorePageSize }
}

public enum HCWorkItemSidebarGroupPolicy {
    public static let defaultExpandedLimit = 10
    public static let showMorePageSize = 20

    public static func isFoldableWorkItem(_ session: SessionInfo) -> Bool {
        guard !session.isPinned else { return false }
        if session.sourceKind == "work_item" || session.sourceKind == "automation" {
            return true
        }
        if session.kind == "spawn" {
            return true
        }
        if let automationId = session.automationId, !automationId.isEmpty {
            return true
        }
        return false
    }

    public static func ordinaryConversationCount(
        in sessions: [SessionInfo], excludingFoldedIds: Set<String> = []
    ) -> Int {
        sessions.reduce(0) { count, session in
            guard !excludingFoldedIds.contains(session.id) else { return count }
            return count + (isFoldableWorkItem(session) ? 0 : 1)
        }
    }

    /// Partitions a workspace's sessions so user/main conversations ALWAYS appear first, followed by
    /// a single trailing collapsed background-task group (FLP-505). Background subtasks and automated
    /// runs never precede ordinary conversations or push main sessions behind "show more".
    public static func listItems(
        from sessions: [SessionInfo], excludingFoldedIds: Set<String> = []
    ) -> [HCWorkItemSidebarListItem] {
        var ordinary: [HCWorkItemSidebarListItem] = []
        var workers: [SessionInfo] = []
        for session in sessions where !excludingFoldedIds.contains(session.id) {
            if isFoldableWorkItem(session) {
                workers.append(session)
            } else {
                ordinary.append(.session(session))
            }
        }
        if !workers.isEmpty {
            ordinary.append(.workItems(.init(sessions: workers)))
        }
        return ordinary
    }

    /// Allocates `conversationLimit` strictly to ordinary user/main sessions and appends any trailing
    /// background-task summary group after them without consuming ordinary session quota (FLP-505).
    public static func visibleItems(
        _ items: [HCWorkItemSidebarListItem], conversationLimit: Int
    ) -> [HCWorkItemSidebarListItem] {
        guard conversationLimit > 0 else { return [] }
        var remaining = conversationLimit
        var visible: [HCWorkItemSidebarListItem] = []
        var trailingGroups: [HCWorkItemSidebarListItem] = []
        for item in items {
            switch item {
            case .session:
                if remaining > 0 {
                    visible.append(item)
                    remaining -= 1
                }
            case .workItems:
                trailingGroups.append(item)
            }
        }
        visible.append(contentsOf: trailingGroups)
        return visible
    }

    /// Moving between workers in the same group respects an explicit collapse.
    public static func expansionAfterSelectionChange(
        userExpanded: Bool?, previouslyActive: Bool, containsActive: Bool
    ) -> Bool? {
        if !previouslyActive && containsActive && userExpanded == false { return nil }
        return userExpanded
    }

    public static func displayState(
        for group: HCWorkItemSidebarGroup, activeSessionId: String?, isSearching: Bool,
        runningOnly: Bool, userExpanded: Bool?, visibleLimit: Int = defaultExpandedLimit,
        isRunning: (SessionInfo) -> Bool = { $0.isRunning }
    ) -> HCWorkItemSidebarGroupDisplayState {
        let activeIndex = activeSessionId.flatMap { id in group.sessions.firstIndex { $0.id == id } }
        let containsActive = activeIndex != nil
        let forced = isSearching || runningOnly
        let expanded = forced || (userExpanded ?? containsActive)
        let limit = isSearching ? group.count : max(1, visibleLimit, (activeIndex ?? -1) + 1)
        let visible = expanded ? Array(group.sessions.prefix(limit)) : []
        return HCWorkItemSidebarGroupDisplayState(
            containsActive: containsActive, isExpanded: expanded, isForceExpanded: forced,
            visibleSessions: visible, hiddenCount: max(0, group.count - visible.count),
            runningCount: group.sessions.reduce(0) { $0 + (isRunning($1) ? 1 : 0) }
        )
    }
}
