import Foundation
import HappyClawKit

/// Thread-safe cache of ISO-8601 session timestamps so list sorting, grouping, and time labels
/// never allocate `ISO8601DateFormatter` instances or re-parse the same timestamps per scroll frame.
/// Evicts the oldest half in batches rather than clearing everything at once to avoid hit-rate cliffs.
public final class SessionTimestampCache: @unchecked Sendable {
    public static let shared = SessionTimestampCache()

    private let lock = NSLock()
    private var entries: [String: TimeInterval] = [:]
    private var insertionOrder: [String] = []
    private let parser = SessionOrdering.TimestampParser()
    private static let maxEntries = 4096

    public init() {}

    public func parse(_ raw: String) -> TimeInterval {
        guard !raw.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        if let cached = entries[raw] {
            return cached
        }
        let value = parser.parse(raw)
        if entries.count >= Self.maxEntries {
            let dropCount = insertionOrder.count / 2
            for key in insertionOrder.prefix(dropCount) {
                entries.removeValue(forKey: key)
            }
            insertionOrder.removeFirst(dropCount)
        }
        entries[raw] = value
        insertionOrder.append(raw)
        return value
    }

    /// Activity instant mirroring `SessionOrdering.Order.time(of:)`:
    /// `createdAt` for spawn sessions, `lastActiveAt ?? createdAt` for conversations.
    public func time(of session: SessionInfo) -> TimeInterval {
        if session.kind == "spawn" { return parse(session.createdAt) }
        return parse(session.lastActiveAt ?? session.createdAt)
    }
}

/// Pure, precomputed day/week/year boundaries and compact row time labels for the conversation list.
///
/// Compute `Boundaries` once per feed build instead of touching `Calendar` inside each row view:
/// - Today: `HH:mm`
/// - Yesterday: `昨天`
/// - Within 7 days: `周日` … `周六`
/// - Earlier (same year): `M月d日`
/// - Earlier (previous years): `yyyy/M/d`
public enum SessionTimeDisplay {
    private static let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    public struct Boundaries: Equatable, Sendable {
        public let startOfToday: TimeInterval
        public let startOfYesterday: TimeInterval
        public let startOfSevenDays: TimeInterval
        public let currentYear: Int
        /// Instant the boundaries were computed for; relative labels count back from it.
        public let now: TimeInterval

        public init(now: Date, calendar: Calendar = .current) {
            self.now = now.timeIntervalSince1970
            let todayStart = calendar.startOfDay(for: now)
            self.startOfToday = todayStart.timeIntervalSince1970
            self.startOfYesterday = (calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart).timeIntervalSince1970
            self.startOfSevenDays = (calendar.date(byAdding: .day, value: -7, to: todayStart) ?? todayStart).timeIntervalSince1970
            self.currentYear = calendar.component(.year, from: now)
        }
    }

    public static func bucket(timestamp: TimeInterval, boundaries: Boundaries) -> SessionFeedGrouping.Bucket {
        guard timestamp > 0 else { return .earlier }
        if timestamp >= boundaries.startOfToday { return .today }
        if timestamp >= boundaries.startOfYesterday { return .yesterday }
        if timestamp >= boundaries.startOfSevenDays { return .lastSevenDays }
        return .earlier
    }

    public static func format(
        timestamp: TimeInterval,
        boundaries: Boundaries,
        calendar: Calendar = .current
    ) -> String? {
        guard timestamp > 0 else { return nil }
        let date = Date(timeIntervalSince1970: timestamp)
        if timestamp >= boundaries.startOfToday {
            let comps = calendar.dateComponents([.hour, .minute], from: date)
            guard let h = comps.hour, let m = comps.minute else { return nil }
            return String(format: "%02d:%02d", h, m)
        }
        if timestamp >= boundaries.startOfYesterday {
            return "昨天"
        }
        if timestamp >= boundaries.startOfSevenDays {
            let weekday = calendar.component(.weekday, from: date)
            let index = weekday - 1
            if weekdays.indices.contains(index) {
                return weekdays[index]
            }
        }
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = comps.year, let month = comps.month, let day = comps.day else { return nil }
        if year == boundaries.currentYear {
            return "\(month)月\(day)日"
        }
        return "\(year)/\(month)/\(day)"
    }

    /// Relative row label for the card list: `刚刚`, `N 分钟前`, `N 小时前` (today), `昨天`,
    /// `N 天前` (within 7 days), then the absolute date (`M月d日` / `yyyy/M/d`).
    /// Future timestamps (clock skew) read as `刚刚`.
    public static func relativeFormat(
        timestamp: TimeInterval,
        boundaries: Boundaries,
        calendar: Calendar = .current
    ) -> String? {
        guard timestamp > 0 else { return nil }
        let elapsed = boundaries.now - timestamp
        if elapsed < 60 { return "刚刚" }
        if timestamp >= boundaries.startOfToday {
            if elapsed < 3600 { return "\(Int(elapsed / 60)) 分钟前" }
            return "\(Int(elapsed / 3600)) 小时前"
        }
        if timestamp >= boundaries.startOfYesterday { return "昨天" }
        if timestamp >= boundaries.startOfSevenDays {
            let days = calendar.dateComponents(
                [.day],
                from: calendar.startOfDay(for: Date(timeIntervalSince1970: timestamp)),
                to: Date(timeIntervalSince1970: boundaries.startOfToday)
            ).day ?? 2
            return "\(max(days, 2)) 天前"
        }
        let comps = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: timestamp))
        guard let year = comps.year, let month = comps.month, let day = comps.day else { return nil }
        if year == boundaries.currentYear { return "\(month)月\(day)日" }
        return "\(year)/\(month)/\(day)"
    }
}
