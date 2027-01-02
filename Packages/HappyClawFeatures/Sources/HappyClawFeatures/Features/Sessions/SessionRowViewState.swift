import Foundation
import HappyClawCore
import HappyClawKit

/// Trailing status shown on a conversation list row (takes priority over timestamp).
public enum SessionRowTrailingStatus: Equatable, Hashable, Sendable {
    case stopping
    case running
    case waitingAnswer
    case failed
    case usageLimitWait

    public var label: String {
        switch self {
        case .stopping: return "停止中"
        case .running: return "运行中"
        case .waitingAnswer: return "等你回答"
        case .failed: return "失败"
        case .usageLimitWait: return "额度等待"
        }
    }
}

/// What a worker row outside a fold shows and offers: its "#N 后台任务" tag, and stopping its task
/// in place of the conversation actions (pin, rename, delete, interrupt) that do not fit a worker.
public struct SessionRowWorkerInfo: Equatable, Hashable, Sendable {
    public let tag: String
    /// The work item, when known.
    public let itemId: String?
    public let canStop: Bool
    public let isBusy: Bool
    /// The task waits on you (approval, blocked, a question): the row rises into 等你回复 like a
    /// parent whose folded task waits on you.
    public let needsYou: Bool
    /// Why it waits on you ("待审批", "受阻"…), shown beside the tag; `nil` otherwise.
    public let stageLabel: String?

    public init(tag: String, itemId: String?, canStop: Bool, isBusy: Bool, needsYou: Bool = false, stageLabel: String? = nil) {
        self.tag = tag
        self.itemId = itemId
        self.canStop = canStop
        self.isBusy = isBusy
        self.needsYou = needsYou
        self.stageLabel = stageLabel
    }
}

/// Minimalist trailing badge on a parent conversation row in the expanded sidebar (`• 4`)
/// when its background-task subtasks are collapsed into the parent row itself (FLP-498).
public struct SessionRowWorkItemBadge: Equatable, Hashable, Sendable {
    public enum Tone: Equatable, Hashable, Sendable {
        case needsYou
        case running
        case quiet
    }

    public let total: Int
    public let needsYouCount: Int
    public let activeCount: Int
    public let isExpanded: Bool

    public init(total: Int, needsYouCount: Int, activeCount: Int, isExpanded: Bool) {
        self.total = total
        self.needsYouCount = needsYouCount
        self.activeCount = activeCount
        self.isExpanded = isExpanded
    }

    public var tone: Tone {
        if needsYouCount > 0 { return .needsYou }
        if activeCount > 0 { return .running }
        return .quiet
    }

    public var accessibilityLabel: String {
        var parts = ["后台任务 \(total) 个"]
        if needsYouCount > 0 { parts.append("\(needsYouCount) 个待你处理") }
        else if activeCount > 0 { parts.append("\(activeCount) 个进行中") }
        return parts.joined(separator: "，")
    }
}

/// Restrained monochrome presentation rules for expanded sidebar row badges & indicators (FLP-533):
/// keeps count pills and status labels quiet neutral monochrome, reserving a subtle semantic color
/// cue strictly for genuine "needs your reply / approval" (and failed) states.
public enum HCSidebarBadgeStylePolicy: Sendable {
    public enum IndicatorTint: Equatable, Sendable {
        case monochromeMuted
        case monochromePrimary
        case semanticWarning
        case semanticDanger
    }

    public static func showsWorkItemBadgeDot(for tone: SessionRowWorkItemBadge.Tone) -> Bool {
        tone == .needsYou
    }

    public static func workItemBadgeDotTint(for tone: SessionRowWorkItemBadge.Tone) -> IndicatorTint {
        switch tone {
        case .needsYou: return .semanticWarning
        case .running, .quiet: return .monochromeMuted
        }
    }

    public static func trailingStatusTint(for status: SessionRowTrailingStatus) -> IndicatorTint {
        switch status {
        case .waitingAnswer: return .semanticWarning
        case .failed: return .semanticDanger
        case .running, .stopping, .usageLimitWait: return .monochromeMuted
        }
    }
}

/// Precomputed, pure-value render state for a single minimal conversation row.
///
/// Row views take only this value (`Equatable`) and callbacks; they never touch `AppStore`,
/// parse dates, query `Calendar.current`, or inspect `reducerBySessionKey`.
public struct SessionRowViewState: Identifiable, Equatable, Sendable {
    public let id: String
    public let runtimeKey: String
    public let workspaceJid: String
    public let sessionId: String
    public let title: String
    /// Shown in muted small text after the title only when viewing the cross-workspace "全部" list.
    public let workspaceTag: String?
    /// Live state; drives the leading status dot and the optional third line.
    public let trailingStatus: SessionRowTrailingStatus?
    /// Pre-formatted relative time (`刚刚`, `5 分钟前`, `昨天`, `M月d日`).
    public let timeLabel: String?
    /// One-line preview of the last message, when the server sent one.
    public let preview: String?
    public let isUnread: Bool
    public let isPinned: Bool
    public let isSelected: Bool
    public let isAutomationRun: Bool
    public let isSpawn: Bool
    public let isImBindable: Bool
    public let isWorkspaceReadOnly: Bool
    public let accessibilityId: String
    /// A worker row shown outside a fold (orphan, search, status filter): its tag and actions.
    public var worker: SessionRowWorkerInfo? = nil
    /// "#12 后台任务" on a worker row shown outside a fold.
    public var workItemTag: String? { worker?.tag }
    /// The tag plus why the task waits on you ("#12 后台任务 · 待审批"); the stage is left out when
    /// the live status already reads 等你回答.
    public var workItemLead: String? {
        guard let worker else { return nil }
        guard let stage = worker.stageLabel, !stage.isEmpty, trailingStatus != .waitingAnswer else { return worker.tag }
        return "\(worker.tag) · \(stage)"
    }
    /// Fold lines for background-task workers follow this row in the same group.
    public var hasWorkItemFold = false
    /// Minimalist trailing badge (`• N`) used by the expanded sidebar when background subtasks
    /// are folded directly into the parent row (tapping expands/collapses subtask rows).
    public var workItemFoldBadge: SessionRowWorkItemBadge? = nil
    /// Custom sidebar group membership (nil when ungrouped, pinned, or archived).
    public var customGroupId: String? = nil
    public var customGroupName: String? = nil
    /// Whether this conversation is locally archived into the trailing "已归档" section.
    public var isArchived: Bool = false

    public var isActiveOrStopping: Bool {
        trailingStatus == .running || trailingStatus == .stopping
    }

    public var isStopping: Bool {
        trailingStatus == .stopping
    }
}

/// Precomputed render state for a collapsed/expanded automation-run group row within a time bucket.
public struct AutomationGroupViewState: Identifiable, Equatable, Sendable {
    public let id: String
    public let bucket: SessionFeedGrouping.Bucket
    public let count: Int
    public let failedCount: Int
    public let runningCount: Int
    public let isExpanded: Bool
    public let summaryText: String

    public init(bucket: SessionFeedGrouping.Bucket, count: Int, failedCount: Int, runningCount: Int, isExpanded: Bool) {
        self.id = SessionFeedGrouping.AutomationGroup.id(for: bucket)
        self.bucket = bucket
        self.count = count
        self.failedCount = failedCount
        self.runningCount = runningCount
        self.isExpanded = isExpanded
        if failedCount > 0 {
            self.summaryText = "自动化运行 \(count) 次 · \(failedCount) 次失败"
        } else {
            self.summaryText = "自动化运行 \(count) 次"
        }
    }

    public init(group: SessionFeedGrouping.AutomationGroup, isExpanded: Bool) {
        self.init(
            bucket: group.bucket,
            count: group.count,
            failedCount: group.failedCount,
            runningCount: group.runningCount,
            isExpanded: isExpanded
        )
    }
}

public enum SessionFeedRenderedEntry: Identifiable, Equatable, Sendable {
    case row(SessionRowViewState)
    case automationGroup(AutomationGroupViewState)
    /// A line of a parent row's folded background tasks; always follows that row.
    case workItem(WorkItemFoldEntryViewState)

    public var id: String {
        switch self {
        case .row(let state): return state.id
        case .automationGroup(let group): return group.id
        case .workItem(let state): return state.id
        }
    }
}

public struct SessionFeedRenderedSection: Identifiable, Equatable, Sendable {
    public let bucket: SessionFeedGrouping.Bucket
    public let title: String
    public let customGroupId: String?
    public var entries: [SessionFeedRenderedEntry]

    public var id: String {
        if let customGroupId {
            return "group::\(customGroupId)"
        }
        return "bucket::\(bucket.rawValue)"
    }

    /// Number of conversation rows (automation group rows excluded) shown in the section header.
    public var rowCount: Int {
        entries.reduce(0) { count, entry in
            if case .row = entry { return count + 1 }
            return count
        }
    }

    public init(
        bucket: SessionFeedGrouping.Bucket,
        title: String? = nil,
        customGroupId: String? = nil,
        entries: [SessionFeedRenderedEntry]
    ) {
        self.bucket = bucket
        self.title = title ?? bucket.title
        self.customGroupId = customGroupId
        self.entries = entries
    }
}

/// Coarse-grained live state snapshot observed by `SessionFeedModel` without subscribing to
/// per-delta stream buffers or message arrays.
struct SessionRowLiveInput: Equatable, Sendable {
    var streamingKeys: Set<String> = []
    var stoppingKeys: Set<String> = []
    var runningRunnerKeys: Set<String> = []
    var idleRunnerKeys: Set<String> = []
    var hasSyncedActiveRunSnapshot: Bool = false
    var waitingAnswerKeys: Set<String> = []
    var usageLimitKeys: Set<String> = []
    var unreadKeys: Set<String> = []
    var failedKeys: Set<String> = []
    var selectedKey: String? = nil

    func trailingStatus(for row: SessionFeed.Row, runtimeKey: String) -> SessionRowTrailingStatus? {
        if stoppingKeys.contains(runtimeKey) {
            return .stopping
        }
        // Priority per #121 v2 spec: 运行中 / 等你回答 / 失败 / 额度等待
        let isRunning: Bool
        if streamingKeys.contains(runtimeKey) || runningRunnerKeys.contains(runtimeKey) {
            isRunning = true
        } else if idleRunnerKeys.contains(runtimeKey) || hasSyncedActiveRunSnapshot {
            isRunning = false
        } else {
            isRunning = row.serverStatus == .running
        }
        if isRunning {
            return waitingAnswerKeys.contains(runtimeKey) ? .waitingAnswer : .running
        }
        if waitingAnswerKeys.contains(runtimeKey) {
            return .waitingAnswer
        }
        if row.serverStatus == .error || failedKeys.contains(runtimeKey) {
            return .failed
        }
        if usageLimitKeys.contains(runtimeKey) {
            return .usageLimitWait
        }
        return nil
    }

    func changedRuntimeKeys(from previous: SessionRowLiveInput) -> Set<String> {
        var changed: Set<String> = []
        changed.formUnion(streamingKeys.symmetricDifference(previous.streamingKeys))
        changed.formUnion(stoppingKeys.symmetricDifference(previous.stoppingKeys))
        changed.formUnion(runningRunnerKeys.symmetricDifference(previous.runningRunnerKeys))
        changed.formUnion(idleRunnerKeys.symmetricDifference(previous.idleRunnerKeys))
        changed.formUnion(waitingAnswerKeys.symmetricDifference(previous.waitingAnswerKeys))
        changed.formUnion(usageLimitKeys.symmetricDifference(previous.usageLimitKeys))
        changed.formUnion(unreadKeys.symmetricDifference(previous.unreadKeys))
        changed.formUnion(failedKeys.symmetricDifference(previous.failedKeys))
        if selectedKey != previous.selectedKey {
            if let old = previous.selectedKey { changed.insert(old) }
            if let new = selectedKey { changed.insert(new) }
        }
        return changed
    }

    func makeRowViewState(
        for row: SessionFeed.Row,
        showWorkspaceTag: Bool,
        boundaries: SessionTimeDisplay.Boundaries,
        calendar: Calendar,
        worker: SessionRowWorkerInfo? = nil,
        hasWorkItemFold: Bool = false,
        workItemFoldBadge: SessionRowWorkItemBadge? = nil,
        customGroup: HCSidebarCustomGroup? = nil,
        isArchived: Bool = false
    ) -> SessionRowViewState {
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: row.workspaceJid, sessionId: row.session.id)
        let status = trailingStatus(for: row, runtimeKey: runtimeKey)
        let timestamp = row.activityTimestamp > 0
            ? row.activityTimestamp
            : SessionTimestampCache.shared.time(of: row.session)
        let timeLabel = SessionTimeDisplay.relativeFormat(timestamp: timestamp, boundaries: boundaries, calendar: calendar)
        let preview = SessionPreviewText.plain(row.session.lastMessagePreview)
        let effectiveGroup = (row.session.isPinned || isArchived) ? nil : customGroup
        return SessionRowViewState(
            id: row.id,
            runtimeKey: runtimeKey,
            workspaceJid: row.workspaceJid,
            sessionId: row.session.id,
            title: row.session.name,
            workspaceTag: showWorkspaceTag ? row.workspaceName : nil,
            trailingStatus: status,
            timeLabel: timeLabel,
            preview: preview,
            isUnread: unreadKeys.contains(runtimeKey),
            isPinned: row.session.isPinned,
            isSelected: selectedKey == runtimeKey,
            isAutomationRun: SessionFeedVisibility.isAutomationRun(row.session),
            isSpawn: row.session.kind == "spawn",
            isImBindable: row.session.isImBindable,
            isWorkspaceReadOnly: row.workspace.readOnly == true,
            accessibilityId: UnifiedFeedOrdering.accessibilityIdentifier(
                workspaceJid: row.workspaceJid,
                sessionId: row.session.id
            ),
            worker: worker,
            hasWorkItemFold: hasWorkItemFold,
            workItemFoldBadge: workItemFoldBadge,
            customGroupId: effectiveGroup?.id,
            customGroupName: effectiveGroup?.name,
            isArchived: isArchived
        )
    }
}

extension SessionFeedRenderedSection {
    /// Rows waiting on your answer move into a leading 等你回复 section (Hermex: "sessions waiting
    /// for you rise to the top"). A view-level reshuffle over already-rendered sections, so the
    /// feed's incremental paths are untouched; rows keep their ids and appear exactly once.
    ///
    /// A row moves together with its folded background-task lines, and a parent whose folded
    /// task waits on you rises too (persona: a waiting subagent elevates its parent to Needs you).
    public static func liftingWaiting(_ sections: [SessionFeedRenderedSection]) -> [SessionFeedRenderedSection] {
        /// Entries split into units: a row (or automation group) and the fold lines after it.
        func units(_ entries: [SessionFeedRenderedEntry]) -> [[SessionFeedRenderedEntry]] {
            var result: [[SessionFeedRenderedEntry]] = []
            for entry in entries {
                if case .workItem = entry, !result.isEmpty {
                    result[result.count - 1].append(entry)
                } else {
                    result.append([entry])
                }
            }
            return result
        }
        func waits(_ unit: [SessionFeedRenderedEntry]) -> Bool {
            guard case let .row(state)? = unit.first else { return false }
            if state.trailingStatus == .waitingAnswer
                || state.worker?.needsYou == true
                || (state.workItemFoldBadge?.needsYouCount ?? 0) > 0 {
                return true
            }
            return unit.contains { entry in
                if case let .workItem(line) = entry { return line.needsYou }
                return false
            }
        }
        var lifted: [SessionFeedRenderedEntry] = []
        var rest: [SessionFeedRenderedSection] = []
        for section in sections {
            var kept: [SessionFeedRenderedEntry] = []
            for unit in units(section.entries) {
                if waits(unit) { lifted += unit } else { kept += unit }
            }
            if !kept.isEmpty {
                rest.append(SessionFeedRenderedSection(
                    bucket: section.bucket,
                    title: section.title,
                    customGroupId: section.customGroupId,
                    entries: kept
                ))
            }
        }
        guard !lifted.isEmpty else { return sections }
        return [SessionFeedRenderedSection(bucket: .needsYou, entries: lifted)] + rest
    }

    /// Re-projects rendered sections with custom sidebar groups and locally archived sessions while
    /// preserving strict single-slot exclusivity across Pinned, Custom Groups, Recent, and Archived
    /// (zero duplicates). Folded work-item child lines stay attached to their parent row unit.
    public static func projectingCustomGroups(
        _ sections: [SessionFeedRenderedSection],
        groups: [HCSidebarCustomGroup],
        assignedGroupId: (String) -> String?,
        isArchived: (String) -> Bool = { _ in false }
    ) -> [SessionFeedRenderedSection] {
        let definedIds = Set(groups.map(\.id))

        func units(_ entries: [SessionFeedRenderedEntry]) -> [[SessionFeedRenderedEntry]] {
            var result: [[SessionFeedRenderedEntry]] = []
            for entry in entries {
                if case .workItem = entry, !result.isEmpty {
                    result[result.count - 1].append(entry)
                } else {
                    result.append([entry])
                }
            }
            return result
        }

        var pinnedSections: [SessionFeedRenderedSection] = []
        var customEntriesByGroupId: [String: [SessionFeedRenderedEntry]] = [:]
        var recentSections: [SessionFeedRenderedSection] = []
        var archivedEntries: [SessionFeedRenderedEntry] = []
        var seenRowRuntimeKeys = Set<String>()

        for section in sections {
            var keptForSection: [SessionFeedRenderedEntry] = []
            for unit in units(section.entries) {
                guard case let .row(rowState)? = unit.first else {
                    keptForSection += unit
                    continue
                }
                guard seenRowRuntimeKeys.insert(rowState.runtimeKey).inserted else { continue }
                if isArchived(rowState.runtimeKey) {
                    archivedEntries += unit
                    continue
                }
                let slot = HCSidebarSlotProjection.resolveSlot(
                    isPinned: rowState.isPinned,
                    customGroupId: assignedGroupId(rowState.runtimeKey),
                    definedGroupIds: definedIds
                )
                switch slot {
                case .pinned:
                    keptForSection += unit
                case let .customGroup(groupId):
                    customEntriesByGroupId[groupId, default: []] += unit
                case .recent:
                    keptForSection += unit
                }
            }
            guard !keptForSection.isEmpty else { continue }
            let rebuilt = SessionFeedRenderedSection(
                bucket: section.bucket,
                title: section.title,
                customGroupId: section.customGroupId,
                entries: keptForSection
            )
            if section.bucket == .pinned || section.bucket == .needsYou {
                pinnedSections.append(rebuilt)
            } else {
                recentSections.append(rebuilt)
            }
        }

        let customSections: [SessionFeedRenderedSection] = groups.compactMap { group in
            guard let entries = customEntriesByGroupId[group.id], !entries.isEmpty else { return nil }
            return SessionFeedRenderedSection(
                bucket: .customGroup,
                title: group.name,
                customGroupId: group.id,
                entries: entries
            )
        }
        var result = pinnedSections + customSections + recentSections
        if !archivedEntries.isEmpty {
            result.append(SessionFeedRenderedSection(
                bucket: .archived,
                entries: archivedEntries
            ))
        }
        return result
    }
}
