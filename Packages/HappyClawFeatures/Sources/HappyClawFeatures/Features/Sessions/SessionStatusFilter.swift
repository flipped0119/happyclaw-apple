import Foundation
import HappyClawCore
import HappyClawKit

/// Status chips above the conversation list. Built only from data the list already has:
/// live runner/stream state, unread marks and the server status of each loaded row.
public enum SessionStatusFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case unreadDone
    case running
    case waiting
    case failed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "全部"
        case .unreadDone: return "完成未看"
        case .running: return "运行中"
        case .waiting: return "等待"
        case .failed: return "出错"
        }
    }

    public var accessibilityId: String { "chat-list-filter-\(rawValue)" }

    /// Category of a row with the given live status; `nil` means it only counts toward 全部.
    static func category(status: SessionRowTrailingStatus?, isUnread: Bool) -> SessionStatusFilter? {
        switch status {
        case .running?, .stopping?: return .running
        case .waitingAnswer?, .usageLimitWait?: return .waiting
        case .failed?: return .failed
        case nil: return isUnread ? .unreadDone : nil
        }
    }
}

/// Per-chip counts over the loaded rows in scope.
public struct SessionStatusCounts: Equatable, Sendable {
    public private(set) var values: [SessionStatusFilter: Int] = [:]

    public init() {}

    public subscript(_ filter: SessionStatusFilter) -> Int { values[filter] ?? 0 }

    mutating func add(_ category: SessionStatusFilter?) {
        values[.all, default: 0] += 1
        if let category { values[category, default: 0] += 1 }
    }
}

extension SessionRowLiveInput {
    func statusCategory(for row: SessionFeed.Row) -> SessionStatusFilter? {
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: row.workspaceJid, sessionId: row.session.id)
        return SessionStatusFilter.category(
            status: trailingStatus(for: row, runtimeKey: runtimeKey),
            isUnread: unreadKeys.contains(runtimeKey)
        )
    }

    func statusCounts(for rows: [SessionFeed.Row]) -> SessionStatusCounts {
        var counts = SessionStatusCounts()
        for row in rows { counts.add(statusCategory(for: row)) }
        return counts
    }
}

extension SessionFeedGrouping.Section {
    /// The section with its automation group lines dropped (their runs stay as rows);
    /// `nil` when nothing is left.
    func removingAutomationGroupRows() -> SessionFeedGrouping.Section? {
        let kept = entries.filter {
            if case .row = $0 { return true }
            return false
        }
        return kept.isEmpty ? nil : SessionFeedGrouping.Section(bucket: bucket, entries: kept)
    }
}

@MainActor
extension SessionFeedModel {
    static let allAutomationGroupIds = Set(
        SessionFeedGrouping.Bucket.allCases.map { SessionFeedGrouping.AutomationGroup.id(for: $0) }
    )

    func setStatusCounts(_ counts: SessionStatusCounts) {
        if counts != statusCounts { statusCounts = counts }
    }
}

extension SessionStatusFilter {
    static let platformShowsTooltips = HCPlatformTraits.showsTooltips

    /// Caption under the filter chips. The "counts only cover loaded sessions" caveat was noise on
    /// every platform (round 3), so only the "still loading" note for a narrowed filter remains.
    static func partialCountsNote(isPartial: Bool, filter: SessionStatusFilter, showsTooltips: Bool) -> String? {
        guard isPartial, filter != .all else { return nil }
        return "正在加载更多对话，结果暂不完整"
    }

    /// Chips worth showing: 全部 plus every status with at least one loaded row; the selected chip
    /// always stays so the user can see what is applied. Empty when nothing but 全部 would show.
    static func visibleChips(counts: SessionStatusCounts, selected: SessionStatusFilter) -> [SessionStatusFilter] {
        let chips = allCases.filter { $0 == .all || $0 == selected || counts[$0] > 0 }
        return chips == [.all] ? [] : chips
    }
}
