import Foundation
import GRDB
import HappyClawKit

/// Single-writer facade for `LocalStore` (RFC-0001 Amendment 1 §4 & §5.1 / #113).
///
/// Only HappyClawSession can access this writer. Feature modules submit mutations through
/// EventRouter, and GRDB runs each transaction on its serial background writer queue.
final class LocalStoreWriter: Sendable {
    private let writer: any DatabaseWriter
    private let isClosed: @Sendable () -> Bool

    init(databaseWriter: any DatabaseWriter, isClosed: @escaping @Sendable () -> Bool) {
        self.writer = databaseWriter
        self.isClosed = isClosed
    }

    /// Atomically commits a batch of domain mutations together with cursor / `streamId` updates
    /// in a single SQLite transaction. Any error rolls back the entire transaction so the cursor
    /// never advances ahead of persisted data.
    func commitEventBatch(_ batch: LocalEventWriteBatch) async throws {
        try await writeTransaction { db in
            try Self.applyEventBatch(batch, in: db)
        }
    }

    /// Upserts sessions, optionally replacing all existing rows for `replaceWorkspaceJid`.
    func upsertSessions(
        _ sessions: [LocalSessionRow],
        replaceWorkspaceJid: String? = nil
    ) async throws {
        let replaced: Set<String> = replaceWorkspaceJid.map { [$0] } ?? []
        try await commitEventBatch(
            LocalEventWriteBatch(
                upsertedSessions: sessions,
                replacedWorkspaceJids: replaced
            )
        )
    }

    /// Upserts a page of messages for `sessionKey` and merges `coveredRange` (if provided)
    /// into `coverage` in the same transaction.
    func upsertMessagePage(
        sessionKey: String,
        messages: [ChatMessage],
        coveredRange: LocalCoverageInterval? = nil,
        replaceAll: Bool = false
    ) async throws {
        try await commitEventBatch(
            LocalEventWriteBatch(
                messageBatches: [
                    LocalMessageUpsert(
                        sessionKey: sessionKey,
                        messages: messages,
                        coveredRange: coveredRange,
                        replaceAll: replaceAll
                    ),
                ]
            )
        )
    }

    /// Persists an unconfirmed outgoing message in `outbox`.
    func enqueueOutbox(_ entry: LocalOutboxEntry) async throws {
        try await commitEventBatch(LocalEventWriteBatch(enqueuedOutbox: [entry]))
    }

    /// Updates retry metadata and error state on an existing `outbox` entry.
    func updateOutboxStatus(
        clientMessageId: String,
        error: String?,
        autoRetryCount: Int,
        canAutoRetry: Bool
    ) async throws {
        try await writeTransaction { db in
            guard let existing = try LocalStoreReader.fetchOutboxEntry(
                in: db,
                clientMessageId: clientMessageId
            ) else {
                return
            }
            let updated = LocalOutboxEntry(
                clientMessageId: existing.clientMessageId,
                sessionKey: existing.sessionKey,
                content: existing.content,
                mode: existing.mode,
                timestamp: existing.timestamp,
                createdAt: existing.createdAt,
                error: error,
                autoRetryCount: autoRetryCount,
                canAutoRetry: canAutoRetry,
                attachmentRefs: existing.attachmentRefs,
                quotedReply: existing.quotedReply,
                draftText: existing.draftText,
                draftUpdatedAt: existing.draftUpdatedAt,
                draftClearedOnPersist: existing.draftClearedOnPersist,
                hasDispatched: existing.hasDispatched
            )
            let encoder = Self.makeEncoder()
            try Self.upsertOutboxEntry(updated, encoder: encoder, in: db)
        }
    }

    /// Deletes a confirmed or discarded entry from `outbox`.
    func removeOutbox(clientMessageId: String) async throws {
        try await commitEventBatch(
            LocalEventWriteBatch(removedOutboxClientMessageIds: [clientMessageId])
        )
    }

    /// Persists or clears (`messageId == nil`) the remembered reading anchor for `sessionKey`.
    func setReadAnchor(
        _ messageId: String?,
        for sessionKey: String,
        updatedAt: Date = Date()
    ) async throws {
        let anchor = messageId.map { LocalReadAnchor(sessionKey: sessionKey, messageId: $0, updatedAt: updatedAt) }
        try await commitEventBatch(
            LocalEventWriteBatch(readAnchorUpdates: [sessionKey: anchor])
        )
    }

    func setLastSelectedSessionKey(_ sessionKey: String?) async throws {
        try await commitEventBatch(
            LocalEventWriteBatch(lastSelectedSessionKeyUpdate: LocalSelectionUpdate(sessionKey: sessionKey))
        )
    }

    func setAccountUserId(_ userId: String?) async throws {
        try await writeTransaction { db in
            try Self.setMetaValue(userId == "" ? nil : userId, for: .accountUserId, in: db)
        }
    }

    func setSyncCursor(cursor: Int64?, streamId: String?) async throws {
        try await commitEventBatch(
            LocalEventWriteBatch(cursorUpdate: LocalCursorUpdate(cursor: cursor, streamId: streamId))
        )
    }

    // MARK: - Internal Transactional Helpers

    func writeTransaction<T: Sendable>(
        _ updates: @escaping @Sendable (Database) throws -> T
    ) async throws -> T {
        guard !isClosed() else {
            throw LocalStoreError.storeClosed
        }
        return try await writer.write { db in
            guard !self.isClosed() else {
                throw LocalStoreError.storeClosed
            }
            return try HCPerf.measure(.localStoreWrite) { try updates(db) }
        }
    }

    static func applyEventBatch(_ batch: LocalEventWriteBatch, in db: Database) throws {
        if let owner = batch.cutoverAccountUserId {
            try Self.setMetaValue(owner, for: .accountUserId, in: db)
        }
        let encoder = makeEncoder()
        let ordering = SessionOrdering.Order()

        let incomingKeysByWorkspace: [String: Set<String>] = batch.upsertedSessions.reduce(into: [:]) { acc, row in
            acc[row.workspaceJid, default: []].insert(row.sessionKey)
        }

        for workspaceJid in batch.replacedWorkspaceJids.sorted() {
            let survivingKeys = incomingKeysByWorkspace[workspaceJid] ?? []
            let existingKeys = try String.fetchAll(
                db,
                sql: "SELECT session_key FROM sessions WHERE workspace_jid = ?",
                arguments: [workspaceJid]
            )
            for existingKey in existingKeys where !survivingKeys.contains(existingKey) {
                try deleteSessionCascade(sessionKey: existingKey, in: db)
            }
            try db.execute(
                sql: "DELETE FROM sessions WHERE workspace_jid = ?",
                arguments: [workspaceJid]
            )
        }

        for sessionKey in batch.deletedSessionKeys {
            try deleteSessionCascade(sessionKey: sessionKey, in: db)
        }

        for row in batch.upsertedSessions {
            try upsertSessionRow(row, ordering: ordering, encoder: encoder, in: db)
        }

        if let workspacesSnapshot = batch.workspacesSnapshotUpdate {
            let encoded = try encoder.encode(workspacesSnapshot)
            if let text = String(data: encoded, encoding: .utf8) {
                try setMetaValue(text, for: .workspacesSnapshot, in: db)
            }
        }

        for deletion in batch.deletedMessages {
            try db.execute(
                sql: "DELETE FROM messages WHERE session_key = ? AND server_message_id = ?",
                arguments: [deletion.sessionKey, deletion.serverMessageId]
            )
        }

        for messageBatch in batch.messageBatches {
            if messageBatch.replaceAll {
                try db.execute(
                    sql: "DELETE FROM messages WHERE session_key = ?",
                    arguments: [messageBatch.sessionKey]
                )
                try db.execute(
                    sql: "DELETE FROM coverage WHERE session_key = ?",
                    arguments: [messageBatch.sessionKey]
                )
            }
            for message in messageBatch.messages {
                try upsertMessage(
                    message,
                    sessionKey: messageBatch.sessionKey,
                    encoder: encoder,
                    in: db
                )
            }
            if let coveredRange = messageBatch.coveredRange {
                try mergeCoverageInterval(
                    coveredRange,
                    for: messageBatch.sessionKey,
                    in: db
                )
            }
        }

        for entry in batch.enqueuedOutbox {
            try upsertOutboxEntry(entry, encoder: encoder, in: db)
        }

        for clientMessageId in batch.removedOutboxClientMessageIds {
            try db.execute(
                sql: "DELETE FROM outbox WHERE client_message_id = ?",
                arguments: [clientMessageId]
            )
        }

        for match in batch.removedOutboxMatches {
            try db.execute(
                sql: "DELETE FROM outbox WHERE client_message_id = ? AND session_key = ?",
                arguments: [match.clientMessageId, match.sessionKey]
            )
        }

        for (sessionKey, anchor) in batch.readAnchorUpdates {
            if let anchor {
                try db.execute(
                    sql: """
                        INSERT INTO read_anchors (session_key, message_id, updated_at)
                        VALUES (?, ?, ?)
                        ON CONFLICT(session_key) DO UPDATE SET
                            message_id = excluded.message_id,
                            updated_at = excluded.updated_at
                        """,
                    arguments: [sessionKey, anchor.messageId, anchor.updatedAt.timeIntervalSince1970]
                )
            } else {
                try db.execute(
                    sql: "DELETE FROM read_anchors WHERE session_key = ?",
                    arguments: [sessionKey]
                )
            }
        }

        if let selectionUpdate = batch.lastSelectedSessionKeyUpdate {
            try setMetaValue(selectionUpdate.sessionKey, for: .lastSelectedSessionKey, in: db)
        }

        if let cursorUpdate = batch.cursorUpdate {
            try setMetaValue(cursorUpdate.cursor.map(String.init), for: .wsCursor, in: db)
            try setMetaValue(cursorUpdate.streamId, for: .wsStreamId, in: db)
        }
    }

    static func upsertSessionRow(
        _ row: LocalSessionRow,
        ordering: SessionOrdering.Order,
        encoder: JSONEncoder,
        in db: Database
    ) throws {
        let payload = try encoder.encode(row.session)
        let isSpawn = row.session.kind == "spawn" ? 1 : 0
        // Mirror HappyClawKit.SessionOrdering: pinning only affects conversation (non-spawn)
        // sessions; spawn sessions sort by createdAt DESC regardless of pinnedAt. Storing a
        // pinned flag on spawn rows would make SQLite order diverge from the in-memory order.
        let isPinned = (row.session.kind != "spawn" && row.session.isPinned) ? 1 : 0
        let sortTimestamp = ordering.time(of: row.session)

        try db.execute(
            sql: """
                INSERT INTO sessions (
                    session_key, workspace_jid, session_id,
                    is_spawn, is_pinned, sort_timestamp,
                    payload_json, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_key) DO UPDATE SET
                    workspace_jid = excluded.workspace_jid,
                    session_id = excluded.session_id,
                    is_spawn = excluded.is_spawn,
                    is_pinned = excluded.is_pinned,
                    sort_timestamp = excluded.sort_timestamp,
                    payload_json = excluded.payload_json,
                    updated_at = excluded.updated_at
                """,
            arguments: [
                row.sessionKey,
                row.workspaceJid,
                row.session.id,
                isSpawn,
                isPinned,
                sortTimestamp,
                payload,
                row.updatedAt.timeIntervalSince1970,
            ]
        )
    }

    static func deleteSessionCascade(sessionKey: String, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM sessions WHERE session_key = ?",
            arguments: [sessionKey]
        )
        try db.execute(
            sql: "DELETE FROM messages WHERE session_key = ?",
            arguments: [sessionKey]
        )
        try db.execute(
            sql: "DELETE FROM coverage WHERE session_key = ?",
            arguments: [sessionKey]
        )
        try db.execute(
            sql: "DELETE FROM read_anchors WHERE session_key = ?",
            arguments: [sessionKey]
        )
    }

    static func upsertMessage(
        _ message: ChatMessage,
        sessionKey: String,
        encoder: JSONEncoder,
        in db: Database
    ) throws {
        if let seq = message.ingestSequence,
           let conflictingId = try String.fetchOne(
               db,
               sql: """
                   SELECT server_message_id
                   FROM messages
                   WHERE session_key = ? AND ingest_sequence = ? AND server_message_id != ?
                   """,
               arguments: [sessionKey, seq, message.id]
           )
        {
            throw LocalStoreError.ingestSequenceConflict(
                sessionKey: sessionKey,
                ingestSequence: seq,
                existingMessageId: conflictingId,
                incomingMessageId: message.id
            )
        }
        let payload = try encoder.encode(message)
        // Non-nullable index-friendly rank: sequenced rows use their server sequence; unsequenced
        // live frames use Int.max so they sort after every sequenced row in ascending display order.
        let displayRank = message.ingestSequence.map(Int64.init) ?? Int64.max
        try db.execute(
            sql: """
                INSERT INTO messages (
                    session_key, server_message_id, ingest_sequence, display_rank, timestamp, payload_json
                )
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_key, server_message_id) DO UPDATE SET
                    ingest_sequence = COALESCE(excluded.ingest_sequence, messages.ingest_sequence),
                    display_rank = excluded.display_rank,
                    timestamp = excluded.timestamp,
                    payload_json = excluded.payload_json
                """,
            arguments: [
                sessionKey,
                message.id,
                message.ingestSequence,
                displayRank,
                message.timestamp,
                payload,
            ]
        )
    }

    static func mergeCoverageInterval(
        _ interval: LocalCoverageInterval,
        for sessionKey: String,
        in db: Database
    ) throws {
        guard interval.fromSeq <= interval.toSeq else {
            throw LocalStoreError.invalidCoverageRange(fromSeq: interval.fromSeq, toSeq: interval.toSeq)
        }
        var existing = try LocalStoreReader.fetchCoverage(in: db, sessionKey: sessionKey)
        existing.append(interval)
        let merged = LocalCoverageInterval.merge(existing)

        try db.execute(
            sql: "DELETE FROM coverage WHERE session_key = ?",
            arguments: [sessionKey]
        )
        for span in merged {
            try db.execute(
                sql: "INSERT INTO coverage (session_key, from_seq, to_seq) VALUES (?, ?, ?)",
                arguments: [sessionKey, span.fromSeq, span.toSeq]
            )
        }
    }

    static func upsertOutboxEntry(
        _ entry: LocalOutboxEntry,
        encoder: JSONEncoder,
        in db: Database
    ) throws {
        let payload = try encoder.encode(entry)
        try db.execute(
            sql: """
                INSERT INTO outbox (
                    client_message_id, session_key, content, mode,
                    timestamp, created_at, error, auto_retry_count,
                    can_auto_retry, payload_json
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(client_message_id) DO UPDATE SET
                    session_key = excluded.session_key,
                    content = excluded.content,
                    mode = excluded.mode,
                    timestamp = excluded.timestamp,
                    created_at = excluded.created_at,
                    error = excluded.error,
                    auto_retry_count = excluded.auto_retry_count,
                    can_auto_retry = excluded.can_auto_retry,
                    payload_json = excluded.payload_json
                """,
            arguments: [
                entry.clientMessageId,
                entry.sessionKey,
                entry.content,
                entry.mode.rawValue,
                entry.timestamp,
                entry.createdAt.timeIntervalSince1970,
                entry.error,
                entry.autoRetryCount,
                entry.canAutoRetry ? 1 : 0,
                payload,
            ]
        )
    }

    static func setMetaValue(_ value: String?, for key: LocalMetaKey, in db: Database) throws {
        if let value {
            try db.execute(
                sql: """
                    INSERT INTO meta (key, value) VALUES (?, ?)
                    ON CONFLICT(key) DO UPDATE SET value = excluded.value
                    """,
                arguments: [key.rawValue, value]
            )
        } else {
            try db.execute(
                sql: "DELETE FROM meta WHERE key = ?",
                arguments: [key.rawValue]
            )
        }
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }
}
