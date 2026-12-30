import Foundation
import GRDB

/// Account-scoped local SQLite store (RFC-0001 Amendment 1 §5 / #113).
///
/// Each account gets an isolated WAL database at
/// `<Application Support>/HappyClaw/Accounts/<sha256-prefix-16>/state.sqlite` protected with
/// `completeUntilFirstUserAuthentication` (never placed in an App Group container).
/// - Feature targets receive only `reader` (`LocalStoreReader` / `any DatabaseReader`).
/// - `EventRouter` (inside `HappyClawSession`) holds `writer` (`LocalStoreWriter`) as the sole writer.
public final class LocalStore: Sendable {
    public let account: AccountIdentityKey
    public let directoryURL: URL?
    public let databaseURL: URL?
    public let reader: LocalStoreReader
    let writer: LocalStoreWriter
    /// Outcome of the best-effort inactive-account pruning pass executed on `open`
    /// (including any inactive directories skipped because they still hold pending outbox items).
    public let lastPruneReport: AccountPruneReport

    private let dbWriter: any DatabaseWriter
    private let directoryManager: AccountDirectoryManager?
    private let closeState: CloseStateBox

    /// Opens (or creates) the on-disk WAL `DatabasePool` for `account`, runs schema migrations,
    /// verifies the stored `account_identity` metadata (hash collision guard), applies
    /// `completeUntilFirstUserAuthentication` file protection, and executes best-effort pruning
    /// of inactive accounts per `retentionPolicy` (default: 3 accounts / 30 days, never deleting
    /// inactive accounts with pending outbox messages and never failing `open` due to another
    /// account's directory error).
    ///
    /// This synchronous factory performs filesystem + SQLite I/O and is intended for background
    /// contexts and tests. `@MainActor` app launch / account-switch callers should use
    /// `openAsync(...)`, which runs the same work on a detached utility task.
    public static func open(
        account: AccountIdentityKey,
        rootDirectory: URL? = nil,
        now: Date = Date(),
        retentionPolicy: AccountDirectoryRetentionPolicy = .default,
        fileProtectionApplier: @escaping AccountDirectoryManager.FileProtectionApplier = AccountDirectoryManager.defaultApplyFileProtection(to:),
        directoryRemover: @escaping AccountDirectoryManager.DirectoryRemover = AccountDirectoryManager.defaultRemoveDirectory(at:)
    ) throws -> LocalStore {
        let manager = try AccountDirectoryManager(
            rootDirectory: rootDirectory,
            fileProtectionApplier: fileProtectionApplier,
            directoryRemover: directoryRemover
        )
        let dirURL = try manager.prepareDirectory(for: account, now: now)
        let dbURL = manager.databaseFileURL(for: account)

        let config = LocalStoreMigrator.makeConfiguration(
            label: "HappyClaw.LocalStore.\(account.directoryName)"
        )
        let pool = try DatabasePool(path: dbURL.path, configuration: config)
        do {
            try LocalStoreMigrator.migrate(pool)
            try verifyOrRecordAccountIdentity(account, in: pool)
            try manager.protectDatabaseFiles(for: account)
        } catch {
            try? pool.close()
            throw error
        }

        // Best-effort pruning runs after the active DB is ready and never fails `open`.
        let pruneReport = manager.pruneInactiveAccounts(
            keeping: account.directoryName,
            now: now,
            policy: retentionPolicy
        )

        return LocalStore(
            account: account,
            directoryURL: dirURL,
            databaseURL: dbURL,
            dbWriter: pool,
            directoryManager: manager,
            lastPruneReport: pruneReport
        )
    }

    /// Async, off-main-thread entry point for app launch and account switching. The blocking
    /// synchronous `open(...)` (directory creation, GRDB open/migration, file protection, and
    /// best-effort pruning with read-only outbox checks) runs via `OffMainWork.run` so a
    /// `@MainActor` caller never blocks the main thread while preserving task cancellation.
    public static func openAsync(
        account: AccountIdentityKey,
        rootDirectory: URL? = nil,
        now: Date = Date(),
        retentionPolicy: AccountDirectoryRetentionPolicy = .default,
        fileProtectionApplier: @escaping AccountDirectoryManager.FileProtectionApplier = AccountDirectoryManager.defaultApplyFileProtection(to:),
        directoryRemover: @escaping AccountDirectoryManager.DirectoryRemover = AccountDirectoryManager.defaultRemoveDirectory(at:)
    ) async throws -> LocalStore {
        try await OffMainWork.run(priority: .utility) {
            try open(
                account: account,
                rootDirectory: rootDirectory,
                now: now,
                retentionPolicy: retentionPolicy,
                fileProtectionApplier: fileProtectionApplier,
                directoryRemover: directoryRemover
            )
        }
    }

    /// Opens an ephemeral in-memory SQLite store for unit tests.
    public static func openInMemory(account: AccountIdentityKey) throws -> LocalStore {
        let config = LocalStoreMigrator.makeConfiguration(
            label: "HappyClaw.LocalStore.Memory.\(account.directoryName)"
        )
        let queue = try DatabaseQueue(configuration: config)
        do {
            try LocalStoreMigrator.migrate(queue)
            try verifyOrRecordAccountIdentity(account, in: queue)
        } catch {
            try? queue.close()
            throw error
        }
        return LocalStore(
            account: account,
            directoryURL: nil,
            databaseURL: nil,
            dbWriter: queue,
            directoryManager: nil,
            lastPruneReport: .empty
        )
    }

    private init(
        account: AccountIdentityKey,
        directoryURL: URL?,
        databaseURL: URL?,
        dbWriter: any DatabaseWriter,
        directoryManager: AccountDirectoryManager?,
        lastPruneReport: AccountPruneReport
    ) {
        self.account = account
        self.directoryURL = directoryURL
        self.databaseURL = databaseURL
        self.dbWriter = dbWriter
        self.directoryManager = directoryManager
        self.lastPruneReport = lastPruneReport
        self.reader = LocalStoreReader(databaseReader: dbWriter)

        let box = CloseStateBox()
        self.closeState = box
        self.writer = LocalStoreWriter(databaseWriter: dbWriter) {
            box.isClosed
        }
    }

    public var isClosed: Bool {
        closeState.isClosed
    }

    /// Idempotently closes the underlying GRDB connection pool/queue. The closed flag is set
    /// before `DatabaseWriter.close()` so concurrent writes are rejected while closing; if close
    /// throws, the flag is rolled back so a later `close()` can retry instead of leaking the pool.
    public func close() throws {
        guard closeState.beginClose() else { return }
        do {
            try dbWriter.close()
        } catch {
            closeState.rollbackClose()
            throw error
        }
    }

    /// Retire a detached store without ever discarding an unattributed or conflicting queue.
    /// The non-forced end checks the durable row count after closing all connections.
    public func retireAccountDirectory(quarantinePendingOutbox: Bool = false) async throws -> SessionEndOutcome {
        guard let directoryURL else {
            return try await end(.signOut(forceDiscardOutbox: true))
        }
        var needsQuarantine = quarantinePendingOutbox
        if !needsQuarantine {
            needsQuarantine = try await reader.fetchAccountUserId() == nil
        }
        guard needsQuarantine else {
            return try await end(.signOut(forceDiscardOutbox: true))
        }
        if try await reader.pendingOutboxCount() > 0 {
            // A known queue must never take a path that can remove the directory,
            // even if the database file becomes inaccessible after closing.
            try close()
        } else {
            let outcome = try await end(.signOut(forceDiscardOutbox: false))
            guard case .signOutBlockedByPendingOutbox = outcome else { return outcome }
        }
        let destination = directoryURL.deletingLastPathComponent()
            .appendingPathComponent("\(directoryURL.lastPathComponent).quarantine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.moveItem(at: directoryURL, to: destination)
        return .preservedDirectory
    }

    /// Executes the RFC-0001 Amendment 1 §5.2 account directory lifecycle transition:
    /// - `.signOut(forceDiscardOutbox: false)`: closes the writer FIRST (idempotent; after this
    ///   point every `enqueueOutbox` fails with `storeClosed`, and GRDB `close()` waits for
    ///   in-flight writes), then performs an authoritative read-only `outbox` count on the
    ///   durable directory. When unsent messages remain it returns
    ///   `.signOutBlockedByPendingOutbox` and keeps the directory; the store instance is already
    ///   closed, so the UI must either let the user resolve the pending outbox and reopen via
    ///   `LocalStore.open(...)`/`openAsync(...)`, or call `end(.signOut(forceDiscardOutbox: true))`
    ///   on the closed instance to delete the directory. Otherwise deletes the directory.
    /// - `.signOut(forceDiscardOutbox: true)`: closes the DB and deletes the account directory.
    /// - `.switchAccount` / `.expired`: closes the DB and preserves the account directory
    ///   (including `outbox` and `read_anchors`), updating `lastAccessedAt = now`.
    public func end(_ reason: SessionEndReason, now: Date = Date()) async throws -> SessionEndOutcome {
        switch reason {
        case let .signOut(forceDiscardOutbox):
            // Close the write path before inspecting/deleting so no concurrent enqueue can commit
            // into a directory that is about to be removed.
            try close()

            if !forceDiscardOutbox, let directoryManager {
                let pendingCount = try directoryManager.pendingOutboxCount(for: account)
                if pendingCount > 0 {
                    return .signOutBlockedByPendingOutbox(pendingCount: pendingCount)
                }
            }

            if let directoryManager {
                try directoryManager.removeAccountDirectory(for: account)
            }
            return .deletedDirectory

        case .switchAccount, .expired:
            try close()
            if let directoryManager {
                try directoryManager.touchLastAccessed(for: account, now: now)
            }
            return .preservedDirectory
        }
    }

    private static func verifyOrRecordAccountIdentity(
        _ account: AccountIdentityKey,
        in writer: any DatabaseWriter
    ) throws {
        try writer.write { db in
            if let existing = try LocalStoreReader.metaValue(for: .accountIdentity, in: db) {
                guard existing == account.canonicalIdentity else {
                    throw LocalStoreError.accountDirectoryCollision(
                        directoryName: account.directoryName,
                        expected: account.canonicalIdentity,
                        actual: existing
                    )
                }
            } else {
                try LocalStoreWriter.setMetaValue(
                    account.canonicalIdentity,
                    for: .accountIdentity,
                    in: db
                )
            }
        }
    }
}

final class CloseStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    var isClosed: Bool {
        lock.withLock { closed }
    }

    /// Transitions `closed` from `false` to `true`; returns `true` on the first transition only.
    func beginClose() -> Bool {
        lock.withLock {
            if closed { return false }
            closed = true
            return true
        }
    }

    /// Reverts the closed flag after a failed `DatabaseWriter.close()` so a retry is possible.
    func rollbackClose() {
        lock.withLock { closed = false }
    }
}
