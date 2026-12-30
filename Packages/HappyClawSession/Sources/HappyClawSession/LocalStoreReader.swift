import Foundation
import GRDB
import HappyClawKit

/// Module-encapsulated reactive observation stream over `GRDB.AsyncValueObservation` so D10
/// consumers in `HappyClawFeatures` can observe SQLite tables under Swift 6 explicit modules
/// and dynamic framework linkage without importing or linking `GRDB` (RFC-0001 Amendment 2 D10 / #113).
public struct LocalStoreObservation<Element: Sendable>: AsyncSequence, Sendable {
    public struct AsyncIterator: AsyncIteratorProtocol {
        private var base: AsyncThrowingStream<Element, Error>.AsyncIterator

        fileprivate init(_ base: AsyncThrowingStream<Element, Error>.AsyncIterator) {
            self.base = base
        }

        public mutating func next() async throws -> Element? {
            try await base.next()
        }
    }

    private let makeStream: @Sendable () -> AsyncThrowingStream<Element, Error>

    fileprivate init(_ observation: GRDB.AsyncValueObservation<Element>) {
        self.makeStream = {
            AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        for try await value in observation {
                            continuation.yield(value)
                        }
                        continuation.finish()
                    } catch is CancellationError {
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in
                    task.cancel()
                }
            }
        }
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(makeStream().makeAsyncIterator())
    }
}

/// Read-only facade over an account's SQLite `LocalStore` (RFC-0001 Amendment 1 §5.3 & Amendment 2 D10 / #113).
///
/// Feature targets and SwiftUI views receive only `LocalStoreReader` and consume reactive updates
/// through `LocalStoreObservation` (backed by `GRDB.AsyncValueObservation`, without introducing
/// `GRDBQuery`). They never obtain `DatabaseWriter` or `LocalStoreWriter`.
public final class LocalStoreReader: Sendable {
    /// Internal GRDB reader. The concrete `DatabasePool`/`DatabaseQueue` also conforms to
    /// `DatabaseWriter`, but it is intentionally NOT vended as a public property: external modules
    /// (Feature targets cannot even `import GRDB` per the N2 guard) must reach writes only through
    /// `LocalStore.writer` (the single `EventRouter` writer). Tests in this module use `@testable`.
    let databaseReader: any DatabaseReader

    public init(databaseReader: any DatabaseReader) {
        self.databaseReader = databaseReader
    }

    /// Sanctioned one-shot read path for callers that need raw GRDB access (e.g. GRDBQuery-free
    /// queries or `EXPLAIN QUERY PLAN` assertions). The closure runs on GRDB's read queue and
    /// cannot obtain a `DatabaseWriter` from `Database`.
    public func read<T: Sendable>(_ block: @Sendable (Database) throws -> T) async throws -> T {
        try await databaseReader.read(block)
    }

    // MARK: - Async One-Shot Queries

    /// Fetches sessions ordered identically to `HappyClawKit.SessionOrdering`
    /// (conversations first, pinned before unpinned, newest activity first, spawn sessions after).
    public func fetchSessions(workspaceJid: String? = nil) async throws -> [LocalSessionRow] {
        try await databaseReader.read { db in
            try Self.fetchSessions(in: db, workspaceJid: workspaceJid)
        }
    }

    /// Default tail window size for `observeMessages` so long threads do not decode full
    /// history on every write; pass `limit: nil` explicitly when observing every row.
    public static let defaultObservedMessageLimit: Int = 200

    /// Fetches persisted messages for `sessionKey` in ascending display order:
    /// sequenced rows (`ingest_sequence IS NOT NULL`) ordered by `ingest_sequence ASC`,
    /// followed by unsequenced rows (`ingest_sequence IS NULL`, e.g. live WS frames prior to
    /// REST reconciliation) ordered by `timestamp ASC, server_message_id ASC`.
    /// Because unsequenced live rows sit at the tail, `fetchMessages(limit:)` treats them as
    /// newest until REST reconcile backfills their `ingest_sequence`.
    ///
    /// - Parameters:
    ///   - sessionKey: Canonical `SessionAddress.runtimeJid`.
    ///   - limit: Optional maximum number of rows. When set without `beforeSequence`, returns the
    ///     newest `limit` messages in ascending order; with `beforeSequence`, returns the newest
    ///     `limit` sequenced messages strictly before `beforeSequence` in ascending order.
    ///   - beforeSequence: Optional exclusive upper bound on `ingest_sequence` for hole-filling pagination.
    public func fetchMessages(
        sessionKey: String,
        limit: Int? = nil,
        beforeSequence: Int? = nil
    ) async throws -> [ChatMessage] {
        try await databaseReader.read { db in
            try Self.fetchMessages(
                in: db,
                sessionKey: sessionKey,
                limit: limit,
                beforeSequence: beforeSequence
            )
        }
    }

    public func fetchCoverage(sessionKey: String) async throws -> [LocalCoverageInterval] {
        try await databaseReader.read { db in
            try Self.fetchCoverage(in: db, sessionKey: sessionKey)
        }
    }

    public func fetchGaps(sessionKey: String) async throws -> [LocalCoverageGap] {
        let intervals = try await fetchCoverage(sessionKey: sessionKey)
        return LocalCoverageInterval.gaps(in: intervals)
    }

    public func fetchOutbox(sessionKey: String? = nil) async throws -> [LocalOutboxEntry] {
        try await databaseReader.read { db in
            try Self.fetchOutbox(in: db, sessionKey: sessionKey)
        }
    }

    public func pendingOutboxCount() async throws -> Int {
        try await databaseReader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outbox") ?? 0
        }
    }

    public func fetchReadAnchor(sessionKey: String) async throws -> LocalReadAnchor? {
        try await databaseReader.read { db in
            try Self.fetchReadAnchor(in: db, sessionKey: sessionKey)
        }
    }

    public func fetchAllReadAnchors() async throws -> [String: LocalReadAnchor] {
        try await databaseReader.read { db in
            try Self.fetchAllReadAnchors(in: db)
        }
    }

    public func fetchSyncState() async throws -> LocalSyncState {
        try await databaseReader.read { db in
            try Self.fetchSyncState(in: db)
        }
    }

    public func fetchAccountUserId() async throws -> String? {
        try await databaseReader.read { db in
            try Self.metaValue(for: .accountUserId, in: db)
        }
    }

    /// Only an empty account store may acquire an initial owner.
    public func hasAccountContents() async throws -> Bool {
        try await databaseReader.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM outbox)
                    OR EXISTS(SELECT 1 FROM messages)
                    OR EXISTS(SELECT 1 FROM sessions)
                    OR EXISTS(SELECT 1 FROM coverage)
                    OR EXISTS(SELECT 1 FROM read_anchors)
                    OR EXISTS(SELECT 1 FROM meta WHERE key IN
                        ('workspaces_snapshot', 'ws_cursor', 'ws_stream_id', 'last_selected_session_key'))
                """) ?? false
        }
    }

    public func hasCompletedLegacyCacheImport() async throws -> Bool {
        try await databaseReader.read { db in
            try Self.metaValue(for: .hcStateCacheImportedAt, in: db) != nil
        }
    }

    /// Fetches the persisted workspace directory snapshot stored in `meta.workspaces_snapshot`.
    /// Returns an empty array when no snapshot has been written yet.
    public func fetchWorkspaces() async throws -> [WorkspaceGroup] {
        try await databaseReader.read { db in
            try Self.fetchWorkspaces(in: db)
        }
    }

    /// Checks whether a persisted message with `serverMessageId` already exists in `sessionKey`.
    public func messageExists(sessionKey: String, serverMessageId: String) async throws -> Bool {
        try await databaseReader.read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM messages WHERE session_key = ? AND server_message_id = ?)",
                arguments: [sessionKey, serverMessageId]
            ) ?? false
        }
    }

    /// Reads a consistent point-in-time snapshot of all tables in this `LocalStore` so an
    /// ephemeral in-memory store used during an async `user.id` reset can be atomically cut over
    /// into the newly reopened on-disk `LocalStore` without losing in-flight writes.
    func snapshotAllContentsForCutover() async throws -> LocalEventWriteBatch {
        try await databaseReader.read { db in
            let hasWorkspacesSnapshot = try Self.metaValue(for: .workspacesSnapshot, in: db) != nil
            let workspaces = hasWorkspacesSnapshot ? try Self.fetchWorkspaces(in: db) : nil
            let sessions = try Self.fetchSessions(in: db, workspaceJid: nil)
            let outbox = try Self.fetchOutbox(in: db, sessionKey: nil)
            let anchors = try Self.fetchAllReadAnchors(in: db)
            let anchorUpdates: [String: LocalReadAnchor?] = anchors.reduce(into: [:]) { acc, pair in
                acc[pair.key] = pair.value
            }
            let syncState = try Self.fetchSyncState(in: db)
            let cursorUpdate: LocalCursorUpdate? =
                (syncState.cursor != nil || syncState.streamId != nil)
                ? LocalCursorUpdate(cursor: syncState.cursor, streamId: syncState.streamId)
                : nil
            let selectionUpdate: LocalSelectionUpdate? =
                syncState.lastSelectedSessionKey.map { LocalSelectionUpdate(sessionKey: $0) }

            let messageSessionKeys = try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT session_key FROM messages
                    UNION
                    SELECT DISTINCT session_key FROM coverage
                    ORDER BY 1 ASC
                    """
            )
            var messageBatches: [LocalMessageUpsert] = []
            for sessionKey in messageSessionKeys {
                let messages = try Self.fetchMessages(
                    in: db,
                    sessionKey: sessionKey,
                    limit: nil,
                    beforeSequence: nil
                )
                let intervals = try Self.fetchCoverage(in: db, sessionKey: sessionKey)
                if !messages.isEmpty || intervals.first != nil {
                    messageBatches.append(
                        LocalMessageUpsert(
                            sessionKey: sessionKey,
                            messages: messages,
                            coveredRange: intervals.first,
                            replaceAll: false
                        )
                    )
                }
                for extraInterval in intervals.dropFirst() {
                    messageBatches.append(
                        LocalMessageUpsert(
                            sessionKey: sessionKey,
                            messages: [],
                            coveredRange: extraInterval,
                            replaceAll: false
                        )
                    )
                }
            }

            var snapshot = LocalEventWriteBatch(
                upsertedSessions: sessions,
                workspacesSnapshotUpdate: workspaces,
                messageBatches: messageBatches,
                enqueuedOutbox: outbox,
                readAnchorUpdates: anchorUpdates,
                cursorUpdate: cursorUpdate,
                lastSelectedSessionKeyUpdate: selectionUpdate
            )
            snapshot.cutoverAccountUserId = try Self.metaValue(for: .accountUserId, in: db)
            return snapshot
        }
    }

    // MARK: - Reactive GRDB ValueObservation Streams (Multi-Window Read Path)

    public func observeSessions(workspaceJid: String? = nil) -> LocalStoreObservation<[LocalSessionRow]> {
        LocalStoreObservation(
            ValueObservation
                .trackingConstantRegion { db in
                    try Self.fetchSessions(in: db, workspaceJid: workspaceJid)
                }
                .removeDuplicates()
                .values(in: databaseReader)
        )
    }

    /// Observes only rows belonging to `sessionKey`: the tracked database region is scoped to
    /// `messages.session_key = ?`, so a write to another session does not re-run this fetch
    /// (important when several chat windows are open simultaneously).
    public func observeMessages(
        sessionKey: String,
        limit: Int? = LocalStoreReader.defaultObservedMessageLimit
    ) -> LocalStoreObservation<[ChatMessage]> {
        let region = SQLRequest<Row>(
            sql: "SELECT server_message_id FROM messages WHERE session_key = ?",
            arguments: [sessionKey]
        )
        return LocalStoreObservation(
            ValueObservation
                .tracking(regions: [region]) { db in
                    try Self.fetchMessages(in: db, sessionKey: sessionKey, limit: limit, beforeSequence: nil)
                }
                .removeDuplicates()
                .values(in: databaseReader)
        )
    }

    public func observeOutbox(sessionKey: String? = nil) -> LocalStoreObservation<[LocalOutboxEntry]> {
        LocalStoreObservation(
            ValueObservation
                .trackingConstantRegion { db in
                    try Self.fetchOutbox(in: db, sessionKey: sessionKey)
                }
                .removeDuplicates()
                .values(in: databaseReader)
        )
    }

    public func observeReadAnchor(sessionKey: String) -> LocalStoreObservation<LocalReadAnchor?> {
        LocalStoreObservation(
            ValueObservation
                .trackingConstantRegion { db in
                    try Self.fetchReadAnchor(in: db, sessionKey: sessionKey)
                }
                .removeDuplicates()
                .values(in: databaseReader)
        )
    }

    public func observeSyncState() -> LocalStoreObservation<LocalSyncState> {
        LocalStoreObservation(
            ValueObservation
                .trackingConstantRegion { db in
                    try Self.fetchSyncState(in: db)
                }
                .removeDuplicates()
                .values(in: databaseReader)
        )
    }

    // MARK: - Synchronous Database Helpers (Reusable by GRDBQuery ValueObservationQueryable)

    public static func fetchSessions(in db: Database, workspaceJid: String? = nil) throws -> [LocalSessionRow] {
        let rows: [Row]
        if let workspaceJid {
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT session_key, workspace_jid, payload_json, updated_at
                    FROM sessions
                    WHERE workspace_jid = ?
                    ORDER BY is_spawn ASC, is_pinned DESC, sort_timestamp DESC, session_id ASC
                    """,
                arguments: [workspaceJid]
            )
        } else {
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT session_key, workspace_jid, payload_json, updated_at
                    FROM sessions
                    ORDER BY is_spawn ASC, is_pinned DESC, sort_timestamp DESC, session_id ASC
                    """
            )
        }

        let decoder = makeDecoder()
        return try rows.map { row in
            guard let sessionKey: String = row["session_key"],
                  let workspace: String = row["workspace_jid"],
                  let data: Data = row["payload_json"],
                  let updatedAt: Double = row["updated_at"]
            else {
                throw LocalStoreError.corruptedPayload(
                    table: "sessions",
                    key: (row["session_key"] as String?) ?? "<missing>"
                )
            }
            let session = try decoder.decode(SessionInfo.self, from: data)
            return LocalSessionRow(
                sessionKey: sessionKey,
                workspaceJid: workspace,
                session: session,
                updatedAt: Date(timeIntervalSince1970: updatedAt)
            )
        }
    }

    public static func fetchMessages(
        in db: Database,
        sessionKey: String,
        limit: Int? = nil,
        beforeSequence: Int? = nil
    ) throws -> [ChatMessage] {
        if let limit, limit <= 0 {
            return []
        }

        let rows: [Row]
        let needsReverse: Bool

        if let beforeSequence {
            if let limit {
                rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT server_message_id, payload_json
                        FROM messages
                        WHERE session_key = ? AND ingest_sequence IS NOT NULL AND ingest_sequence < ?
                        ORDER BY ingest_sequence DESC, server_message_id DESC
                        LIMIT ?
                        """,
                    arguments: [sessionKey, beforeSequence, limit]
                )
                needsReverse = true
            } else {
                rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT server_message_id, payload_json
                        FROM messages
                        WHERE session_key = ? AND ingest_sequence IS NOT NULL AND ingest_sequence < ?
                        ORDER BY ingest_sequence ASC, server_message_id ASC
                        """,
                    arguments: [sessionKey, beforeSequence]
                )
                needsReverse = false
            }
        } else if let limit {
            // Index-friendly tail window: `display_rank` is a stored non-nullable column backed by
            // idx_messages_session_rank (sequenced rows = ingest_sequence; unsequenced live rows = Int.max).
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT server_message_id, payload_json
                    FROM messages
                    WHERE session_key = ?
                    ORDER BY display_rank DESC, timestamp DESC, server_message_id DESC
                    LIMIT ?
                    """,
                arguments: [sessionKey, limit]
            )
            needsReverse = true
        } else {
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT server_message_id, payload_json
                    FROM messages
                    WHERE session_key = ?
                    ORDER BY display_rank ASC, timestamp ASC, server_message_id ASC
                    """,
                arguments: [sessionKey]
            )
            needsReverse = false
        }

        let decoder = makeDecoder()
        let decoded: [ChatMessage] = try rows.map { row in
            guard let data: Data = row["payload_json"] else {
                throw LocalStoreError.corruptedPayload(
                    table: "messages",
                    key: (row["server_message_id"] as String?) ?? "<missing>"
                )
            }
            return try decoder.decode(ChatMessage.self, from: data)
        }
        return needsReverse ? decoded.reversed() : decoded
    }

    public static func fetchCoverage(in db: Database, sessionKey: String) throws -> [LocalCoverageInterval] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT from_seq, to_seq
                FROM coverage
                WHERE session_key = ?
                ORDER BY from_seq ASC
                """,
            arguments: [sessionKey]
        )
        return try rows.map { row in
            guard let fromSeq: Int = row["from_seq"], let toSeq: Int = row["to_seq"] else {
                throw LocalStoreError.corruptedPayload(table: "coverage", key: sessionKey)
            }
            return try LocalCoverageInterval(fromSeq: fromSeq, toSeq: toSeq)
        }
    }

    public static func fetchOutbox(in db: Database, sessionKey: String? = nil) throws -> [LocalOutboxEntry] {
        let rows: [Row]
        if let sessionKey {
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT client_message_id, payload_json
                    FROM outbox
                    WHERE session_key = ?
                    ORDER BY created_at ASC, client_message_id ASC
                    """,
                arguments: [sessionKey]
            )
        } else {
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT client_message_id, payload_json
                    FROM outbox
                    ORDER BY created_at ASC, client_message_id ASC
                    """
            )
        }
        let decoder = makeDecoder()
        return try rows.map { row in
            guard let data: Data = row["payload_json"] else {
                throw LocalStoreError.corruptedPayload(
                    table: "outbox",
                    key: (row["client_message_id"] as String?) ?? "<missing>"
                )
            }
            return try decoder.decode(LocalOutboxEntry.self, from: data)
        }
    }

    public static func fetchOutboxEntry(in db: Database, clientMessageId: String) throws -> LocalOutboxEntry? {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT client_message_id, payload_json FROM outbox WHERE client_message_id = ?",
            arguments: [clientMessageId]
        ) else {
            return nil
        }
        guard let data: Data = row["payload_json"] else {
            throw LocalStoreError.corruptedPayload(table: "outbox", key: clientMessageId)
        }
        return try makeDecoder().decode(LocalOutboxEntry.self, from: data)
    }

    public static func fetchReadAnchor(in db: Database, sessionKey: String) throws -> LocalReadAnchor? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT session_key, message_id, updated_at
                FROM read_anchors
                WHERE session_key = ?
                """,
            arguments: [sessionKey]
        ) else {
            return nil
        }
        guard let key: String = row["session_key"],
              let messageId: String = row["message_id"],
              let updatedAt: Double = row["updated_at"]
        else {
            throw LocalStoreError.corruptedPayload(table: "read_anchors", key: sessionKey)
        }
        return LocalReadAnchor(
            sessionKey: key,
            messageId: messageId,
            updatedAt: Date(timeIntervalSince1970: updatedAt)
        )
    }

    public static func fetchAllReadAnchors(in db: Database) throws -> [String: LocalReadAnchor] {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT session_key, message_id, updated_at FROM read_anchors"
        )
        var result: [String: LocalReadAnchor] = [:]
        for row in rows {
            guard let key: String = row["session_key"],
                  let messageId: String = row["message_id"],
                  let updatedAt: Double = row["updated_at"]
            else {
                throw LocalStoreError.corruptedPayload(
                    table: "read_anchors",
                    key: (row["session_key"] as String?) ?? "<missing>"
                )
            }
            result[key] = LocalReadAnchor(
                sessionKey: key,
                messageId: messageId,
                updatedAt: Date(timeIntervalSince1970: updatedAt)
            )
        }
        return result
    }

    public static func fetchSyncState(in db: Database) throws -> LocalSyncState {
        let cursor = try metaValue(for: .wsCursor, in: db).flatMap(Int64.init)
        let streamId = try metaValue(for: .wsStreamId, in: db)
        let lastSelected = try metaValue(for: .lastSelectedSessionKey, in: db)
        let schemaVersion = try metaValue(for: .schemaVersion, in: db).flatMap(Int.init) ?? 0
        return LocalSyncState(
            cursor: cursor,
            streamId: streamId,
            lastSelectedSessionKey: lastSelected,
            schemaVersion: schemaVersion
        )
    }

    public static func fetchWorkspaces(in db: Database) throws -> [WorkspaceGroup] {
        guard let raw = try metaValue(for: .workspacesSnapshot, in: db),
              !raw.isEmpty,
              let data = raw.data(using: .utf8)
        else {
            return []
        }
        return try makeDecoder().decode([WorkspaceGroup].self, from: data)
    }

    static func metaValue(for key: LocalMetaKey, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT value FROM meta WHERE key = ?",
            arguments: [key.rawValue]
        )
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
