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
        /// Conversations waiting on your answer, lifted above everything (Hermex). Only the list
        /// view adds it; grouping never produces it. Sorts first despite its raw value.
        case needsYou
        /// User-defined custom sidebar group section; projected after Pinned and before time buckets.
        case customGroup
        /// Locally archived conversations; projected after time buckets so archiving is visible and reversible.
        case archived
        /// Non-waiting automated pipelines, background work-item workers, and `/sw` spawns;
        /// projected after all human conversation time buckets so automation never precedes humans (FLP-516).
        case automated

        public var title: String {
            switch self {
            case .pinned: return "置顶"
            case .today: return "今天"
            case .yesterday: return "昨天"
            case .lastSevenDays: return "7 天内"
            case .earlier: return "更早"
            case .needsYou: return "等你回复"
            case .customGroup: return "自定义分组"
            case .archived: return "已归档"
            case .automated: return "自动与后台"
            }
        }

        public static func < (lhs: Bucket, rhs: Bucket) -> Bool {
            func order(_ b: Bucket) -> Int {
                switch b {
                case .needsYou: return -1
                case .pinned: return 0
                case .customGroup: return 1
                case .today: return 2
                case .yesterday: return 3
                case .lastSevenDays: return 4
                case .earlier: return 5
                case .automated: return 6
                case .archived: return 7
                }
            }
            return order(lhs) < order(rhs)
        }
    }

    /// The automation runs of one time section, folded into one line ("自动化运行 9 次 · 2 次失败").
    public struct AutomationGroup: Identifiable, Hashable, Sendable {
        public let bucket: Bucket
        /// Runs in list order (newest first), from any workspace in scope.
        public let rows: [SessionFeed.Row]

        public init(bucket: Bucket, rows: [SessionFeed.Row]) {
            self.bucket = bucket
            self.rows = rows
        }

        /// Stable per section; pass it in `expandedGroupIds` to expand the group.
        public var id: String { Self.id(for: bucket) }
        public var count: Int { rows.count }
        /// Runs whose server status is `error`.
        public var failedCount: Int { rows.count(where: { $0.serverStatus == .error }) }
        public var runningCount: Int { rows.count(where: { $0.serverStatus == .running }) }
        public var latest: SessionFeed.Row? { rows.first }

        public static func id(for bucket: Bucket) -> String { "automation::\(bucket.rawValue)" }
    }

    public enum Entry: Identifiable, Hashable, Sendable {
        case row(SessionFeed.Row)
        /// Group line; when `expanded`, its runs follow as `.row` entries.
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

        public init(bucket: Bucket, entries: [Entry]) {
            self.bucket = bucket
            self.entries = entries
        }
    }

    /// Section of one session relative to `now` in `calendar`'s time zone. Times are parsed before
    /// comparing; spawn sessions use their creation time, conversations their last activity.
    public static func bucket(
        of session: SessionInfo,
        now: Date,
        calendar: Calendar,
        order: SessionOrdering.Order? = nil
    ) -> Bucket {
        let boundaries = SessionTimeDisplay.Boundaries(now: now, calendar: calendar)
        let time = order?.time(of: session) ?? SessionTimestampCache.shared.time(of: session)
        return SessionTimeDisplay.bucket(timestamp: time, boundaries: boundaries)
    }

    /// Splits ordered rows into time sections and folds automation runs.
    ///
    /// - `pinnedSection`: pinned conversations go to a leading "置顶" section (one workspace's list);
    ///   otherwise they fall into their time section (the cross-workspace list).
    /// - The unpinned automation runs of a section become one group line at the end of that section,
    ///   even a single run; it lists its runs only when its id is in `expandedGroupIds`.
    /// - Rows keep their order inside each section; sections follow `Bucket` order.
    public static func sections(
        _ rows: [SessionFeed.Row],
        now: Date,
        calendar: Calendar = .current,
        pinnedSection: Bool,
        expandedGroupIds: Set<String> = [],
        isUnfoldedRow: ((SessionFeed.Row) -> Bool)? = nil,
        demoteAutomationOnlySections: Bool = false
    ) -> [Section] {
        let boundaries = SessionTimeDisplay.Boundaries(now: now, calendar: calendar)
        var rowsByBucket: [Bucket: [SessionFeed.Row]] = [:]
        for row in rows {
            let bucket: Bucket
            if demoteAutomationOnlySections, HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(row.session) {
                bucket = .automated
            } else if pinnedSection, row.session.isPinned, row.session.kind != "spawn" {
                bucket = .pinned
            } else {
                let ts = row.activityTimestamp > 0 ? row.activityTimestamp : SessionTimestampCache.shared.time(of: row.session)
                bucket = SessionTimeDisplay.bucket(timestamp: ts, boundaries: boundaries)
            }
            rowsByBucket[bucket, default: []].append(row)
        }
        return Bucket.allCases.sorted().compactMap { bucket -> Section? in
            guard let bucketRows = rowsByBucket[bucket], !bucketRows.isEmpty else { return nil }
            return Section(
                bucket: bucket,
                entries: entries(bucketRows, bucket: bucket, expanded: expandedGroupIds, isUnfoldedRow: isUnfoldedRow)
            )
        }
    }

    private static func entries(
        _ rows: [SessionFeed.Row],
        bucket: Bucket,
        expanded: Set<String>,
        isUnfoldedRow: ((SessionFeed.Row) -> Bool)?
    ) -> [Entry] {
        var result: [Entry] = []
        var runs: [SessionFeed.Row] = []
        for row in rows {
            if row.takesOwnLine || isUnfoldedRow?(row) == true {
                result.append(.row(row))
            } else {
                runs.append(row)
            }
        }
        guard !runs.isEmpty else { return result }
        let group = AutomationGroup(bucket: bucket, rows: runs)
        let isExpanded = expanded.contains(group.id)
        result.append(.automationGroup(group, expanded: isExpanded))
        if isExpanded {
            result.append(contentsOf: runs.map(Entry.row))
        }
        return result
    }
}
