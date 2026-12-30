import Foundation
import Security

public struct ServerCredentials: Codable, Sendable, Equatable {
    public let serverURL: String
    public let username: String
    public let sessionToken: String

    public init(serverURL: String, username: String, sessionToken: String) {
        self.serverURL = serverURL
        self.username = username
        self.sessionToken = sessionToken
    }
}

/// Server address and username synced across the user's devices via iCloud Keychain (RFC-0001 #115 / 5.7).
/// Deliberately excludes `sessionToken`: every device authenticates or pairs independently.
public struct SyncedServerProfile: Codable, Sendable, Equatable {
    public let serverURL: String
    public let username: String

    public init(serverURL: String, username: String) {
        self.serverURL = serverURL
        self.username = username
    }
}

/// Outcome of saving or migrating credentials under `SecAccessControl(.userPresence)`.
public enum KeychainProtectionOutcome: Equatable, Sendable {
    /// Stored in the device-only item protected by `SecAccessControl(.userPresence)`.
    case userPresenceProtected
    /// Stored in the standard local device-only item (`AfterFirstUnlockThisDeviceOnly`, no biometric prompt).
    case deviceOnlyStandard
    /// Environment lacks Data Protection Keychain / access-control support (e.g. unsigned builds or
    /// macOS without `keychain-access-groups` entitlement); fell back safely to `WhenUnlockedThisDeviceOnly`
    /// without signing the user out.
    case deviceOnlyFallback(OSStatus)
    /// No credentials were stored to migrate.
    case noCredentials
}

/// Outcome of the startup migration that purges legacy iCloud-synced session tokens (RFC-0001 #115 / 5.7).
public enum LegacyICloudTokenMigrationResult: Equatable, Sendable {
    /// No legacy `kSecAttrSynchronizable = true` token item existed.
    case notNeeded
    /// Migrated the legacy iCloud credentials to a local `ThisDeviceOnly` item, synced only the
    /// server URL + username profile to iCloud, and deleted the legacy iCloud token item.
    case migratedToLocalAndPurgedICloudToken(SyncedServerProfile)
    /// Local credentials were already present; synced the profile (when readable) and deleted the
    /// legacy iCloud token item.
    case purgedICloudTokenKeptLocal(SyncedServerProfile?)
    /// Failed to persist the legacy credentials locally before deleting the iCloud copy; the legacy
    /// item was left untouched to avoid unexpectedly signing out the current device.
    case failed(OSStatus)
}

/// Outcome of reading the saved session credentials (RFC-0001 R0-6.5).
///
/// `.unavailable` is not "signed out": the item may exist but the Keychain could not be read yet,
/// typically before the first unlock after a reboot (`errSecInteractionNotAllowed`). Callers keep
/// restoring and read again once protected data becomes available.
public enum CredentialReadResult: Equatable, Sendable {
    case found(ServerCredentials)
    case absent
    case unavailable(OSStatus)

    public var credentials: ServerCredentials? {
        if case let .found(credentials) = self { return credentials }
        return nil
    }
}

public protocol CredentialStoring: Sendable {
    func readCredentials(authenticationContext: AnyObject?) -> CredentialReadResult
    func save(_ credentials: ServerCredentials) throws
    func save(_ credentials: ServerCredentials, synchronizable: Bool) throws
    func save(_ credentials: ServerCredentials, synchronizable: Bool, requireUserPresence: Bool) throws
    func load() -> ServerCredentials?
    func load(authenticationContext: AnyObject?) -> ServerCredentials?
    func loadUnprotected() -> ServerCredentials?
    func loadProtected(authenticationContext: AnyObject?) -> ServerCredentials?
    var hasProtectedCredentials: Bool { get }
    func clear()
    func clearUnprotectedCredentials()
    func setSynchronizable(_ enabled: Bool) throws
    var isSynchronizableStored: Bool { get }
    func loadSyncedProfile() -> SyncedServerProfile?
    @discardableResult
    func setUserPresenceProtection(_ enabled: Bool, authenticationContext: AnyObject?) throws -> KeychainProtectionOutcome
    @discardableResult
    func migrateLegacySynchronizableCredentials() -> LegacyICloudTokenMigrationResult
}

public extension CredentialStoring {
    func readCredentials(authenticationContext: AnyObject?) -> CredentialReadResult {
        load(authenticationContext: authenticationContext).map(CredentialReadResult.found) ?? .absent
    }

    func save(_ credentials: ServerCredentials, synchronizable: Bool) throws {
        try save(credentials)
    }

    func save(_ credentials: ServerCredentials, synchronizable: Bool, requireUserPresence: Bool) throws {
        try save(credentials, synchronizable: synchronizable)
    }

    func load(authenticationContext: AnyObject?) -> ServerCredentials? {
        load()
    }

    func loadUnprotected() -> ServerCredentials? {
        load()
    }

    func loadProtected(authenticationContext: AnyObject?) -> ServerCredentials? {
        nil
    }

    var hasProtectedCredentials: Bool { false }

    func clearUnprotectedCredentials() {
        clear()
    }

    func setSynchronizable(_ enabled: Bool) throws {}

    var isSynchronizableStored: Bool { false }

    func loadSyncedProfile() -> SyncedServerProfile? { nil }

    @discardableResult
    func setUserPresenceProtection(_ enabled: Bool, authenticationContext: AnyObject?) throws -> KeychainProtectionOutcome {
        load() == nil ? .noCredentials : .deviceOnlyStandard
    }

    @discardableResult
    func migrateLegacySynchronizableCredentials() -> LegacyICloudTokenMigrationResult {
        .notNeeded
    }
}

public final class KeychainStore: CredentialStoring, Sendable {
    static let unprotectedAccount = "happyclaw.primary.credentials"
    static let protectedAccount = "happyclaw.protected.credentials"
    static let syncedProfileAccount = "happyclaw.synced.profile"

    private let service: String
    private let accessGroup: String?
    private let allowDeviceOnlyFallback: Bool
    private let backing: any KeychainSecItemBacking

    public convenience init() {
        self.init(backing: SystemKeychainSecItemBacking())
    }

    public init(
        service: String = "io.happyclaw.ios",
        accessGroup: String? = nil,
        allowDeviceOnlyFallback: Bool = true,
        backing: any KeychainSecItemBacking
    ) {
        self.accessGroup = accessGroup
        self.service = service
        self.allowDeviceOnlyFallback = allowDeviceOnlyFallback
        self.backing = backing
    }

    /// Strictly fail-closed validation for the shared Keychain access group (`<AppIdentifierPrefix>.<BaseBundleID>.shared`).
    /// Prevents unsigned/ad-hoc Simulator builds where `$(AppIdentifierPrefix)` expands to empty string from hitting
    /// `errSecMissingEntitlement (-34018)` when mirroring credentials for the Share Extension.
    public static func validatedExtensionAccessGroup(
        in infoDictionary: [String: Any]?,
        bundleIdentifier: String?
    ) -> String? {
        guard let infoDictionary,
              let rawGroup = infoDictionary["HappyClawKeychainGroup"] as? String,
              let rawBundleID = bundleIdentifier else {
            return nil
        }
        let group = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !group.isEmpty,
              !trimmedBundleID.isEmpty,
              !group.contains("$("),
              !trimmedBundleID.contains("$(") else {
            return nil
        }

        let baseBundleID: String
        if trimmedBundleID.hasSuffix(".share") {
            baseBundleID = String(trimmedBundleID.dropLast(".share".count))
        } else if infoDictionary["NSExtension"] != nil,
                  let lastDot = trimmedBundleID.lastIndex(of: ".") {
            baseBundleID = String(trimmedBundleID[..<lastDot])
        } else {
            baseBundleID = trimmedBundleID
        }
        guard !baseBundleID.isEmpty else { return nil }

        let requiredSuffix = ".\(baseBundleID).shared"
        guard group.hasSuffix(requiredSuffix) else { return nil }

        let prefix = group.dropLast(requiredSuffix.count)
        guard !prefix.isEmpty,
              !prefix.contains("."),
              prefix.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }
        return group
    }

    /// Shared extension credential store (fail-closed: never falls back to plaintext when user-presence protection is requested).
    public static func extensionStore(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> KeychainStore? {
        extensionStore(
            infoDictionary: infoDictionary, bundleIdentifier: bundleIdentifier,
            backing: SystemKeychainSecItemBacking()
        )
    }

    public static func extensionStore(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        backing: any KeychainSecItemBacking
    ) -> KeychainStore? {
        guard let group = validatedExtensionAccessGroup(
            in: infoDictionary,
            bundleIdentifier: bundleIdentifier
        ) else { return nil }
        return KeychainStore(
            service: "io.happyclaw.shared.credentials",
            accessGroup: group,
            allowDeviceOnlyFallback: false,
            backing: backing
        )
    }

    public func save(_ credentials: ServerCredentials) throws {
        try save(credentials, synchronizable: false, requireUserPresence: false)
    }

    public func save(_ credentials: ServerCredentials, synchronizable: Bool) throws {
        try save(credentials, synchronizable: synchronizable, requireUserPresence: false)
    }

    /// Persists credentials strictly to `ThisDeviceOnly` storage (never syncing the session token
    /// to iCloud). When `synchronizable` is `true`, only `SyncedServerProfile(serverURL, username)`
    /// is synced to iCloud Keychain, and any legacy iCloud-synced token item is purged.
    public func save(_ credentials: ServerCredentials, synchronizable: Bool, requireUserPresence: Bool) throws {
        _ = try saveWithOutcome(
            credentials,
            synchronizable: synchronizable,
            requireUserPresence: requireUserPresence
        )
    }

    @discardableResult
    public func saveWithOutcome(
        _ credentials: ServerCredentials,
        synchronizable: Bool,
        requireUserPresence: Bool
    ) throws -> KeychainProtectionOutcome {
        let data = try JSONEncoder().encode(credentials)
        let profile = SyncedServerProfile(serverURL: credentials.serverURL, username: credentials.username)
        let outcome: KeychainProtectionOutcome

        if requireUserPresence {
            let protectedOutcome = try saveProtectedData(data, profile: profile)
            outcome = protectedOutcome
            switch protectedOutcome {
            case .userPresenceProtected:
                // Remove unprotected plaintext copy only after the protected item is safely written.
                _ = backing.delete(makeDeleteUnprotectedQuery(synchronizable: false))
            case .deviceOnlyFallback:
                // Fallback already replaced the unprotected item with WhenUnlockedThisDeviceOnly.
                _ = backing.delete(makeDeleteProtectedQuery())
            case .deviceOnlyStandard, .noCredentials:
                break
            }
        } else {
            try upsertLocalItem(
                account: Self.unprotectedAccount,
                data: data,
                accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            )
            _ = backing.delete(makeDeleteProtectedQuery())
            outcome = .deviceOnlyStandard
        }

        // 5.7: Never leave a legacy iCloud-synced token item behind.
        _ = backing.delete(makeDeleteUnprotectedQuery(synchronizable: true))

        if synchronizable {
            try saveSyncedProfile(profile)
        } else {
            clearSyncedProfile()
        }
        return outcome
    }

    public func load() -> ServerCredentials? {
        load(authenticationContext: nil)
    }

    public func readCredentials(authenticationContext: AnyObject?) -> CredentialReadResult {
        if let credentials = load(authenticationContext: authenticationContext) {
            return .found(credentials)
        }
        // The unprotected item carries no access control, so `errSecInteractionNotAllowed` here means
        // data protection: the device has not been unlocked since boot, or a `WhenUnlocked` fallback
        // item is read while the device is locked. Either way the item may exist; retry later.
        // App Lock accounts keep only the protected item, so probe its existence too: its
        // attributes-only query is equally blocked by data protection before the first unlock.
        for query in [makeLoadUnprotectedQuery(synchronizable: false), makeProtectedExistenceQuery()] {
            let (status, _) = backing.copyMatching(query)
            if status == errSecInteractionNotAllowed {
                return .unavailable(status)
            }
        }
        return .absent
    }

    public func load(authenticationContext: AnyObject?) -> ServerCredentials? {
        if let protected = loadProtected(authenticationContext: authenticationContext) {
            return protected
        }
        if let local = loadUnprotected() {
            return local
        }
        // When protected credentials exist but could not be read (e.g. non-interactive nil context),
        // do not fall through into legacy migration or alter stored state.
        if hasProtectedCredentials {
            return nil
        }
        // Seamless upgrade path: if a legacy iCloud token exists before explicit startup migration
        // ran, migrate it to local ThisDeviceOnly storage and purge the iCloud token immediately.
        switch migrateLegacySynchronizableCredentials() {
        case .migratedToLocalAndPurgedICloudToken:
            return loadUnprotected()
        case .notNeeded, .purgedICloudTokenKeptLocal, .failed:
            return nil
        }
    }

    /// Reads only the local non-biometric credential item without touching `SecAccessControl(.userPresence)`.
    public func loadUnprotected() -> ServerCredentials? {
        loadDecoded(ServerCredentials.self, query: makeLoadUnprotectedQuery(synchronizable: false))
    }

    /// Reads the `SecAccessControl(.userPresence)` credential item.
    /// When `authenticationContext` is `nil`, queries strictly non-interactively
    /// (`kSecUseAuthenticationUISkip`) so calling without an evaluated `LAContext` never blocks
    /// the main thread with a biometric/passcode prompt and never deletes any stored item.
    public func loadProtected(authenticationContext: AnyObject?) -> ServerCredentials? {
        loadDecoded(
            ServerCredentials.self,
            query: makeLoadProtectedQuery(authenticationContext: authenticationContext)
        )
    }

    /// Checks whether a `SecAccessControl(.userPresence)` credential item exists without reading
    /// `kSecValueData`, so calling this never triggers biometric UI.
    public var hasProtectedCredentials: Bool {
        let (status, _) = backing.copyMatching(makeProtectedExistenceQuery())
        return status == errSecSuccess
    }

    /// Reads non-secret `(serverURL, username)` metadata stored in `kSecAttrGeneric` on the
    /// protected credential item via an attributes-only query (`kSecReturnAttributes`), never
    /// triggering biometric UI or exposing `sessionToken`.
    public func loadProtectedProfileMetadata() -> SyncedServerProfile? {
        let (status, result) = backing.copyMatching(makeProtectedExistenceQuery())
        guard status == errSecSuccess,
              let attributes = result as? [String: Any],
              let metadata = attributes[kSecAttrGeneric as String] as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(SyncedServerProfile.self, from: metadata)
    }

    public var isSynchronizableStored: Bool {
        loadSyncedProfile() != nil
    }

    /// Syncs ONLY `(serverURL, username)` to iCloud Keychain when enabled, or removes the synced
    /// profile when disabled. Works even when App Lock is active (only the protected credential
    /// item exists) by reading non-secret metadata attributes without triggering biometric UI.
    /// Also purges any legacy iCloud token item.
    public func setSynchronizable(_ enabled: Bool) throws {
        _ = migrateLegacySynchronizableCredentials()
        if enabled {
            if let existing = loadUnprotected() {
                try saveSyncedProfile(SyncedServerProfile(serverURL: existing.serverURL, username: existing.username))
            } else if let protectedProfile = loadProtectedProfileMetadata() {
                try saveSyncedProfile(protectedProfile)
            } else if let existingProfile = loadSyncedProfile() {
                try saveSyncedProfile(existingProfile)
            }
        } else {
            clearSyncedProfile()
        }
        _ = backing.delete(makeDeleteUnprotectedQuery(synchronizable: true))
    }

    public func loadSyncedProfile() -> SyncedServerProfile? {
        loadDecoded(SyncedServerProfile.self, query: makeLoadSyncedProfileQuery())
    }

    /// Saves ONLY server URL and username (never session tokens) into iCloud Keychain.
    public func saveSyncedProfile(_ profile: SyncedServerProfile) throws {
        let data = try JSONEncoder().encode(profile)
        let addQuery = makeSaveSyncedProfileQuery(data: data)
        var status = backing.add(addQuery)
        if status == errSecDuplicateItem {
            var match = addQuery
            match.removeValue(forKey: kSecValueData as String)
            match.removeValue(forKey: kSecAttrAccessible as String)
            status = backing.update(match, attributes: [kSecValueData as String: data])
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    public func clearSyncedProfile() {
        _ = backing.delete(makeDeleteSyncedProfileQuery())
    }

    /// Switches stored credentials between `SecAccessControl(.userPresence)` and standard local
    /// `AfterFirstUnlockThisDeviceOnly` protection.
    @discardableResult
    public func setUserPresenceProtection(
        _ enabled: Bool,
        authenticationContext: AnyObject? = nil
    ) throws -> KeychainProtectionOutcome {
        let keepSyncedProfile = isSynchronizableStored
        if enabled {
            if hasProtectedCredentials {
                // Ensure any stale plaintext copy is removed.
                _ = backing.delete(makeDeleteUnprotectedQuery(synchronizable: false))
                return .userPresenceProtected
            }
            guard let credentials = loadUnprotected() else {
                return .noCredentials
            }
            return try saveWithOutcome(
                credentials,
                synchronizable: keepSyncedProfile,
                requireUserPresence: true
            )
        } else {
            if let existing = loadUnprotected(), !hasProtectedCredentials {
                _ = existing
                return .deviceOnlyStandard
            }
            if hasProtectedCredentials {
                guard let credentials = loadProtected(authenticationContext: authenticationContext) else {
                    // Fail closed without deleting protected credentials when non-interactive or
                    // unauthenticated read cannot unlock the item.
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
                }
                return try saveWithOutcome(
                    credentials,
                    synchronizable: keepSyncedProfile,
                    requireUserPresence: false
                )
            }
            guard let credentials = loadUnprotected() else {
                return .noCredentials
            }
            return try saveWithOutcome(
                credentials,
                synchronizable: keepSyncedProfile,
                requireUserPresence: false
            )
        }
    }

    /// Removes only unprotected plaintext credential items (used when App Lock engages so extensions
    /// cannot read a plaintext token while locked).
    public func clearUnprotectedCredentials() {
        _ = backing.delete(makeDeleteUnprotectedQuery(synchronizable: false))
        _ = backing.delete(makeDeleteUnprotectedQuery(synchronizable: true))
    }

    /// 5.7 startup migration: detects any legacy iCloud-synced credential item containing a session
    /// token, preserves it locally on this device (`ThisDeviceOnly`) if no local copy exists,
    /// migrates `(serverURL, username)` to the token-free synced profile item, and deletes the
    /// legacy iCloud token item.
    @discardableResult
    public func migrateLegacySynchronizableCredentials() -> LegacyICloudTokenMigrationResult {
        // RFC-0003 P0-3: the app has not written synchronizable credential items for several
        // releases, so once the real Keychain reports none, later calls in the same process
        // (cold launch runs this 2-3 times on the main actor) skip the IPC round-trip.
        let memoKey = legacyMigrationMemoKey
        if let memoKey, Self.legacyMigrationNotNeededKeys.withLock({ $0.contains(memoKey) }) {
            return .notNeeded
        }
        let legacyQuery = makeLoadUnprotectedQuery(synchronizable: true)
        let (status, result) = backing.copyMatching(legacyQuery)
        guard status == errSecSuccess else {
            if status == errSecItemNotFound, let memoKey {
                Self.legacyMigrationNotNeededKeys.withLock { _ = $0.insert(memoKey) }
            }
            return .notNeeded
        }
        let legacyCredentials: ServerCredentials? = (result as? Data).flatMap {
            try? JSONDecoder().decode(ServerCredentials.self, from: $0)
        }
        let profile = legacyCredentials.map {
            SyncedServerProfile(serverURL: $0.serverURL, username: $0.username)
        }

        let alreadyHasLocal = hasProtectedCredentials || loadUnprotected() != nil
        if !alreadyHasLocal, let legacyCredentials {
            do {
                let localData = try JSONEncoder().encode(legacyCredentials)
                try upsertLocalItem(
                    account: Self.unprotectedAccount,
                    data: localData,
                    accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                )
            } catch let error as NSError {
                return .failed(OSStatus(error.code))
            }
        }

        if let profile {
            try? saveSyncedProfile(profile)
        }

        _ = backing.delete(makeDeleteUnprotectedQuery(synchronizable: true))

        if !alreadyHasLocal, let profile {
            return .migratedToLocalAndPurgedICloudToken(profile)
        }
        return .purgedICloudTokenKeptLocal(profile)
    }

    /// Process-wide memo of real-Keychain scopes known to hold no legacy synchronizable item.
    /// Injected test backings are never memoized.
    private static let legacyMigrationNotNeededKeys = LegacyMigrationMemo()

    private final class LegacyMigrationMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: Set<String> = []
        func withLock<R>(_ body: (inout Set<String>) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&keys)
        }
    }

    private var legacyMigrationMemoKey: String? {
        guard backing is SystemKeychainSecItemBacking else { return nil }
        return "\(service)|\(accessGroup ?? "")"
    }

    public func clear() {
        _ = backing.delete(makeDeleteQuery())
        _ = backing.delete(makeDeleteProtectedQuery())
        clearSyncedProfile()
    }

    // MARK: - Query Builders (internal for unit tests)

    func makeSaveQuery(data: Data, synchronizable: Bool) -> [String: Any] {
        // Credentials are ALWAYS device-local (`synchronizable: false`); parameter kept only for
        // backward-compatible query inspection and strictly forces `ThisDeviceOnly` for credentials.
        _ = synchronizable
        return makeSaveLocalQuery(
            account: Self.unprotectedAccount,
            data: data,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
    }

    func makeSaveLocalQuery(account: String, data: Data, accessible: CFString) -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrSynchronizable as String: false,
            kSecAttrAccessible as String: accessible,
        ])
    }

    func makeSaveProtectedQuery(
        data: Data,
        profile: SyncedServerProfile? = nil,
        accessControl: SecAccessControl
    ) -> [String: Any] {
        // Security.framework forbids combining `kSecAttrAccessControl` with `kSecAttrAccessible`.
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.protectedAccount,
            kSecValueData as String: data,
            kSecAttrSynchronizable as String: false,
            kSecAttrAccessControl as String: accessControl,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let profile, let metadata = try? JSONEncoder().encode(profile) {
            query[kSecAttrGeneric as String] = metadata
        }
        return scoped(query)
    }

    func makeSaveSyncedProfileQuery(data: Data) -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.syncedProfileAccount,
            kSecValueData as String: data,
            kSecAttrSynchronizable as String: true,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ])
    }

    func makeLoadQuery(synchronizable: Bool) -> [String: Any] {
        makeLoadUnprotectedQuery(synchronizable: synchronizable)
    }

    func makeLoadUnprotectedQuery(synchronizable: Bool) -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.unprotectedAccount,
            kSecAttrSynchronizable as String: synchronizable,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ])
    }

    func makeLoadProtectedQuery(authenticationContext: AnyObject?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.protectedAccount,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let authenticationContext {
            query[kSecUseAuthenticationContext as String] = authenticationContext
        } else {
            // Never trigger system biometric/passcode prompts when no evaluated LAContext is provided.
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip
        }
        return scoped(query)
    }

    func makeProtectedExistenceQuery() -> [String: Any] {
        // Returning attributes without `kSecReturnData` checks existence without prompting userPresence.
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.protectedAccount,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ])
    }

    func makeLoadSyncedProfileQuery() -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.syncedProfileAccount,
            kSecAttrSynchronizable as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ])
    }

    func makeDeleteQuery() -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.unprotectedAccount,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ])
    }

    func makeDeleteUnprotectedQuery(synchronizable: Bool) -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.unprotectedAccount,
            kSecAttrSynchronizable as String: synchronizable,
        ])
    }

    func makeDeleteProtectedQuery() -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.protectedAccount,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
        ])
    }

    func makeDeleteSyncedProfileQuery() -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.syncedProfileAccount,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ])
    }

    // MARK: - Private helpers

    private func saveProtectedData(_ data: Data, profile: SyncedServerProfile) throws -> KeychainProtectionOutcome {
        let (accessControl, createStatus) = backing.createUserPresenceAccessControl(
            protection: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        )
        guard let accessControl, createStatus == errSecSuccess else {
            if Self.isAccessControlEnvironmentUnsupported(createStatus) {
                return try handleProtectedUnsupported(data: data, status: createStatus)
            }
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(createStatus))
        }

        let addQuery = makeSaveProtectedQuery(data: data, profile: profile, accessControl: accessControl)
        var status = backing.add(addQuery)
        if status == errSecDuplicateItem {
            // Re-replace to ensure the latest `SecAccessControl` flags and metadata are applied cleanly.
            _ = backing.delete(makeDeleteProtectedQuery())
            status = backing.add(addQuery)
        }
        if status == errSecSuccess {
            return .userPresenceProtected
        }
        if Self.isAccessControlEnvironmentUnsupported(status) {
            return try handleProtectedUnsupported(data: data, status: status)
        }
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }

    private func handleProtectedUnsupported(data: Data, status: OSStatus) throws -> KeychainProtectionOutcome {
        guard allowDeviceOnlyFallback else {
            // Extension store must fail closed: clear any plaintext copy and refuse fallback.
            _ = backing.delete(makeDeleteUnprotectedQuery(synchronizable: false))
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        try upsertLocalItem(
            account: Self.unprotectedAccount,
            data: data,
            accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        )
        return .deviceOnlyFallback(status)
    }

    private static func isAccessControlEnvironmentUnsupported(_ status: OSStatus) -> Bool {
        // Never treat `errSecParam` as environment unsupported; it signals a query construction bug.
        status == errSecMissingEntitlement || status == errSecUnimplemented
    }

    private func upsertLocalItem(account: String, data: Data, accessible: CFString) throws {
        let addQuery = makeSaveLocalQuery(account: account, data: data, accessible: accessible)
        var status = backing.add(addQuery)
        if status == errSecDuplicateItem {
            var match = addQuery
            match.removeValue(forKey: kSecValueData as String)
            match.removeValue(forKey: kSecAttrAccessible as String)
            status = backing.update(match, attributes: [
                kSecValueData as String: data,
                kSecAttrAccessible as String: accessible,
            ])
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private func scoped(_ query: [String: Any]) -> [String: Any] {
        guard let accessGroup else { return query }
        var query = query
        query[kSecAttrAccessGroup as String] = accessGroup
        return query
    }

    private func loadDecoded<T: Decodable>(_ type: T.Type, query: [String: Any]) -> T? {
        let (status, result) = backing.copyMatching(query)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }
}
