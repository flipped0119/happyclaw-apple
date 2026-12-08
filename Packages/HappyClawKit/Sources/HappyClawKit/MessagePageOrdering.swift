import Foundation

/// Ordering and cursors for `/api/groups/:jid/messages` pages.
///
/// The server returns pages newest-first. `timestamp` is not unique (IM sources stamp to the
/// second, rows can be re-sequenced), so a strict `before=<timestamp>` cursor skips rows that
/// share the boundary second. `ingest_sequence` is a total order: use it whenever every row
/// carries one, and fall back to timestamps only for servers and caches that predate it.
public enum MessagePageOrdering {
    /// Returns `messages` oldest-first.
    ///
    /// When every row carries `ingest_sequence`, sorts strictly by `ingest_sequence ASC`.
    /// When `ingest_sequence` is absent (legacy server or cache), reverses pages whose first row
    /// is newer than OR shares the same timestamp as the last row (the server returns pages
    /// newest-first, so same-second rows like Telegram bursts must be reversed to oldest-first).
    public static func chronological(_ messages: [ChatMessage]) -> [ChatMessage] {
        guard messages.count >= 2 else { return messages }
        if messages.allSatisfy({ $0.ingestSequence != nil }) {
            return messages.sorted { ($0.ingestSequence ?? 0) < ($1.ingestSequence ?? 0) }
        }
        if let first = messages.first, let last = messages.last, first.timestamp >= last.timestamp {
            return messages.reversed()
        }
        return messages
    }

    /// The `beforeSequence` cursor for the page older than `loaded` (oldest-first): the lowest
    /// sequence among the leading rows that carry one. `nil` when the oldest row has none (an
    /// optimistic row or an old cache entry); the caller then falls back to its timestamp.
    public static func olderPageCursor(_ loaded: [ChatMessage]) -> Int? {
        loaded.prefix { $0.ingestSequence != nil }.compactMap(\.ingestSequence).min()
    }
}
