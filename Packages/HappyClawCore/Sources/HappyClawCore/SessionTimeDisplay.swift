import Foundation
import HappyClawKit

/// Thread-safe cache of ISO-8601 session timestamps so list sorting, grouping, and time labels
/// never allocate `ISO8601DateFormatter` instances or re-parse the same timestamps per scroll frame.
public final class SessionTimestampCache: @unchecked Sendable {
    public static let shared = SessionTimestampCache()

    private let lock = NSLock()
    private var entries: [String: TimeInterval] = [:]
    private let withFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let maxEntries = 2048

    public init() {}

    public func parse(_ raw: String) -> TimeInterval {
        guard !raw.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        if let cached = entries[raw] {
            return cached
        }
        let value: TimeInterval
        if let date = withFractional.date(from: raw) {
            value = date.timeIntervalSince1970
        } else {
            value = plain.date(from: raw)?.timeIntervalSince1970 ?? 0
        }
        if entries.count >= Self.maxEntries {
            entries.removeAll(keepingCapacity: true)
        }
        entries[raw] = value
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

        public init(now: Date, calendar: Calendar = .current) {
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
}
