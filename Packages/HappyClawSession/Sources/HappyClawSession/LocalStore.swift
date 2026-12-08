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

    private let dbWriter: any DatabaseWriter
    private let directoryManager: AccountDirectoryManager?
    private let closeState: CloseStateBox

    /// Opens (or creates) the on-disk WAL `DatabasePool` for `account`, runs schema migrations,
    /// applies `completeUntilFirstUserAuthentication` file protection, and prunes inactive accounts
    /// according to `retentionPolicy` (default: 3 accounts / 30 days).
    public static func open(
        account: AccountIdentityKey,
        rootDirectory: URL? = nil,
        now: Date = Date(),
        retentionPolicy: AccountDirectoryRetentionPolicy = .default,
        fileProtectionApplier: @escaping AccountDirectoryManager.FileProtectionApplier = AccountDirectoryManager.defaultApplyFileProtection(to:)
    ) throws -> LocalStore {
        let manager = try AccountDirectoryManager(
            rootDirectory: rootDirectory,
            fileProtectionApplier: fileProtectionApplier
        )
        let dirURL = try manager.prepareDirectory(for: account, now: now)
        let dbURL = manager.databaseFileURL(for: account)

        let config = LocalStoreMigrator.makeConfiguration(
            label: "HappyClaw.LocalStore.\(account.directoryName)"
        )
        let pool = try DatabasePool(path: dbURL.path, configuration: config)
        try LocalStoreMigrator.migrate(pool)
        try manager.protectDatabaseFiles(for: account)
        _ = try manager.pruneInactiveAccounts(
            keeping: account.directoryName,
            now: now,
            policy: retentionPolicy
        )

        return LocalStore(
            account: account,
            directoryURL: dirURL,
            databaseURL: dbURL,
            dbWriter: pool,
            directoryManager: manager
        )
    }

    /// Opens an ephemeral in-memory SQLite store for unit tests.
    public static func openInMemory(account: AccountIdentityKey) throws -> LocalStore {
        let config = LocalStoreMigrator.makeConfiguration(
            label: "HappyClaw.LocalStore.Memory.\(account.directoryName)"
        )
        let queue = try DatabaseQueue(configuration: config)
        try LocalStoreMigrator.migrate(queue)
        return LocalStore(
            account: account,
            directoryURL: nil,
            databaseURL: nil,
            dbWriter: queue,
            directoryManager: nil
        )
    }

    private init(
        account: AccountIdentityKey,
        directoryURL: URL?,
        databaseURL: URL?,
        dbWriter: any DatabaseWriter,
        directoryManager: AccountDirectoryManager?
    ) {
        self.account = account
        self.directoryURL = directoryURL
        self.databaseURL = databaseURL
        self.dbWriter = dbWriter
        self.directoryManager = directoryManager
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
    /// - `.signOut(forceDiscardOutbox: false)`: blocks and returns `.signOutBlockedByPendingOutbox`
    ///   when unsent `outbox` messages remain; otherwise closes the DB and deletes the account directory.
    /// - `.signOut(forceDiscardOutbox: true)`: closes the DB and deletes the account directory.
    /// - `.switchAccount` / `.expired`: closes the DB and preserves the account directory
    ///   (including `outbox` and `read_anchors`), updating `lastAccessedAt = now`.
    public func end(_ reason: SessionEndReason, now: Date = Date()) async throws -> SessionEndOutcome {
        switch reason {
        case let .signOut(forceDiscardOutbox):
            if !forceDiscardOutbox && !isClosed {
                let pendingCount = try await reader.pendingOutboxCount()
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
