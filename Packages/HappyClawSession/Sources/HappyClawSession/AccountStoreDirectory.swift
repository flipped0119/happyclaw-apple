import CryptoKit
import Foundation
import HappyClawCore

/// Errors thrown by `LocalStore` and `AccountDirectoryManager`.
public enum LocalStoreError: Error, Sendable, Equatable {
    case invalidAccountIdentity(reason: String)
    case applicationSupportUnavailable
    case storeClosed
    case invalidCoverageRange(fromSeq: Int, toSeq: Int)
    case corruptedPayload(table: String, key: String)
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

    public static let databaseFileName = "state.sqlite"
    static let metadataFileName = "directory-meta.json"
    private static let accountsSubdirectory = "HappyClaw/Accounts"

    private struct DirectoryMetadata: Codable, Sendable {
        let lastAccessedAt: TimeInterval
    }

    public let rootDirectory: URL
    private let fileProtectionApplier: FileProtectionApplier

    public init(
        rootDirectory: URL? = nil,
        fileProtectionApplier: @escaping FileProtectionApplier = AccountDirectoryManager.defaultApplyFileProtection(to:)
    ) throws {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            self.rootDirectory = try Self.defaultAccountsRootURL()
        }
        self.fileProtectionApplier = fileProtectionApplier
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
        try? mutableDir.setResourceValues(resourceValues)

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
        let fm = FileManager.default
        let dir = accountDirectoryURL(for: account)
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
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

    /// Prunes inactive account directories that exceed `policy.maxRetentionAge` (default 30 days)
    /// or exceed `policy.maxRetainedAccounts` (default 3 most recently used accounts).
    /// Never removes `activeDirectoryName`.
    @discardableResult
    public func pruneInactiveAccounts(
        keeping activeDirectoryName: String?,
        now: Date = Date(),
        policy: AccountDirectoryRetentionPolicy = .default
    ) throws -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return [] }

        let names = try listAccountDirectoryNames()
        let nowEpoch = now.timeIntervalSince1970
        let cutoff = nowEpoch - policy.maxRetentionAge

        struct Entry {
            let name: String
            let url: URL
            let lastAccessedAt: TimeInterval
        }

        let entries: [Entry] = names.map { name in
            let dir = rootDirectory.appendingPathComponent(name, isDirectory: true)
            let lastAccessed = readLastAccessedAt(in: dir) ?? fallbackModificationTime(of: dir) ?? 0
            return Entry(name: name, url: dir, lastAccessedAt: lastAccessed)
        }

        var pruned: [String] = []
        var surviving: [Entry] = []

        for entry in entries {
            if entry.name == activeDirectoryName {
                surviving.append(entry)
                continue
            }
            if entry.lastAccessedAt < cutoff {
                try fm.removeItem(at: entry.url)
                pruned.append(entry.name)
            } else {
                surviving.append(entry)
            }
        }

        if surviving.count > policy.maxRetainedAccounts {
            let ordered = surviving.sorted { lhs, rhs in
                if lhs.name == activeDirectoryName { return true }
                if rhs.name == activeDirectoryName { return false }
                if lhs.lastAccessedAt != rhs.lastAccessedAt {
                    return lhs.lastAccessedAt > rhs.lastAccessedAt
                }
                return lhs.name < rhs.name
            }
            for victim in ordered.dropFirst(policy.maxRetainedAccounts) where victim.name != activeDirectoryName {
                try fm.removeItem(at: victim.url)
                pruned.append(victim.name)
            }
        }

        return pruned.sorted()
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

    /// Applies `FileProtectionType.completeUntilFirstUserAuthentication` without platform `#if os(`.
    /// On platforms/volumes that do not support iOS Data Protection class keys (e.g. macOS APFS),
    /// unsupported-operation errors are treated as no-ops while real filesystem errors propagate.
    public static func defaultApplyFileProtection(to url: URL) throws {
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        } catch let error as NSError {
            let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
            let notSup = Int(POSIXError.Code.ENOTSUP.rawValue)
            let opNotSup = Int(POSIXError.Code.EOPNOTSUPP.rawValue)
            let isUnsupported =
                (error.domain == NSCocoaErrorDomain && (
                    error.code == CocoaError.featureUnsupported.rawValue ||
                    error.code == CocoaError.fileWriteUnknown.rawValue
                )) ||
                (error.domain == NSPOSIXErrorDomain && (
                    error.code == notSup || error.code == opNotSup
                )) ||
                (underlying?.domain == NSPOSIXErrorDomain && (
                    underlying?.code == notSup || underlying?.code == opNotSup
                ))
            if isUnsupported {
                return
            }
            throw error
        }
    }
}
