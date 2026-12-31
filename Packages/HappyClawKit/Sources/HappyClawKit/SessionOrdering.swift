import Foundation

/// Mirrors HappyClaw's session list order (`src/session-order.ts` plus the sessions route):
/// conversation sessions first (pinned first, then by most recent activity `lastActiveAt ?? createdAt`),
/// then `/sw` spawn sessions newest-created first (the server lists them by `created_at DESC`,
/// ignoring pins and activity); IDs break ties deterministically.
/// Pages are cut in this order, so paging code must compare rows with it.
public enum SessionOrdering {
    /// Parses each timestamp once per sort (two formatters per call, not per comparison):
    /// sorting is on the session list and merge paths, where the old per-comparison
    /// formatter allocation dominated.
    public static func sort(_ sessions: [SessionInfo]) -> [SessionInfo] {
        guard sessions.count > 1 else { return sessions }
        let order = Order()
        let keyed = sessions.map { (session: $0, time: order.time(of: $0)) }
        return keyed.sorted { lhs, rhs in
            Order.precedes(lhs.session, lhs.time, rhs.session, rhs.time)
        }.map(\.session)
    }

    /// The server order as a comparator, for code that compares a few rows instead of sorting
    /// (e.g. the paging frontier). Create one per pass: it owns the timestamp formatters.
    public struct Order {
        private let parser = TimestampParser()

        public init() {}

        /// Instant used for ordering: `lastActiveAt ?? createdAt` for conversations, `createdAt`
        /// for spawn sessions; unparsable values are 0.
        public func time(of session: SessionInfo) -> TimeInterval {
            if session.kind == "spawn" { return parser.parse(session.createdAt) }
            return parser.parse(session.lastActiveAt ?? session.createdAt)
        }

        public func precedes(_ lhs: SessionInfo, _ rhs: SessionInfo) -> Bool {
            Self.precedes(lhs, time(of: lhs), rhs, time(of: rhs))
        }

        public static func precedes(
            _ lhs: SessionInfo, _ lhsTime: TimeInterval,
            _ rhs: SessionInfo, _ rhsTime: TimeInterval
        ) -> Bool {
            let lhsSpawn = lhs.kind == "spawn"
            if lhsSpawn != (rhs.kind == "spawn") {
                return !lhsSpawn
            }
            if !lhsSpawn, lhs.isPinned != rhs.isPinned {
                return lhs.isPinned
            }
            if lhsTime != rhsTime {
                return lhsTime > rhsTime
            }
            return lhs.id < rhs.id
        }
    }

    /// Reusable ISO-8601 timestamp parser backed by lock-protected static formatters
    /// (zero per-call formatter allocation, safe under concurrent calls).
    public struct TimestampParser: Sendable {
        public init() {}

        public func parse(_ value: String) -> TimeInterval {
            HCKitISO8601.date(from: value)?.timeIntervalSince1970 ?? 0
        }
    }
}

/// Thread-safe shared ISO-8601 parser for `HappyClawKit` hot paths (`SessionOrdering`, `TurnTraceData`).
/// Guarded by `NSLock` so concurrent calls never race on Foundation formatter internals.
enum HCKitISO8601 {
    private static let lock = NSLock()
    private nonisolated(unsafe) static let withFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private nonisolated(unsafe) static let plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func date(from value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        return lock.withLock {
            withFractional.date(from: value) ?? plain.date(from: value)
        }
    }
}
