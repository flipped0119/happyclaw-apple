import Foundation
import HappyClawKit

/// Status filter buckets for the cross-workspace Work Items queue.
public enum WorkItemFilter: String, CaseIterable, Identifiable, Sendable, Equatable {
    case all
    case inProgress
    case needsMe
    case ended

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "全部"
        case .inProgress: return "进行中"
        case .needsMe: return "待我处理"
        case .ended: return "已结束"
        }
    }
}

public struct WorkItemFilterCounts: Sendable, Equatable {
    public let all: Int
    public let inProgress: Int
    public let needsMe: Int
    public let ended: Int

    public init(all: Int, inProgress: Int, needsMe: Int, ended: Int) {
        self.all = all
        self.inProgress = inProgress
        self.needsMe = needsMe
        self.ended = ended
    }

    public func count(for filter: WorkItemFilter) -> Int {
        switch filter {
        case .all: return all
        case .inProgress: return inProgress
        case .needsMe: return needsMe
        case .ended: return ended
        }
    }
}

/// Platform-independent visual presentation derived from `WorkItem.stage ?? WorkItem.status`.
public struct WorkItemPresentation: Sendable, Equatable {
    public enum VisualState: String, Sendable, Equatable {
        case working
        case idle
        case needsHuman
        case completed
        case stopped
        case failed
    }

    public enum Tone: String, Sendable, Equatable {
        case accent
        case warning
        case success
        case danger
        case neutral
    }

    public let visualState: VisualState
    public let symbolName: String
    public let stageLabel: String
    public let tone: Tone
    public let showsActivityDot: Bool
    public let previewText: String?

    public init(
        visualState: VisualState,
        symbolName: String,
        stageLabel: String,
        tone: Tone,
        showsActivityDot: Bool,
        previewText: String?
    ) {
        self.visualState = visualState
        self.symbolName = symbolName
        self.stageLabel = stageLabel
        self.tone = tone
        self.showsActivityDot = showsActivityDot
        self.previewText = previewText
    }
}

/// Pure aggregation, filtering, sorting, and presentation policy for Work Items.
public enum WorkItemPolicy {
    private static let fractionalISOStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let standardISOStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public static func effectiveStage(_ item: WorkItem) -> String {
        if let stage = item.stage?.trimmingCharacters(in: .whitespacesAndNewlines), !stage.isEmpty {
            return stage
        }
        return item.status.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func isEnded(_ item: WorkItem) -> Bool {
        if item.isEnded { return true }
        let stage = effectiveStage(item)
        if stage == "ready" || stage == "completed" || stage == "ended"
            || stage == "stopped" || stage == "cancelled" {
            return true
        }
        // Legacy status-only failure (`status == "failed"`) is terminal; server open failure
        // (`status == "open", stage == "failed"`) remains open and waits for human triage.
        return item.status.trimmingCharacters(in: .whitespacesAndNewlines) == "failed"
    }

    /// Mirrors HappyClaw server `stageNeedsPerson(stage)` while preserving legacy `waiting_human`.
    public static func needsPerson(_ item: WorkItem) -> Bool {
        guard !isEnded(item) else { return false }
        switch effectiveStage(item) {
        case "approval", "answer", "blocked", "waiting_human", "failed":
            return true
        default:
            return false
        }
    }

    public static func isInProgress(_ item: WorkItem) -> Bool {
        !isEnded(item) && !needsPerson(item)
    }

    public static func presentation(for item: WorkItem) -> WorkItemPresentation {
        let rawStage = effectiveStage(item)
        let trimmedStatus = item.status.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOutcome = item.outcome?.trimmingCharacters(in: .whitespacesAndNewlines)
        let terminalStages: Set<String> = ["ended", "completed", "ready", "stopped", "cancelled", "failed"]
        let resolvedKey: String
        if (rawStage == "ended" || trimmedStatus == "ended"),
           let trimmedOutcome, trimmedOutcome == "failed" || trimmedOutcome == "stopped" {
            resolvedKey = trimmedOutcome
        } else if (trimmedStatus == "ended" || trimmedStatus == "completed" || trimmedStatus == "failed")
            && !terminalStages.contains(rawStage) {
            resolvedKey = trimmedStatus
        } else {
            resolvedKey = rawStage
        }

        let attentionText = HCPlainMarkdownFormatter.displayText(item.attention)
        let summaryText = HCPlainMarkdownFormatter.displayText(item.summary)
        let previewText: String? = attentionText ?? summaryText

        switch resolvedKey {
        case "working", "running", "open":
            return WorkItemPresentation(
                visualState: .working,
                symbolName: "circle.dotted",
                stageLabel: "工作中",
                tone: .accent,
                showsActivityDot: true,
                previewText: previewText
            )
        case "idle":
            return WorkItemPresentation(
                visualState: .idle,
                symbolName: "clock",
                stageLabel: "等待中",
                tone: .neutral,
                showsActivityDot: false,
                previewText: previewText
            )
        case "approval", "waiting_human":
            return WorkItemPresentation(
                visualState: .needsHuman,
                symbolName: "checkmark.seal.fill",
                stageLabel: "待批准",
                tone: .warning,
                showsActivityDot: true,
                previewText: previewText
            )
        case "answer":
            return WorkItemPresentation(
                visualState: .needsHuman,
                symbolName: "questionmark.bubble.fill",
                stageLabel: "等你回答",
                tone: .warning,
                showsActivityDot: true,
                previewText: previewText
            )
        case "blocked":
            return WorkItemPresentation(
                visualState: .needsHuman,
                symbolName: "exclamationmark.triangle.fill",
                stageLabel: "受阻",
                tone: .warning,
                showsActivityDot: true,
                previewText: previewText
            )
        case "ready":
            return WorkItemPresentation(
                visualState: .completed,
                symbolName: "checkmark.circle.fill",
                stageLabel: "已完成",
                tone: .success,
                showsActivityDot: false,
                previewText: previewText
            )
        case "completed", "ended":
            return WorkItemPresentation(
                visualState: .completed,
                symbolName: "checkmark.circle.fill",
                stageLabel: resolvedKey == "completed" ? "已完成" : "已结束",
                tone: .success,
                showsActivityDot: false,
                previewText: previewText
            )
        case "stopped", "cancelled":
            return WorkItemPresentation(
                visualState: .stopped,
                symbolName: "stop.circle.fill",
                stageLabel: "已停止",
                tone: .neutral,
                showsActivityDot: false,
                previewText: previewText
            )
        case "failed":
            return WorkItemPresentation(
                visualState: .failed,
                symbolName: "exclamationmark.circle.fill",
                stageLabel: "失败",
                tone: .danger,
                showsActivityDot: false,
                previewText: previewText
            )
        default:
            let fallbackEnded = isEnded(item)
            return WorkItemPresentation(
                visualState: fallbackEnded ? .completed : .idle,
                symbolName: fallbackEnded ? "checkmark.circle.fill" : "circle.dashed",
                stageLabel: item.stageLabel,
                tone: .neutral,
                showsActivityDot: false,
                previewText: previewText
            )
        }
    }

    private struct TimestampSortKey: Equatable {
        let parsed: Date?
        let raw: String

        init(_ item: WorkItem) {
            let updated = item.updatedAt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ended = item.endedAt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trimmed = updated.isEmpty ? ended : updated
            self.raw = trimmed
            self.parsed = WorkItemPolicy.parseTimestamp(trimmed)
        }

        /// Strict total order on equivalence classes: parsed ISO8601 timestamps strictly precede
        /// unparsed/missing strings, guaranteeing strict weak ordering for `Array.sorted(by:)`.
        static func isStrictlyNewer(_ lhs: TimestampSortKey, than rhs: TimestampSortKey) -> Bool {
            switch (lhs.parsed, rhs.parsed) {
            case let (l?, r?):
                return l > r
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                return lhs.raw > rhs.raw
            }
        }
    }

    public static func parseTimestamp(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let date = try? fractionalISOStyle.parse(trimmed) { return date }
        return try? standardISOStyle.parse(trimmed)
    }

    /// Returns `true` iff `lhs` has a strictly newer timestamp than `rhs` under a strict weak order.
    public static func isStrictlyNewer(_ lhs: WorkItem, than rhs: WorkItem) -> Bool {
        TimestampSortKey.isStrictlyNewer(TimestampSortKey(lhs), than: TimestampSortKey(rhs))
    }

    public static func sortByUpdatedAtDescending(_ items: [WorkItem]) -> [WorkItem] {
        let keyed = items.map { ($0, TimestampSortKey($0)) }
        return keyed.sorted { lhs, rhs in
            if TimestampSortKey.isStrictlyNewer(lhs.1, than: rhs.1) { return true }
            if TimestampSortKey.isStrictlyNewer(rhs.1, than: lhs.1) { return false }
            if lhs.0.seq != rhs.0.seq { return lhs.0.seq > rhs.0.seq }
            return lhs.0.id < rhs.0.id
        }.map(\.0)
    }

    /// Aggregates per-workspace items, `needs=me` items, and ungrouped detail/WS items,
    /// deduplicating by `id` (keeping newest detail) and sorting by `updatedAt` descending.
    public static func aggregate(
        workspaceItems: [[WorkItem]],
        needsMeItems: [WorkItem],
        ungroupedItems: [WorkItem] = [],
        latestByID: [String: WorkItem] = [:]
    ) -> [WorkItem] {
        var mergedByID: [String: (item: WorkItem, key: TimestampSortKey)] = [:]
        func accept(_ item: WorkItem) {
            let itemKey = TimestampSortKey(item)
            let candidate: WorkItem
            let candidateKey: TimestampSortKey
            if let latest = latestByID[item.id] {
                let latestKey = TimestampSortKey(latest)
                if TimestampSortKey.isStrictlyNewer(itemKey, than: latestKey) {
                    candidate = item
                    candidateKey = itemKey
                } else {
                    candidate = latest
                    candidateKey = latestKey
                }
            } else {
                candidate = item
                candidateKey = itemKey
            }

            if let existing = mergedByID[candidate.id] {
                if !TimestampSortKey.isStrictlyNewer(existing.key, than: candidateKey) {
                    mergedByID[candidate.id] = (candidate, candidateKey)
                }
            } else {
                mergedByID[candidate.id] = (candidate, candidateKey)
            }
        }
        for batch in workspaceItems {
            for item in batch { accept(item) }
        }
        for item in needsMeItems { accept(item) }
        for item in ungroupedItems { accept(item) }
        return mergedByID.values.sorted { lhs, rhs in
            if TimestampSortKey.isStrictlyNewer(lhs.key, than: rhs.key) { return true }
            if TimestampSortKey.isStrictlyNewer(rhs.key, than: lhs.key) { return false }
            if lhs.item.seq != rhs.item.seq { return lhs.item.seq > rhs.item.seq }
            return lhs.item.id < rhs.item.id
        }.map(\.item)
    }

    public static func filter(
        _ items: [WorkItem],
        by filter: WorkItemFilter,
        workspaceJid: String? = nil,
        query: String = "",
        workspaceNamesByJid: [String: String] = [:]
    ) -> [WorkItem] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let selectedWorkspace = workspaceJid?.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { item in
            switch filter {
            case .all:
                break
            case .inProgress:
                guard isInProgress(item) else { return false }
            case .needsMe:
                guard needsPerson(item) else { return false }
            case .ended:
                guard isEnded(item) else { return false }
            }

            if let selectedWorkspace, !selectedWorkspace.isEmpty {
                guard item.workspaceJid == selectedWorkspace else { return false }
            }

            if !trimmedQuery.isEmpty {
                let resolvedWorkspaceName = item.workspaceName
                    ?? item.workspaceJid.flatMap { workspaceNamesByJid[$0] }
                let matches = item.title.lowercased().contains(trimmedQuery)
                    || (item.summary?.lowercased().contains(trimmedQuery) ?? false)
                    || (item.attention?.lowercased().contains(trimmedQuery) ?? false)
                    || (resolvedWorkspaceName?.lowercased().contains(trimmedQuery) ?? false)
                guard matches else { return false }
            }
            return true
        }
    }

    public static func counts(in items: [WorkItem], workspaceJid: String? = nil) -> WorkItemFilterCounts {
        let selectedWorkspace = workspaceJid?.trimmingCharacters(in: .whitespacesAndNewlines)
        var all = 0
        var inProgress = 0
        var needsMe = 0
        var ended = 0
        for item in items {
            if let selectedWorkspace, !selectedWorkspace.isEmpty, item.workspaceJid != selectedWorkspace {
                continue
            }
            all += 1
            if isEnded(item) {
                ended += 1
            } else if needsPerson(item) {
                needsMe += 1
            } else {
                inProgress += 1
            }
        }
        return WorkItemFilterCounts(all: all, inProgress: inProgress, needsMe: needsMe, ended: ended)
    }

    /// Returns unique workspace JIDs that appear in `items`, ordered by `knownWorkspaces` first then sorted.
    public static func availableWorkspaceJids(
        in items: [WorkItem],
        knownWorkspaces: [WorkspaceGroup]
    ) -> [String] {
        let present = Set(items.compactMap(\.workspaceJid).filter { !$0.isEmpty })
        guard !present.isEmpty else { return [] }
        var ordered: [String] = []
        var seen = Set<String>()
        for ws in knownWorkspaces where present.contains(ws.jid) {
            if seen.insert(ws.jid).inserted {
                ordered.append(ws.jid)
            }
        }
        for jid in present.sorted() where seen.insert(jid).inserted {
            ordered.append(jid)
        }
        return ordered
    }
}
