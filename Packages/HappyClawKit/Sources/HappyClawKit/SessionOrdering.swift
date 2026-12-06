import Foundation

/// Mirrors HappyClaw's `shared/session-order.ts`:
/// pinned sessions first, then by most recent activity (`lastActiveAt ?? createdAt`),
/// with deterministic ID tie-breaking.
public enum SessionOrdering {
    /// Parses each timestamp once per sort (two formatters per call, not per comparison):
    /// sorting is on the session list and merge paths, where the old per-comparison
    /// formatter allocation dominated.
    public static func sort(_ sessions: [SessionInfo]) -> [SessionInfo] {
        guard sessions.count > 1 else { return sessions }
        let parser = TimestampParser()
        let keyed = sessions.map { (session: $0, time: parser.parse($0.lastActiveAt ?? $0.createdAt)) }
        return keyed.sorted { lhs, rhs in
            if lhs.session.isPinned != rhs.session.isPinned {
                return lhs.session.isPinned && !rhs.session.isPinned
            }
            if lhs.time != rhs.time {
                return lhs.time > rhs.time
            }
            return lhs.session.id < rhs.session.id
        }.map(\.session)
    }

    private struct TimestampParser {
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
