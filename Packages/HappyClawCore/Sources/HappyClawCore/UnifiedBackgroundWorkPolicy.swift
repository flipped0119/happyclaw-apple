import Foundation
import HappyClawKit

/// Bucket classification for the composer-docked background work drawer.
/// - `empty`: 0 items (dock hidden unless there is a workspace error).
/// - `compact`: 1...2 items (expanded by default so active work stays immediately readable).
/// - `many`: >= 3 items (collapsed into a single summary bar by default so parallel tasks never crowd chat).
public enum BackgroundDockBucket: String, Sendable, Equatable, Hashable {
    case empty
    case compact
    case many
}

/// Bucket-scoped disclosure state machine for the unified background work dock.
///
/// Crossing the `<= 2` / `>= 3` boundary or emptying to `0` resets `manualOverride` so the
/// auto-expand / auto-collapse policy naturally re-engages, while staying within the same bucket
/// (e.g. 3 -> 4 items while the user opened the drawer to inspect) preserves their manual toggle.
public struct BackgroundDockExpandState: Sendable, Equatable, Hashable {
    public var bucket: BackgroundDockBucket
    public var manualOverride: Bool?

    public init(bucket: BackgroundDockBucket, manualOverride: Bool? = nil) {
        self.bucket = bucket
        self.manualOverride = manualOverride
    }

    public init(count: Int) {
        self.bucket = Self.bucket(for: count)
        self.manualOverride = nil
    }

    public static func bucket(for count: Int) -> BackgroundDockBucket {
        if count <= 0 { return .empty }
        return count <= UnifiedBackgroundWorkPolicy.autoExpandMax ? .compact : .many
    }

    public static func defaultExpanded(count: Int) -> Bool {
        count > 0 && count <= UnifiedBackgroundWorkPolicy.autoExpandMax
    }

    public func reconciled(for count: Int) -> BackgroundDockExpandState {
        let nextBucket = Self.bucket(for: count)
        if nextBucket == bucket {
            return self
        }
        return BackgroundDockExpandState(bucket: nextBucket, manualOverride: nil)
    }

    public mutating func reconcile(count: Int) {
        self = reconciled(for: count)
    }

    public func isExpanded(count: Int) -> Bool {
        guard count > 0 else { return false }
        let current = reconciled(for: count)
        if let manualOverride = current.manualOverride {
            return manualOverride
        }
        return Self.defaultExpanded(count: count)
    }

    public func toggled(count: Int) -> BackgroundDockExpandState {
        let current = reconciled(for: count)
        guard count > 0 else { return current }
        let expandedNow = current.isExpanded(count: count)
        return BackgroundDockExpandState(bucket: current.bucket, manualOverride: !expandedNow)
    }

    public mutating func toggle(count: Int) {
        self = toggled(count: count)
    }
}

/// Origin category of an item rendered in the unified background work surfaces.
public enum UnifiedBackgroundKind: String, Sendable, Equatable, Hashable {
    case delegated
    case sdk
}

/// Unified urgency/lifecycle status shared across delegated Workers and SDK background tasks.
public enum UnifiedBackgroundStatus: String, Sendable, Equatable, Hashable {
    case attention
    case failed
    case running
    case completed
    case stopped

    /// Sort priority: higher urgency sorts first (`0 = attention`, `1 = failed`, `2 = running`, `3 = ended`).
    public var priority: Int {
        switch self {
        case .attention: return 0
        case .failed: return 1
        case .running: return 2
        case .completed, .stopped: return 3
        }
    }
}

/// Single merged row model for both composer Dock and full Background Tasks Sheet.
public struct UnifiedBackgroundItem: Identifiable, Sendable, Equatable {
    public var id: String { key }
    public let key: String
    public let kind: UnifiedBackgroundKind
    public let status: UnifiedBackgroundStatus
    /// Higher urgency sorts first (`0 = attention`, `1 = failed`, `2 = running`, `3 = ended`).
    public let priority: Int
    public let title: String
    public let subtitle: String?
    public let statusLabel: String
    public let startedAtMs: Int64
    public let endedAtMs: Int64?
    public let seq: Int?
    public let workItem: WorkItem?
    public let sdkTask: SessionBackgroundTask?

    public init(
        key: String,
        kind: UnifiedBackgroundKind,
        status: UnifiedBackgroundStatus,
        priority: Int,
        title: String,
        subtitle: String?,
        statusLabel: String,
        startedAtMs: Int64,
        endedAtMs: Int64?,
        seq: Int?,
        workItem: WorkItem?,
        sdkTask: SessionBackgroundTask?
    ) {
        self.key = key
        self.kind = kind
        self.status = status
        self.priority = priority
        self.title = title
        self.subtitle = subtitle
        self.statusLabel = statusLabel
        self.startedAtMs = startedAtMs
        self.endedAtMs = endedAtMs
        self.seq = seq
        self.workItem = workItem
        self.sdkTask = sdkTask
    }
}

/// Single-vocabulary count summary derived from a unified list of background work items.
public struct UnifiedBackgroundSummary: Sendable, Equatable {
    public let total: Int
    public let attention: Int
    public let running: Int
    public let failed: Int
    public let completed: Int
    public let stopped: Int

    public static let empty = UnifiedBackgroundSummary(
        total: 0,
        attention: 0,
        running: 0,
        failed: 0,
        completed: 0,
        stopped: 0
    )

    public init(
        total: Int,
        attention: Int,
        running: Int,
        failed: Int,
        completed: Int,
        stopped: Int
    ) {
        self.total = total
        self.attention = attention
        self.running = running
        self.failed = failed
        self.completed = completed
        self.stopped = stopped
    }

    public var hasActive: Bool {
        running > 0 || attention > 0
    }

    public var ended: Int {
        completed + stopped
    }

    /// Formatted single-line summary matching Web `BackgroundWorkDock` count vocabulary.
    public var summaryText: String? {
        guard total > 0 else { return nil }
        var parts: [String] = []
        if attention > 0 {
            parts.append("\(attention) 个等你处理")
        }
        if failed > 0 {
            parts.append("\(failed) 个失败")
        }
        if running > 0 {
            parts.append("\(running) 个进行中")
        }
        if parts.isEmpty {
            parts.append("\(total) 个已结束")
        }
        return parts.joined(separator: " · ")
    }
}

/// Partitioned sections for the full Background Tasks Sheet (fail-visible Attention, Running, Ended).
public struct UnifiedBackgroundPanelSections: Sendable, Equatable {
    public let attention: [UnifiedBackgroundItem]
    public let running: [UnifiedBackgroundItem]
    public let ended: [UnifiedBackgroundItem]
    public let all: [UnifiedBackgroundItem]
    public let summary: UnifiedBackgroundSummary

    public static let empty = UnifiedBackgroundPanelSections(
        attention: [],
        running: [],
        ended: [],
        all: [],
        summary: .empty
    )

    public init(
        attention: [UnifiedBackgroundItem],
        running: [UnifiedBackgroundItem],
        ended: [UnifiedBackgroundItem],
        all: [UnifiedBackgroundItem],
        summary: UnifiedBackgroundSummary
    ) {
        self.attention = attention
        self.running = running
        self.ended = ended
        self.all = all
        self.summary = summary
    }
}

/// Pure, platform-independent unification, sorting, and disclosure policy for session background work
/// (delegated multi-task Workers + SDK background tasks).
///
/// Mirrors Web `web/src/lib/background-work.ts` and persona's single-predicate / single-count
/// vocabulary so the composer Dock and the full Background Tasks Sheet never disagree.
public enum UnifiedBackgroundWorkPolicy {
    public static let blockedConcurrencyLabel = "等待输入（不占并发名额）"

    public static func isBlockedWaitingInput(_ item: WorkItem) -> Bool {
        !WorkItemPolicy.isEnded(item) && WorkItemPolicy.effectiveStage(item) == "blocked"
    }

    /// `<= 2` items default-expand; `>= 3` items default-collapse into a single summary bar.
    public static let autoExpandMax = 2

    private static let syntheticSourceKinds: Set<String> = [
        "work_item_input",
        "automation_prompt",
    ]

    public static func lastPersonMessageAtMs(in messages: [ChatMessage]) -> Int64? {
        for message in messages.reversed() {
            if message.isFromMe || message.sender == "__system__" {
                continue
            }
            if let sourceKind = message.sourceKind, syntheticSourceKinds.contains(sourceKind) {
                continue
            }
            if let date = WorkItemPolicy.parseTimestamp(message.timestamp) {
                return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
            }
        }
        return nil
    }

    public static func sdkStatusLabel(for status: SessionBackgroundTaskStatus) -> String {
        switch status {
        case .running: return "运行中"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .stopped: return "已停止"
        case let .unknown(raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "未知" : trimmed
        }
    }

    public static func sdkKindLabel(for taskType: String) -> String {
        if SessionBackgroundTask.isMCPTaskType(taskType) { return SessionBackgroundTask.mcpKindLabel }
        if taskType == "local_bash" { return "命令" }
        if taskType == "monitor" || taskType.hasPrefix("monitor_") { return "监视器" }
        if taskType == "local_workflow" { return "工作流" }
        if taskType == "local_agent" || taskType == "remote_agent" || taskType == "in_process_teammate" {
            return "子代理"
        }
        return "后台任务"
    }

    public static func sdkKindSymbolName(for taskType: String) -> String {
        if SessionBackgroundTask.isMCPTaskType(taskType) { return "powerplug" }
        if taskType == "local_bash" { return "terminal" }
        if taskType == "monitor" || taskType.hasPrefix("monitor_") { return "dot.radiowaves.left.and.right" }
        if taskType == "local_workflow" { return "point.3.connected.trianglepath.dotted" }
        if taskType == "local_agent" || taskType == "remote_agent" || taskType == "in_process_teammate" {
            return "cpu"
        }
        return "square.stack.3d.up"
    }

    public static func formatElapsed(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let mins = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }

    public static func unifiedStatus(for item: WorkItem) -> UnifiedBackgroundStatus {
        let stage = WorkItemPolicy.effectiveStage(item)
        let trimmedStatus = item.status.trimmingCharacters(in: .whitespacesAndNewlines)
        if !WorkItemPolicy.isEnded(item) {
            if stage == "answer" || stage == "approval" || stage == "blocked" || stage == "waiting_human" {
                return .attention
            }
            if stage == "failed" {
                return .failed
            }
            return .running
        }
        if stage == "failed" || trimmedStatus == "failed" {
            return .failed
        }
        if stage == "stopped" || stage == "cancelled" || trimmedStatus == "stopped" || trimmedStatus == "cancelled" {
            return .stopped
        }
        return .completed
    }

    public static func unifiedStatus(for task: SessionBackgroundTask) -> UnifiedBackgroundStatus {
        switch task.status {
        case .running: return .running
        case .failed: return .failed
        case .stopped: return .stopped
        case .completed: return .completed
        case .unknown:
            return task.endedAt != nil ? .stopped : .running
        }
    }

    public static func makeUnifiedItem(from item: WorkItem) -> UnifiedBackgroundItem {
        let status = unifiedStatus(for: item)
        let presentation = WorkItemPolicy.presentation(for: item)
        let updatedMs = parseIsoMs(item.updatedAt)
        let endedMs = item.endedAt.flatMap(parseIsoMs)
        return UnifiedBackgroundItem(
            key: "work:\(item.id)",
            kind: .delegated,
            status: status,
            priority: status.priority,
            title: item.title,
            subtitle: presentation.previewText,
            statusLabel: isBlockedWaitingInput(item) ? blockedConcurrencyLabel : presentation.stageLabel,
            startedAtMs: updatedMs ?? 0,
            endedAtMs: endedMs,
            seq: item.seq,
            workItem: item,
            sdkTask: nil
        )
    }

    public static func makeUnifiedItem(from task: SessionBackgroundTask) -> UnifiedBackgroundItem {
        let status = unifiedStatus(for: task)
        let summaryTrimmed = task.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolTrimmed = task.lastToolName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle: String?
        if let summaryTrimmed, !summaryTrimmed.isEmpty {
            subtitle = summaryTrimmed
        } else if let toolTrimmed, !toolTrimmed.isEmpty {
            subtitle = toolTrimmed
        } else {
            subtitle = nil
        }
        let resolvedTitle = task.resolvedTitle
        return UnifiedBackgroundItem(
            key: "sdk:\(task.id)",
            kind: .sdk,
            status: status,
            priority: status.priority,
            title: resolvedTitle,
            subtitle: subtitle,
            statusLabel: sdkStatusLabel(for: task.status),
            startedAtMs: task.startedAt,
            endedAtMs: task.endedAt,
            seq: nil,
            workItem: nil,
            sdkTask: task
        )
    }

    /// Strict total lexicographic ordering across delegated Workers and SDK background tasks:
    /// 1. `priority` ascending (`0 = attention`, `1 = failed`, `2 = running`, `3 = ended`)
    /// 2. Ended (`priority == 3`): newest finished first (`endedAtMs ?? startedAtMs` descending),
    ///    then `kindRank` (`.delegated` before `.sdk`), then `seq` ascending, then `key` ascending.
    /// 3. Active (`priority < 3`): `kindRank` (`.delegated` before `.sdk`), then within `.delegated`
    ///    `seq` ascending, within `.sdk` launch order (`startedAtMs` ascending), then `key` ascending.
    ///
    /// Mapping every item onto a single tuple guarantees strict weak ordering (transitivity,
    /// irreflexivity, antisymmetry) across any mix of `.delegated` and `.sdk` items.
    public static func sortsBefore(_ lhs: UnifiedBackgroundItem, _ rhs: UnifiedBackgroundItem) -> Bool {
        if lhs.priority != rhs.priority {
            return lhs.priority < rhs.priority
        }
        let lKindRank = lhs.kind == .delegated ? 0 : 1
        let rKindRank = rhs.kind == .delegated ? 0 : 1

        if lhs.priority == 3 {
            let lTime = lhs.endedAtMs ?? lhs.startedAtMs
            let rTime = rhs.endedAtMs ?? rhs.startedAtMs
            if lTime != rTime { return lTime > rTime }
            if lKindRank != rKindRank { return lKindRank < rKindRank }
            let lSeq = lhs.seq ?? 0
            let rSeq = rhs.seq ?? 0
            if lSeq != rSeq { return lSeq < rSeq }
            return lhs.key < rhs.key
        }

        if lKindRank != rKindRank {
            return lKindRank < rKindRank
        }
        if lhs.kind == .delegated {
            let lSeq = lhs.seq ?? 0
            let rSeq = rhs.seq ?? 0
            if lSeq != rSeq { return lSeq < rSeq }
            return lhs.key < rhs.key
        }
        if lhs.startedAtMs != rhs.startedAtMs {
            return lhs.startedAtMs < rhs.startedAtMs
        }
        return lhs.key < rhs.key
    }

    /// Collects the active background work shown in the composer dock for a session:
    /// - Delegated work items: open ones always; ended ones until `personWroteAtMs`.
    /// - SDK background tasks: running ones always; failed ones until `personWroteAtMs`
    ///   (completed/stopped SDK tasks remain accessible in the full Background Tasks Sheet).
    public static func selectDockItems(
        workItems: [WorkItem],
        sdkTasks: [SessionBackgroundTask],
        sessionId: String,
        personWroteAtMs: Int64?,
        includeDelegated: Bool = true
    ) -> [UnifiedBackgroundItem] {
        var byKey: [String: UnifiedBackgroundItem] = [:]
        if includeDelegated {
            for item in workItems {
                guard item.isDelegated, item.originAgentId == sessionId else { continue }
                if WorkItemPolicy.isEnded(item) {
                    guard let endedMs = parseIsoMs(item.endedAt ?? item.updatedAt) else { continue }
                    if let personWroteAtMs, endedMs <= personWroteAtMs {
                        continue
                    }
                }
                let unified = makeUnifiedItem(from: item)
                byKey[unified.key] = unified
            }
        }
        for task in sdkTasks {
            let taskUnifiedStatus = unifiedStatus(for: task)
            if taskUnifiedStatus == .running {
                let unified = makeUnifiedItem(from: task)
                byKey[unified.key] = unified
            } else if taskUnifiedStatus == .failed {
                let finishMs = task.endedAt ?? task.updatedAt
                if personWroteAtMs == nil || finishMs > (personWroteAtMs ?? 0) {
                    let unified = makeUnifiedItem(from: task)
                    byKey[unified.key] = unified
                }
            }
        }
        return byKey.values.sorted(by: sortsBefore)
    }

    /// Collects ALL background work for the full Background Tasks Sheet (all delegated workers
    /// belonging to `sessionId` plus all SDK background tasks), split into Attention / Running / Ended.
    public static func selectPanelSections(
        workItems: [WorkItem],
        sdkTasks: [SessionBackgroundTask],
        sessionId: String,
        includeDelegated: Bool = true
    ) -> UnifiedBackgroundPanelSections {
        var byKey: [String: UnifiedBackgroundItem] = [:]
        if includeDelegated {
            for item in workItems {
                guard item.isDelegated, item.originAgentId == sessionId else { continue }
                let unified = makeUnifiedItem(from: item)
                byKey[unified.key] = unified
            }
        }
        for task in sdkTasks {
            let unified = makeUnifiedItem(from: task)
            byKey[unified.key] = unified
        }
        let all = byKey.values.sorted(by: sortsBefore)
        var attention: [UnifiedBackgroundItem] = []
        var running: [UnifiedBackgroundItem] = []
        var ended: [UnifiedBackgroundItem] = []
        for entry in all {
            if entry.status == .attention
                || (entry.workItem.map { !WorkItemPolicy.isEnded($0) } == true && entry.status == .failed) {
                attention.append(entry)
            } else if entry.status == .running {
                running.append(entry)
            } else {
                ended.append(entry)
            }
        }
        return UnifiedBackgroundPanelSections(
            attention: attention,
            running: running,
            ended: ended,
            all: all,
            summary: summarize(all)
        )
    }

    public static func summarize(_ items: [UnifiedBackgroundItem]) -> UnifiedBackgroundSummary {
        var attention = 0
        var running = 0
        var failed = 0
        var completed = 0
        var stopped = 0
        for item in items {
            switch item.status {
            case .attention: attention += 1
            case .running: running += 1
            case .failed: failed += 1
            case .completed: completed += 1
            case .stopped: stopped += 1
            }
        }
        return UnifiedBackgroundSummary(
            total: items.count,
            attention: attention,
            running: running,
            failed: failed,
            completed: completed,
            stopped: stopped
        )
    }

    private static func parseIsoMs(_ raw: String?) -> Int64? {
        guard let date = WorkItemPolicy.parseTimestamp(raw) else { return nil }
        return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }
}
