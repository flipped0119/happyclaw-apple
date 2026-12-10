import Foundation
import GRDB
import HappyClawKit

/// Outcome of a one-time legacy `HCStateCache` blob import into `LocalStore` (RFC-0001 §5.1 & §12).
public enum LocalStoreLegacyImportOutcome: Sendable, Equatable {
    case imported(sessions: Int, messages: Int)
    case alreadyImported
    case nothingToImport
    case failedFallbackToLegacyBlob(reason: String)
}

/// Imports legacy `HCStateCache` JSON snapshots (`sessions_by_workspace.json` and per-session
/// `session_messages_<sha256>.json`) into `LocalStore` at most once per account database.
///
/// - Important: `cacheDirectory` MUST be the current account's namespace-scoped `HCStateCache`
///   directory (the existing app scopes cache files by `identityNamespace`/server+user). The shared
///   `sessions_by_workspace.json` blob is not itself account-separated, so passing a global or
///   another account's directory would import the wrong identity's sessions. The Train 6–7 wiring
///   (#82/#113) derives this directory from `AccountIdentityKey`.
///
/// Legacy blob files are intentionally **preserved** on disk as a one-release rollback point;
/// if any blob fails to decode or the SQLite commit fails, `hc_state_cache_imported_at` is left
/// unset and `.failedFallbackToLegacyBlob` is returned so callers fall back safely to the blob.
public enum LocalStoreLegacyImporter {
    public static func importOnceIfNeeded(
        into store: LocalStore,
        cacheDirectory: URL,
        messageCacheKeyForSession: (String) -> String,
        now: Date = Date()
    ) async -> LocalStoreLegacyImportOutcome {
        do {
            if try await store.reader.hasCompletedLegacyCacheImport() {
                return .alreadyImported
            }
        } catch {
            return .failedFallbackToLegacyBlob(reason: "Failed to inspect LocalStore import flag: \(error)")
        }

        let fm = FileManager.default
        let sessionsFileURL = cacheFileURL(forKey: "sessions_by_workspace", in: cacheDirectory)
        guard fm.fileExists(atPath: sessionsFileURL.path) else {
            return .nothingToImport
        }

        let sessionsByWorkspace: [String: [SessionInfo]]
        do {
            let data = try Data(contentsOf: sessionsFileURL)
            sessionsByWorkspace = try JSONDecoder().decode([String: [SessionInfo]].self, from: data)
        } catch {
            return .failedFallbackToLegacyBlob(reason: "Corrupt legacy sessions_by_workspace blob: \(error)")
        }

        var importedWorkspaces: [WorkspaceGroup]?
        let workspacesFileURL = cacheFileURL(forKey: "workspaces", in: cacheDirectory)
        if fm.fileExists(atPath: workspacesFileURL.path) {
            do {
                let wsData = try Data(contentsOf: workspacesFileURL)
                importedWorkspaces = try JSONDecoder().decode([WorkspaceGroup].self, from: wsData)
            } catch {
                return .failedFallbackToLegacyBlob(reason: "Corrupt legacy workspaces blob: \(error)")
            }
        }

        var sessionRows: [LocalSessionRow] = []
        var messageBatches: [LocalMessageUpsert] = []
        var importedMessageCount = 0

        for workspaceJid in sessionsByWorkspace.keys.sorted() {
            let sessions = sessionsByWorkspace[workspaceJid] ?? []
            for session in sessions {
                let row = LocalSessionRow(
                    workspaceJid: workspaceJid,
                    session: session,
                    updatedAt: now
                )
                sessionRows.append(row)

                let msgKey = messageCacheKeyForSession(row.sessionKey)
                let msgFileURL = cacheFileURL(forKey: msgKey, in: cacheDirectory)
                guard fm.fileExists(atPath: msgFileURL.path) else { continue }

                do {
                    let msgData = try Data(contentsOf: msgFileURL)
                    let decoded = try JSONDecoder().decode([ChatMessage].self, from: msgData)
                    let persisted = decoded.filter { !isEphemeralMessage($0) }
                    if !persisted.isEmpty {
                        importedMessageCount += persisted.count
                        messageBatches.append(
                            LocalMessageUpsert(
                                sessionKey: row.sessionKey,
                                messages: persisted,
                                coveredRange: nil,
                                replaceAll: false
                            )
                        )
                    }
                } catch {
                    return .failedFallbackToLegacyBlob(
                        reason: "Corrupt legacy messages blob for \(row.sessionKey): \(error)"
                    )
                }
            }
        }

        let batch = LocalEventWriteBatch(
            upsertedSessions: sessionRows,
            workspacesSnapshotUpdate: importedWorkspaces,
            messageBatches: messageBatches
        )

        do {
            try await store.writer.writeTransaction { db in
                try LocalStoreWriter.applyEventBatch(batch, in: db)
                try LocalStoreWriter.setMetaValue(
                    String(now.timeIntervalSince1970),
                    for: .hcStateCacheImportedAt,
                    in: db
                )
            }
            return .imported(sessions: sessionRows.count, messages: importedMessageCount)
        } catch {
            return .failedFallbackToLegacyBlob(reason: "Failed to commit legacy import into LocalStore: \(error)")
        }
    }

    /// Matches `AppStore.isEphemeralMessage(_:)` so local-only optimistic rows are never imported.
    static func isEphemeralMessage(_ message: ChatMessage) -> Bool {
        message.id.hasPrefix("reply-") || message.id.hasPrefix("local-") || message.id.hasPrefix("pending-")
    }

    /// Matches `HCStateCache.fileURL(for:directory:)` filename sanitization.
    static func cacheFileURL(forKey key: String, in directory: URL) -> URL {
        let safe = String(key.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return directory.appendingPathComponent("\(safe).json", isDirectory: false)
    }
}
