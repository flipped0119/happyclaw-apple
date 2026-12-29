import Foundation
import GRDB

/// Typed keys stored in the `meta` key-value table (RFC-0001 Amendment 1 §5.1).
public enum LocalMetaKey: String, Sendable {
    case wsCursor = "ws_cursor"
    case wsStreamId = "ws_stream_id"
    case lastSelectedSessionKey = "last_selected_session_key"
    case schemaVersion = "schema_version"
    case hcStateCacheImportedAt = "hc_state_cache_imported_at"
    case accountUserId = "account_user_id"
    case accountIdentity = "account_identity"
    case workspacesSnapshot = "workspaces_snapshot"
}

/// GRDB configuration and schema migrations for per-account `LocalStore` SQLite databases.
public enum LocalStoreMigrator {
    public static let currentSchemaVersion: Int = 1

    public static func makeConfiguration(label: String) -> Configuration {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5.0)
        config.label = label
        return config
    }

    public static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial_schema") { db in
            try db.execute(sql: """
                CREATE TABLE sessions (
                    session_key TEXT PRIMARY KEY NOT NULL,
                    workspace_jid TEXT NOT NULL,
                    session_id TEXT NOT NULL,
                    is_spawn INTEGER NOT NULL,
                    is_pinned INTEGER NOT NULL,
                    sort_timestamp REAL NOT NULL,
                    payload_json BLOB NOT NULL,
                    updated_at REAL NOT NULL,
                    UNIQUE (workspace_jid, session_id)
                );
                CREATE INDEX idx_sessions_order
                    ON sessions (is_spawn ASC, is_pinned DESC, sort_timestamp DESC, session_id ASC);
                CREATE INDEX idx_sessions_workspace_order
                    ON sessions (workspace_jid, is_spawn ASC, is_pinned DESC, sort_timestamp DESC, session_id ASC);

                CREATE TABLE messages (
                    session_key TEXT NOT NULL,
                    server_message_id TEXT NOT NULL,
                    ingest_sequence INTEGER,
                    -- Index-friendly display order key: ingest_sequence for sequenced rows,
                    -- Int.max for unsequenced live frames (they sort after sequenced rows).
                    display_rank INTEGER NOT NULL DEFAULT 0,
                    timestamp TEXT NOT NULL,
                    payload_json BLOB NOT NULL,
                    PRIMARY KEY (session_key, server_message_id)
                );
                CREATE INDEX idx_messages_session_order
                    ON messages (session_key, ingest_sequence ASC, timestamp ASC, server_message_id ASC);
                CREATE INDEX idx_messages_session_rank
                    ON messages (session_key, display_rank ASC, timestamp ASC, server_message_id ASC);
                CREATE UNIQUE INDEX idx_messages_session_ingest_seq
                    ON messages (session_key, ingest_sequence)
                    WHERE ingest_sequence IS NOT NULL;

                CREATE TABLE coverage (
                    session_key TEXT NOT NULL,
                    from_seq INTEGER NOT NULL,
                    to_seq INTEGER NOT NULL,
                    PRIMARY KEY (session_key, from_seq),
                    CHECK (from_seq <= to_seq)
                );

                CREATE TABLE outbox (
                    client_message_id TEXT PRIMARY KEY NOT NULL,
                    session_key TEXT NOT NULL,
                    content TEXT NOT NULL,
                    mode TEXT NOT NULL,
                    timestamp TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    error TEXT,
                    auto_retry_count INTEGER NOT NULL DEFAULT 0,
                    can_auto_retry INTEGER NOT NULL DEFAULT 1,
                    payload_json BLOB NOT NULL
                );
                CREATE INDEX idx_outbox_session_created
                    ON outbox (session_key, created_at ASC);

                CREATE TABLE read_anchors (
                    session_key TEXT PRIMARY KEY NOT NULL,
                    message_id TEXT NOT NULL,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE meta (
                    key TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL
                );
                """)

            try db.execute(
                sql: "INSERT INTO meta (key, value) VALUES (?, ?)",
                arguments: [LocalMetaKey.schemaVersion.rawValue, String(currentSchemaVersion)]
            )
        }

        return migrator
    }

    public static func migrate(_ writer: any DatabaseWriter) throws {
        try makeMigrator().migrate(writer)
    }
}
