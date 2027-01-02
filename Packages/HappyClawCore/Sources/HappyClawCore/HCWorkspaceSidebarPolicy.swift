import Foundation
import HappyClawKit

public enum HCWorkspaceAutoIconKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case multi, code, topic, folder

    public var symbolName: String {
        switch self {
        case .multi: "square.stack.3d.up"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .topic: "bubble.left.and.text.bubble.right"
        case .folder: "folder"
        }
    }

    public static func classify(_ workspace: WorkspaceGroup) -> Self {
        if workspace.workMode == "multi" { return .multi }
        if workspace.customCwd?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false { return .code }
        if workspace.conversationNavMode == "vertical_threads"
            || workspace.conversationSource == "native_thread"
            || workspace.conversationSource == "feishu_thread" { return .topic }
        return .folder
    }
}

public enum HCWorkspaceAttentionSignal: Int, Sendable, Equatable, Hashable, Comparable {
    case waiting = 0, unread = 1, running = 2

    public var label: String {
        switch self {
        case .waiting: "待处理"
        case .unread: "未读"
        case .running: "运行中"
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct HCWorkspaceAttentionCandidate: Sendable, Equatable, Identifiable {
    public var id: String { workspace.jid }
    public let workspace: WorkspaceGroup
    public let agentName: String?
    public let targetSessionId: String?
    public let waitingCount: Int
    public let unreadCount: Int
    public let isRunning: Bool
    public let isArchived: Bool
    public let lastActivityMs: Int64

    public init(
        workspace: WorkspaceGroup, agentName: String? = nil, targetSessionId: String? = nil,
        waitingCount: Int = 0, unreadCount: Int = 0, isRunning: Bool = false,
        isArchived: Bool = false, lastActivityMs: Int64 = 0
    ) {
        self.workspace = workspace
        self.agentName = agentName
        self.targetSessionId = targetSessionId
        self.waitingCount = waitingCount
        self.unreadCount = unreadCount
        self.isRunning = isRunning
        self.isArchived = isArchived
        self.lastActivityMs = lastActivityMs
    }

    public var primarySignal: HCWorkspaceAttentionSignal? {
        if waitingCount > 0 { return .waiting }
        if unreadCount > 0 { return .unread }
        return isRunning ? .running : nil
    }
}

public struct HCWorkspaceAttentionResult: Sendable, Equatable {
    public let items: [HCWorkspaceAttentionCandidate]
    public let totalCount: Int
    public var isEmpty: Bool { items.isEmpty }
}

public enum HCWorkspaceAttentionProjection {
    /// The sidebar shows five attention items by default. A nonpositive limit returns only the total count.
    public static let maxItems = 5

    public static func project(
        _ candidates: [HCWorkspaceAttentionCandidate], maxItems: Int = maxItems
    ) -> HCWorkspaceAttentionResult {
        let ranked = candidates.filter { $0.primarySignal != nil }.sorted { lhs, rhs in
            if let a = lhs.primarySignal, let b = rhs.primarySignal, a != b { return a < b }
            if lhs.lastActivityMs != rhs.lastActivityMs { return lhs.lastActivityMs > rhs.lastActivityMs }
            return lhs.id < rhs.id
        }
        return HCWorkspaceAttentionResult(items: Array(ranked.prefix(max(0, maxItems))), totalCount: ranked.count)
    }
}

public struct HCWorkspaceTopNSlice: Sendable, Equatable {
    public let visible: [WorkspaceGroup]
    public let hiddenCount: Int
    public let collapsibleCount: Int
}

public struct HCWorkspaceAgentGroup: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let isPrimary: Bool
    public let workspaces: [WorkspaceGroup]
}

public enum HCWorkspaceTopNFolding {
    public static let defaultTopN = 5

    public static func defaultActivityMs(_ workspace: WorkspaceGroup) -> Int64 {
        guard let date = workspace.lastMessageTime.flatMap(HCISO8601.date(from:))
            ?? workspace.addedAt.flatMap(HCISO8601.date(from:)) else { return 0 }
        return Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    public static func slice(
        workspaces: [WorkspaceGroup], selectedWorkspaceJid: String?,
        isRunning: (String) -> Bool, hasUnreadOrAttention: (String) -> Bool,
        showAll: Bool, isFiltering: Bool, topN: Int = defaultTopN,
        activityTimestampMs: (WorkspaceGroup) -> Int64 = defaultActivityMs,
        hasHumanActivity: (WorkspaceGroup) -> Bool = { _ in true }
    ) -> HCWorkspaceTopNSlice {
        let limit = max(0, topN)
        if isFiltering || workspaces.count <= limit {
            return HCWorkspaceTopNSlice(visible: workspaces, hiddenCount: 0, collapsibleCount: 0)
        }
        var kept = Set<Int>()
        var others: [(index: Int, hasHuman: Bool, activity: Int64)] = []
        for (index, workspace) in workspaces.enumerated() {
            if workspace.jid == selectedWorkspaceJid || workspace.isPinned
                || isRunning(workspace.jid) || hasUnreadOrAttention(workspace.jid) {
                kept.insert(index)
            } else {
                others.append((index, hasHumanActivity(workspace), activityTimestampMs(workspace)))
            }
        }
        let remaining = max(0, limit - kept.count)
        let collapsible = others.count - remaining
        if showAll || collapsible == 0 {
            return HCWorkspaceTopNSlice(visible: workspaces, hiddenCount: 0, collapsibleCount: collapsible)
        }
        others.sort { lhs, rhs in
            if lhs.hasHuman != rhs.hasHuman { return lhs.hasHuman }
            if lhs.activity != rhs.activity { return lhs.activity > rhs.activity }
            return lhs.index < rhs.index
        }
        kept.formUnion(others.prefix(remaining).map(\.index))
        let visible = workspaces.indices.compactMap { kept.contains($0) ? workspaces[$0] : nil }
        return HCWorkspaceTopNSlice(visible: visible, hiddenCount: collapsible, collapsibleCount: collapsible)
    }

    /// Human-activity-aware TopN slice (FLP-516): only selected, pinned, human-running, or genuine
    /// waiting/approval/human-attention workspaces claim TopN keep-alive slots. Automation-only
    /// workspaces never displace human-operated workspaces.
    public static func slice(
        workspaces: [WorkspaceGroup],
        selectedWorkspaceJid: String?,
        isHumanRunning: (String) -> Bool,
        hasHumanAttention: (String) -> Bool,
        showAll: Bool,
        isFiltering: Bool,
        topN: Int = defaultTopN,
        humanActivityTimestampMs: (WorkspaceGroup) -> Int64,
        hasHumanActivity: (WorkspaceGroup) -> Bool = { _ in true }
    ) -> HCWorkspaceTopNSlice {
        slice(
            workspaces: workspaces,
            selectedWorkspaceJid: selectedWorkspaceJid,
            isRunning: isHumanRunning,
            hasUnreadOrAttention: hasHumanAttention,
            showAll: showAll,
            isFiltering: isFiltering,
            topN: topN,
            activityTimestampMs: humanActivityTimestampMs,
            hasHumanActivity: hasHumanActivity
        )
    }

    /// Receives the active partition. Keep the first appearance of each profile and its row order.
    public static func groupByAgent(_ workspaces: [WorkspaceGroup]) -> [HCWorkspaceAgentGroup] {
        let primary = "__primary__"
        var ids: [String] = []
        var groups: [String: [WorkspaceGroup]] = [:]
        for workspace in workspaces {
            let id = workspace.agentProfileId ?? primary
            if groups[id] == nil {
                if id == primary { ids.insert(id, at: 0) } else { ids.append(id) }
            }
            groups[id, default: []].append(workspace)
        }
        return ids.map { id in
            let members = groups[id] ?? []
            let name = members.lazy.compactMap(\.agentProfileName).first { !$0.isEmpty }
            return HCWorkspaceAgentGroup(
                id: id, title: id == primary ? "主智能体" : (name ?? id),
                isPrimary: id == primary, workspaces: members
            )
        }
    }
}

public struct HCWorkspaceArchivePartitionResult: Sendable, Equatable {
    public let active: [WorkspaceGroup]
    public let archived: [WorkspaceGroup]
    public let matchingArchived: [WorkspaceGroup]
}

public enum HCWorkspaceArchivePartition {
    public static func canArchive(_ workspace: WorkspaceGroup) -> Bool {
        workspace.isHome != true && workspace.isMyHome != true && workspace.readOnly != true
    }

    public static func partition(
        workspaces: [WorkspaceGroup], archivedJids: Set<String>, isSearching: Bool,
        matchesSearch: (WorkspaceGroup) -> Bool = { _ in true }
    ) -> HCWorkspaceArchivePartitionResult {
        var active: [WorkspaceGroup] = []
        var archived: [WorkspaceGroup] = []
        var matches: [WorkspaceGroup] = []
        for workspace in workspaces {
            if archivedJids.contains(workspace.jid) && canArchive(workspace) {
                archived.append(workspace)
                if isSearching && matchesSearch(workspace) { matches.append(workspace) }
            } else {
                active.append(workspace)
            }
        }
        return HCWorkspaceArchivePartitionResult(active: active, archived: archived, matchingArchived: matches)
    }
}

public enum HCWorkspaceSidebarFilterMode: String, Sendable, Equatable, CaseIterable {
    case all, active
    public var label: String { self == .all ? "全部" : "进行中·未读" }
}

public enum HCWorkspaceSidebarFilterPolicy {
    public static func isFilterActive(mode: HCWorkspaceSidebarFilterMode, query: String) -> Bool {
        mode != .all || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func shouldShowFilterBar(
        totalWorkspaces: Int, hasAttention: Bool, mode: HCWorkspaceSidebarFilterMode,
        query: String, manualOpen: Bool = false
    ) -> Bool {
        totalWorkspaces > HCWorkspaceTopNFolding.defaultTopN || hasAttention || manualOpen
            || isFilterActive(mode: mode, query: query)
    }

    public static func matches(
        workspace: WorkspaceGroup, agentName: String?, mode: HCWorkspaceSidebarFilterMode,
        query: String, isRunning: Bool, hasUnreadOrAttention: Bool, sessionMatchesQuery: Bool = false
    ) -> Bool {
        guard mode == .all || isRunning || hasUnreadOrAttention else { return false }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty || sessionMatchesQuery { return true }
        return [workspace.name, workspace.folder, agentName ?? "", workspace.agentProfileName ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(term) }
    }
}

public enum HCWorkspaceResolvedIcon: Equatable, Sendable {
    case emoji(String)
    case automatic(HCWorkspaceAutoIconKind)
}

public enum HCWorkspaceIconResolver {
    public static func resolve(
        _ workspace: WorkspaceGroup, customIcon: String?, showsAgentAvatar: Bool
    ) -> HCWorkspaceResolvedIcon {
        if let icon = workspace.iconEmoji {
            return .emoji(icon)
        }
        if workspace.iconEmojiKnown != true, let icon = WorkspaceGroup.normalizedIcon(customIcon) {
            return .emoji(icon)
        }
        if showsAgentAvatar, let avatar = WorkspaceGroup.normalizedIcon(workspace.agentProfileAvatarEmoji) {
            return .emoji(avatar)
        }
        return .automatic(.classify(workspace))
    }

    /// Count the whole agent group before archiving, searching or folding.
    public static func avatarJids(in workspaces: [WorkspaceGroup]) -> Set<String> {
        var result = Set<String>()
        for group in HCWorkspaceTopNFolding.groupByAgent(workspaces) {
            for ws in group.workspaces where group.workspaces.count == 1 || ws.isHome == true || ws.isMyHome == true {
                result.insert(ws.jid)
            }
        }
        return result
    }
}

public extension HCWorkspaceAttentionProjection {
    static func hasOtherWorkspaceAttention(
        scope: SessionFeed.Scope, candidates: some Sequence<HCWorkspaceAttentionCandidate>
    ) -> Bool {
        guard case let .workspace(jid) = scope else { return false }
        return candidates.contains { $0.id != jid && $0.primarySignal != nil }
    }
}

public struct HCWorkspaceScopeSwitcherProjection: Sendable {
    public let groups: [HCWorkspaceAgentGroup]
    public let archived: [WorkspaceGroup]
    public let attention: HCWorkspaceAttentionResult
    public let isSearching: Bool

    public init(candidates: [HCWorkspaceAttentionCandidate], query: String) {
        var seen = Set<String>()
        let unique = candidates.filter { seen.insert($0.id).inserted }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        isSearching = !term.isEmpty
        attention = HCWorkspaceAttentionProjection.project(isSearching ? [] : unique)
        let matches = unique.filter {
            HCWorkspaceSidebarFilterPolicy.matches(
                workspace: $0.workspace, agentName: $0.agentName, mode: .all, query: term,
                isRunning: $0.isRunning, hasUnreadOrAttention: $0.primarySignal != nil
            )
        }
        let partition = HCWorkspaceArchivePartition.partition(
            workspaces: matches.map(\.workspace), archivedJids: Set(matches.filter(\.isArchived).map(\.id)),
            isSearching: false
        )
        groups = HCWorkspaceTopNFolding.groupByAgent(partition.active)
        archived = partition.archived
    }
}
