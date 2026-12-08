import Foundation
import GRDB

/// Account-scoped local SQLite store (RFC-0001 Amendment 1 §5 / #113).
///
/// Each account gets an isolated WAL database at
/// `<Application Support>/HappyClaw/Accounts/<sha256-prefix-16>/state.sqlite` protected with
/// `completeUntilFirstUserAuthentication` (never placed in an App Group container).
/// - Feature targets receive only `reader` (`LocalStoreReader` / `any DatabaseReader`).
/// - `EventRouter` (inside `HappyClawSession`) holds `writer` (`LocalStoreWriter`) as the sole writer.
public final class LocalStore: @unchecked Sendable {
    public let account: AccountIdentityKey
    public let directoryURL: URL?
    public let databaseURL: URL?
    public let reader: LocalStoreReader
    public let writer: LocalStoreWriter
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

    /// Idempotently closes the underlying GRDB connection pool/queue.
    public func close() throws {
        guard closeState.markClosedIfNeeded() else { return }
        try dbWriter.close()
    }

    /// Executes the RFC-0001 Amendment 1 §5.2 account directory lifecycle transition:
    /// - `.signOut(forceDiscardOutbox: false)`: inspects `outbox` even if the store was already
    ///   closed (e.g. after `.expired`) via a read-only SQLite check; blocks and returns
    ///   `.signOutBlockedByPendingOutbox` when unsent messages remain (propagating errors rather
    ///   than silently deleting); otherwise closes the DB and deletes the account directory.
    /// - `.signOut(forceDiscardOutbox: true)`: closes the DB and deletes the account directory.
    /// - `.switchAccount` / `.expired`: closes the DB and preserves the account directory
    ///   (including `outbox` and `read_anchors`), updating `lastAccessedAt = now`.
    public func end(_ reason: SessionEndReason, now: Date = Date()) async throws -> SessionEndOutcome {
        switch reason {
        case let .signOut(forceDiscardOutbox):
            if !forceDiscardOutbox {
                let pendingCount: Int
                if !isClosed {
                    pendingCount = try await reader.pendingOutboxCount()
                } else if let directoryManager {
                    pendingCount = try directoryManager.pendingOutboxCount(for: account)
                } else {
                    pendingCount = 0
                }
                if pendingCount > 0 {
                    return .signOutBlockedByPendingOutbox(pendingCount: pendingCount)
                }
            }
            try close()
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

private final class CloseStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    var isClosed: Bool {
        lock.withLock { closed }
    }

    /// Transitions `closed` from `false` to `true`; returns `true` on the first transition only.
    func markClosedIfNeeded() -> Bool {
        lock.withLock {
            if closed { return false }
            closed = true
            return true
        }
    }
}
