import Foundation
import HappyClawKit

/// Time sections of the conversation list and folding of automation runs.
public enum SessionFeedGrouping {
    public enum Bucket: Int, CaseIterable, Comparable, Sendable {
        /// Pinned conversations of one workspace (only when sections pin, see `sections`).
        case pinned
        case today
        case yesterday
        case lastSevenDays
        case earlier

        public var title: String {
            switch self {
            case .pinned: return "置顶"
            case .today: return "今天"
            case .yesterday: return "昨天"
            case .lastSevenDays: return "7 天内"
            case .earlier: return "更早"
            }
        }

        public static func < (lhs: Bucket, rhs: Bucket) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// Two or more automation runs of one workspace in one time section.
    public struct AutomationGroup: Identifiable, Hashable, Sendable {
        public let workspaceJid: String
        public let bucket: Bucket
        /// Runs in list order (newest first).
        public let rows: [SessionFeed.Row]

        public var id: String { "automation::\(workspaceJid)::\(bucket.rawValue)" }
        public var failedCount: Int { rows.count(where: { $0.session.status == "error" }) }
        public var runningCount: Int { rows.count(where: { $0.session.isRunning }) }
        public var latest: SessionFeed.Row? { rows.first }
    }

    public enum Entry: Identifiable, Hashable, Sendable {
        case row(SessionFeed.Row)
        /// Group header; when `expanded`, its runs follow as `.row` entries.
        case automationGroup(AutomationGroup, expanded: Bool)

        public var id: String {
            switch self {
            case .row(let row): return row.id
            case .automationGroup(let group, _): return group.id
            }
        }
    }

    public struct Section: Identifiable, Hashable, Sendable {
        public let bucket: Bucket
        public let entries: [Entry]
        public var id: Bucket { bucket }
    }

    /// Section of one session relative to `now` in `calendar`'s time zone.
    /// Spawn sessions use their creation time, conversations their last activity.
    public static func bucket(
        of session: SessionInfo,
        now: Date,
        calendar: Calendar,
        order: SessionOrdering.Order = SessionOrdering.Order()
    ) -> Bucket {
        let time = order.time(of: session)
        guard time > 0 else { return .earlier }
        let date = Date(timeIntervalSince1970: time)
        let startOfToday = calendar.startOfDay(for: now)
        if date >= startOfToday { return .today }
        if let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday),
           date >= startOfYesterday {
            return .yesterday
        }
        if let startOfWeek = calendar.date(byAdding: .day, value: -7, to: startOfToday), date >= startOfWeek {
            return .lastSevenDays
        }
        return .earlier
    }

    /// Splits ordered rows into time sections and folds automation runs.
    ///
    /// - `pinnedSection`: pinned conversations go to a leading "置顶" section (one workspace's list);
    ///   otherwise they fall into their time section.
    /// - Automation runs of one workspace in one section become one group placed where its newest run
    ///   is; a single run stays a plain row. Pinned runs are never folded.
    /// - Rows keep their order inside each section; sections follow `Bucket` order.
    public static func sections(
        _ rows: [SessionFeed.Row],
        now: Date,
        calendar: Calendar = .current,
        pinnedSection: Bool,
        expandedGroupIds: Set<String> = []
    ) -> [Section] {
        let order = SessionOrdering.Order()
        var rowsByBucket: [Bucket: [SessionFeed.Row]] = [:]
        for row in rows {
            let bucket: Bucket
            if pinnedSection, row.session.isPinned, row.session.kind != "spawn" {
                bucket = .pinned
            } else {
                bucket = Self.bucket(of: row.session, now: now, calendar: calendar, order: order)
            }
            rowsByBucket[bucket, default: []].append(row)
        }
        return Bucket.allCases.compactMap { bucket in
            guard let bucketRows = rowsByBucket[bucket], !bucketRows.isEmpty else { return nil }
            return Section(bucket: bucket, entries: entries(bucketRows, bucket: bucket, expanded: expandedGroupIds))
        }
    }

    private static func entries(_ rows: [SessionFeed.Row], bucket: Bucket, expanded: Set<String>) -> [Entry] {
        var runsByWorkspace: [String: [SessionFeed.Row]] = [:]
        for row in rows where isFoldable(row) {
            runsByWorkspace[row.workspaceJid, default: []].append(row)
        }
        var emitted = Set<String>()
        var result: [Entry] = []
        for row in rows {
            guard isFoldable(row), let runs = runsByWorkspace[row.workspaceJid], runs.count > 1 else {
                result.append(.row(row))
                continue
            }
            guard emitted.insert(row.workspaceJid).inserted else { continue }
            let group = AutomationGroup(workspaceJid: row.workspaceJid, bucket: bucket, rows: runs)
            let isExpanded = expanded.contains(group.id)
            result.append(.automationGroup(group, expanded: isExpanded))
            if isExpanded {
                result.append(contentsOf: runs.map(Entry.row))
            }
        }
        return result
    }

    private static func isFoldable(_ row: SessionFeed.Row) -> Bool {
        SessionFeedVisibility.isAutomationRun(row.session) && !row.session.isPinned
    }
}
