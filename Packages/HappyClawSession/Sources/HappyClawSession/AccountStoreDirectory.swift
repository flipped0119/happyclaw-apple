import CryptoKit
import Foundation
import GRDB
import HappyClawCore
import HappyClawKit

/// Errors thrown by `LocalStore` and `AccountDirectoryManager`.
public enum LocalStoreError: Error, Sendable, Equatable {
    case invalidAccountIdentity(reason: String)
    case applicationSupportUnavailable
    case storeClosed
    case invalidCoverageRange(fromSeq: Int, toSeq: Int)
    case corruptedPayload(table: String, key: String)
    /// Two distinct `server_message_id`s claimed the same `(session_key, ingest_sequence)`.
    /// The enclosing transaction rolls back (including cursor advancement) so `EventRouter`
    /// can detect the mismatch explicitly and perform a full authoritative resync (`replaceAll: true`).
    case ingestSequenceConflict(
        sessionKey: String,
        ingestSequence: Int,
        existingMessageId: String,
        incomingMessageId: String
    )
    /// An existing on-disk database in `<directoryName>/state.sqlite` belongs to a different
    /// canonical `(normalizedServerURL, userId)` identity (SHA-256 prefix collision guard).
    case accountDirectoryCollision(directoryName: String, expected: String, actual: String)
}

/// Canonical per-account storage identity (RFC-0001 Amendment 1 §5.1 / #113).
///
/// The on-disk directory name is the first 16 lowercase hex characters of
/// `SHA-256(normalizedServerURL + "\n" + trimmedUserId)`, where `serverURL` is
/// normalized via `ServerURLPolicy.normalize(_:)`. Raw URLs and user identifiers
/// are never placed in filesystem paths.
public struct AccountIdentityKey: Hashable, Sendable, Equatable {
    public let normalizedServerURL: String
    public let userId: String
    public let directoryName: String

    /// Full canonical identity persisted in `meta.account_identity` for collision self-checks.
    public var canonicalIdentity: String {
        "\(normalizedServerURL)\n\(userId)"
    }

    public init(serverURL: String, userId: String) throws {
        let normalizedServer = ServerURLPolicy.normalize(serverURL)
        guard !normalizedServer.isEmpty else {
            throw LocalStoreError.invalidAccountIdentity(reason: "serverURL must not be empty")
        }
        let trimmedUser = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty else {
            throw LocalStoreError.invalidAccountIdentity(reason: "userId must not be empty")
        }
        self.normalizedServerURL = normalizedServer
        self.userId = trimmedUser
        self.directoryName = Self.makeDirectoryName(
            normalizedServerURL: normalizedServer,
            userId: trimmedUser
        )
    }

    static func makeDirectoryName(normalizedServerURL: String, userId: String) -> String {
        let payload = "\(normalizedServerURL)\n\(userId)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Retention limits for preserved inactive account directories (RFC-0001 Amendment 1 §5.2).
public struct AccountDirectoryRetentionPolicy: Sendable, Equatable {
    public let maxRetainedAccounts: Int
    public let maxRetentionAge: TimeInterval

    public static let `default` = AccountDirectoryRetentionPolicy(
        maxRetainedAccounts: 3,
        maxRetentionAge: 30 * 24 * 60 * 60
    )

    public init(maxRetainedAccounts: Int, maxRetentionAge: TimeInterval) {
        self.maxRetainedAccounts = max(1, maxRetainedAccounts)
        self.maxRetentionAge = max(0, maxRetentionAge)
    }
}

/// Best-effort outcome of `AccountDirectoryManager.pruneInactiveAccounts(...)`.
public struct AccountPruneReport: Sendable, Equatable {
    /// Inactive account directories that had zero pending outbox rows and were deleted.
    public let prunedDirectoryNames: [String]
    /// Inactive account directories that exceeded retention age/cap but were preserved because
    /// they still contain unsent `outbox` rows (`directoryName -> pendingCount`) so callers
    /// can prompt the user instead of silently dropping unsent messages.
    public let skippedWithPendingOutbox: [String: Int]
    /// Per-directory best-effort failures (`directoryName -> error description`) that did not
    /// prevent opening the active account's database.
    public let failedRemovals: [String: String]

    public static let empty = AccountPruneReport(
        prunedDirectoryNames: [],
        skippedWithPendingOutbox: [:],
        failedRemovals: [:]
    )

    public init(
        prunedDirectoryNames: [String],
        skippedWithPendingOutbox: [String: Int],
        failedRemovals: [String: String]
    ) {
        self.prunedDirectoryNames = prunedDirectoryNames
        self.skippedWithPendingOutbox = skippedWithPendingOutbox
        self.failedRemovals = failedRemovals
    }
}

/// Lifecycle transition when ending an active `LocalStore` session (RFC-0001 Amendment 1 §5.2).
public enum SessionEndReason: Sendable, Equatable {
    /// Explicit sign-out: deletes the account directory, unless `forceDiscardOutbox == false`
    /// and unsent outbox entries remain (so the UI can prompt the user first).
    case signOut(forceDiscardOutbox: Bool = false)
    /// Switching to another account or server: closes the database and keeps the directory.
    case switchAccount
    /// Session credentials expired (HTTP 401): closes the database and keeps the directory
    /// (including outbox and read anchors) so re-authentication resumes sending cleanly.
    case expired
}

/// Outcome of `LocalStore.end(_:now:)`.
public enum SessionEndOutcome: Sendable, Equatable {
    case deletedDirectory
    case preservedDirectory
    case signOutBlockedByPendingOutbox(pendingCount: Int)
}

/// Manages per-account database directories inside the app container's `Application Support`
/// directory (never App Group, avoiding `0xdead10cc` termination on suspended SQLite locks).
public struct AccountDirectoryManager: Sendable {
    public typealias FileProtectionApplier = @Sendable (URL) throws -> Void
    public typealias DirectoryRemover = @Sendable (URL) throws -> Void

    public static let databaseFileName = "state.sqlite"
    static let metadataFileName = "directory-meta.json"
    private static let accountsSubdirectory = "HappyClaw/Accounts"

    private struct DirectoryMetadata: Codable, Sendable {
        let lastAccessedAt: TimeInterval
    }

    public let rootDirectory: URL
    private let fileProtectionApplier: FileProtectionApplier
    private let directoryRemover: DirectoryRemover

    public init(
        rootDirectory: URL? = nil,
        fileProtectionApplier: @escaping FileProtectionApplier = AccountDirectoryManager.defaultApplyFileProtection(to:),
        directoryRemover: @escaping DirectoryRemover = AccountDirectoryManager.defaultRemoveDirectory(at:)
    ) throws {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            self.rootDirectory = try Self.defaultAccountsRootURL()
        }
        self.fileProtectionApplier = fileProtectionApplier
        self.directoryRemover = directoryRemover
    }

    /// Resolves `<Application Support>/HappyClaw/Accounts` inside the app container (never App Group).
    public static func defaultAccountsRootURL() throws -> URL {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw LocalStoreError.applicationSupportUnavailable
        }
        return appSupport.appendingPathComponent(accountsSubdirectory, isDirectory: true)
    }

    public func accountDirectoryURL(for account: AccountIdentityKey) -> URL {
        rootDirectory.appendingPathComponent(account.directoryName, isDirectory: true)
    }

    public func databaseFileURL(for account: AccountIdentityKey) -> URL {
        accountDirectoryURL(for: account).appendingPathComponent(Self.databaseFileName, isDirectory: false)
    }

    /// Creates the account directory, applies `completeUntilFirstUserAuthentication` file protection,
    /// excludes it from iCloud backup, and records `lastAccessedAt = now`.
    @discardableResult
    public func prepareDirectory(for account: AccountIdentityKey, now: Date = Date()) throws -> URL {
        let fm = FileManager.default
        let dir = accountDirectoryURL(for: account)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fileProtectionApplier(dir)

        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableDir = dir
        do {
            try mutableDir.setResourceValues(resourceValues)
        } catch {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "LocalStore backup exclusion failed",
                detail: "\(account.directoryName): \(error.localizedDescription)"
            )
        }

        try touchLastAccessed(for: account, now: now)
        return dir
    }

    /// Applies `completeUntilFirstUserAuthentication` to `state.sqlite` and any SQLite WAL/SHM sidecars.
    public func protectDatabaseFiles(for account: AccountIdentityKey) throws {
        let fm = FileManager.default
        let dbURL = databaseFileURL(for: account)
        if fm.fileExists(atPath: dbURL.path) {
            try fileProtectionApplier(dbURL)
        }
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: dbURL.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try fileProtectionApplier(sidecar)
            }
        }
    }

    public func touchLastAccessed(for account: AccountIdentityKey, now: Date = Date()) throws {
        let dir = accountDirectoryURL(for: account)
        let metaURL = dir.appendingPathComponent(Self.metadataFileName, isDirectory: false)
        let encoded = try JSONEncoder().encode(DirectoryMetadata(lastAccessedAt: now.timeIntervalSince1970))
        try encoded.write(to: metaURL, options: [.atomic])
        try fileProtectionApplier(metaURL)
    }

    public func removeAccountDirectory(for account: AccountIdentityKey) throws {
        let dir = accountDirectoryURL(for: account)
        if FileManager.default.fileExists(atPath: dir.path) {
            try directoryRemover(dir)
        }
    }

    /// Opens an inactive or closed account's `state.sqlite` in read-only mode to inspect
    /// how many unsent messages remain in `outbox`. Returns `0` when no database file exists.
    public func pendingOutboxCount(for account: AccountIdentityKey) throws -> Int {
        try pendingOutboxCount(inDirectory: accountDirectoryURL(for: account))
    }

    func pendingOutboxCount(inDirectory directory: URL) throws -> Int {
        let dbURL = directory.appendingPathComponent(Self.databaseFileName, isDirectory: false)
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            return 0
        }
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(1.0)
        let queue = try DatabaseQueue(path: dbURL.path, configuration: config)
        defer { try? queue.close() }
        return try queue.read { db in
            let tableExists = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'outbox')"
            ) ?? false
            guard tableExists else { return 0 }
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outbox") ?? 0
        }
    }

    /// Lists all account directory names currently present under `rootDirectory`.
    public func listAccountDirectoryNames() throws -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return [] }
        let items = try fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        return items.compactMap { url in
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return isDir ? url.lastPathComponent : nil
        }.sorted()
    }

    /// Best-effort pruning of inactive account directories that exceed `policy.maxRetentionAge`
    /// (default 30 days) or exceed `policy.maxRetainedAccounts` (default 3 most recently used).
    ///
    /// - Never deletes `activeDirectoryName`.
    /// - Never silently deletes a directory whose `outbox` still contains unsent messages (reports
    ///   it in `skippedWithPendingOutbox` so callers can notify the user).
    /// - Catches per-directory I/O or read errors into `failedRemovals` and records a diagnostic
    ///   event rather than aborting `LocalStore.open`.
    @discardableResult
    public func pruneInactiveAccounts(
        keeping activeDirectoryName: String?,
        now: Date = Date(),
        policy: AccountDirectoryRetentionPolicy = .default
    ) -> AccountPruneReport {
        let names: [String]
        do {
            names = try listAccountDirectoryNames()
        } catch {
            HCDiagnosticSink.record(
                category: .app,
                level: .warning,
                title: "LocalStore prune listing failed",
                detail: error.localizedDescription
            )
            return AccountPruneReport(
                prunedDirectoryNames: [],
                skippedWithPendingOutbox: [:],
                failedRemovals: [rootDirectory.lastPathComponent: error.localizedDescription]
            )
        }
        guard !names.isEmpty else { return .empty }

        let nowEpoch = now.timeIntervalSince1970
        let cutoff = nowEpoch - policy.maxRetentionAge

        struct Entry {
            let name: String
            let url: URL
            /// `nil` when neither `directory-meta.json` nor the directory modification date is readable.
            let lastAccessedAt: TimeInterval?
        }

        let entries: [Entry] = names.map { name in
            let dir = rootDirectory.appendingPathComponent(name, isDirectory: true)
            let lastAccessed = readLastAccessedAt(in: dir) ?? fallbackModificationTime(of: dir)
            return Entry(name: name, url: dir, lastAccessedAt: lastAccessed)
        }

        var pruned: [String] = []
        var skippedWithPendingOutbox: [String: Int] = [:]
        var failedRemovals: [String: String] = [:]
        var surviving: [Entry] = []

        func attemptPrune(_ candidate: Entry) {
            do {
                let pending = try pendingOutboxCount(inDirectory: candidate.url)
                if pending > 0 {
                    skippedWithPendingOutbox[candidate.name] = pending
                    HCDiagnosticSink.record(
                        category: .app,
                        level: .warning,
                        title: "LocalStore prune skipped account with pending outbox",
                        detail: "\(candidate.name) has \(pending) pending outbox item(s)"
                    )
                    return
                }
                try directoryRemover(candidate.url)
                pruned.append(candidate.name)
            } catch {
                failedRemovals[candidate.name] = error.localizedDescription
                HCDiagnosticSink.record(
                    category: .app,
                    level: .warning,
                    title: "LocalStore prune failed for inactive account",
                    detail: "\(candidate.name): \(error.localizedDescription)"
                )
            }
        }

        for entry in entries {
            if entry.name == activeDirectoryName {
                surviving.append(entry)
                continue
            }
            guard let lastAccessed = entry.lastAccessedAt else {
                // Cannot establish recency: preserve the directory and report instead of deleting.
                HCDiagnosticSink.record(
                    category: .app,
                    level: .warning,
                    title: "LocalStore prune preserved account with unknown last-access time",
                    detail: entry.name
                )
                surviving.append(entry)
                continue
            }
            if lastAccessed < cutoff {
                attemptPrune(entry)
            } else {
                surviving.append(entry)
            }
        }

        if surviving.count > policy.maxRetainedAccounts {
            let ordered = surviving.sorted { lhs, rhs in
                if lhs.name == activeDirectoryName { return true }
                if rhs.name == activeDirectoryName { return false }
                switch (lhs.lastAccessedAt, rhs.lastAccessedAt) {
                case let (l?, r?):
                    if l != r { return l > r }
                    return lhs.name < rhs.name
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                case (.none, .none):
                    return lhs.name < rhs.name
                }
            }
            for victim in ordered.dropFirst(policy.maxRetainedAccounts)
            where victim.name != activeDirectoryName && victim.lastAccessedAt != nil {
                attemptPrune(victim)
            }
        }

        return AccountPruneReport(
            prunedDirectoryNames: pruned.sorted(),
            skippedWithPendingOutbox: skippedWithPendingOutbox,
            failedRemovals: failedRemovals
        )
    }

    private func readLastAccessedAt(in directory: URL) -> TimeInterval? {
        let metaURL = directory.appendingPathComponent(Self.metadataFileName, isDirectory: false)
        guard let data = try? Data(contentsOf: metaURL),
              let decoded = try? JSONDecoder().decode(DirectoryMetadata.self, from: data)
        else {
            return nil
        }
        return decoded.lastAccessedAt
    }

    private func fallbackModificationTime(of directory: URL) -> TimeInterval? {
        let values = try? directory.resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate?.timeIntervalSince1970
    }

    public static func defaultRemoveDirectory(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    /// Applies `FileProtectionType.completeUntilFirstUserAuthentication` without platform `#if os(`.
    /// Only explicit unsupported-operation errors (`featureUnsupported`, POSIX `ENOTSUP`/`EOPNOTSUPP`,
    /// including wrapped as `NSUnderlyingErrorKey`) are treated as no-ops on volumes without iOS
    /// Data Protection class keys; real I/O or permission failures always propagate.
    public static func defaultApplyFileProtection(to url: URL) throws {
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        } catch {
            if isUnsupportedFileProtectionError(error) {
                return
            }
            throw error
        }
    }

    static func isUnsupportedFileProtectionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.featureUnsupported.rawValue {
            return true
        }
        if isUnsupportedPOSIXError(nsError) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isUnsupportedPOSIXError(underlying)
        }
        return false
    }

    private static func isUnsupportedPOSIXError(_ error: NSError) -> Bool {
        guard error.domain == NSPOSIXErrorDomain else { return false }
        let code = Int32(error.code)
        return code == POSIXError.Code.ENOTSUP.rawValue || code == POSIXError.Code.EOPNOTSUPP.rawValue
    }
}
