import Foundation

/// Mirrors HappyClaw's session list order (`src/session-order.ts` plus the sessions route):
/// conversation sessions before `/sw` spawn sessions; within each, pinned sessions first,
/// then by most recent activity (`lastActiveAt ?? createdAt`), with deterministic ID tie-breaking.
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

        /// Activity instant used for ordering (`lastActiveAt ?? createdAt`); unparsable values are 0.
        public func time(of session: SessionInfo) -> TimeInterval {
            parser.parse(session.lastActiveAt ?? session.createdAt)
        }

        public func precedes(_ lhs: SessionInfo, _ rhs: SessionInfo) -> Bool {
            Self.precedes(lhs, time(of: lhs), rhs, time(of: rhs))
        }

        fileprivate static func precedes(
            _ lhs: SessionInfo, _ lhsTime: TimeInterval,
            _ rhs: SessionInfo, _ rhsTime: TimeInterval
        ) -> Bool {
            let lhsSpawn = lhs.kind == "spawn"
            if lhsSpawn != (rhs.kind == "spawn") {
                return !lhsSpawn
            }
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned
            }
            if lhsTime != rhsTime {
                return lhsTime > rhsTime
            }
            return lhs.id < rhs.id
        }
    }

    fileprivate struct TimestampParser {
        private let withFractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let plain: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()

        func parse(_ value: String) -> TimeInterval {
            if let date = withFractional.date(from: value) {
                return date.timeIntervalSince1970
            }
            return plain.date(from: value)?.timeIntervalSince1970 ?? 0
        }
    }
}
