import Foundation
import Security

/// Abstraction over Security.framework Keychain C APIs so Keychain queries, dual-item storage,
/// iCloud token migration, and SecAccessControl(.userPresence) fallback paths can be unit-tested
/// deterministically without touching or prompting the host login Keychain.
public protocol KeychainSecItemBacking: Sendable {
    func add(_ query: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?)
    func delete(_ query: [String: Any]) -> OSStatus
    func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus)
}

struct SystemKeychainSecItemBacking: KeychainSecItemBacking, Sendable {
    func add(_ query: [String: Any]) -> OSStatus {
        SecItemAdd(query as CFDictionary, nil)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }

    func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) {
        var error: Unmanaged<CFError>?
        guard let control = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            protection,
            .userPresence,
            &error
        ) else {
            let cfError = error?.takeRetainedValue()
            let code = cfError.map { OSStatus(CFErrorGetCode($0)) } ?? errSecParam
            return (nil, code)
        }
        return (control, errSecSuccess)
    }
}

/// Shared App Lock policy state persisted in the unguarded Keychain lock-state item
/// (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, shared access group) and mirrored in
/// `HCSystemSnapshot.appLock`. Reading this item never prompts Face ID / Touch ID; extensions
/// inspect it before issuing any network request.
public struct HCAppLockState: Codable, Equatable, Sendable {
    public let enabled: Bool
    /// Background grace period in seconds (`0` = immediate, `60` = 1 minute, `300` = 5 minutes).
    public let delaySeconds: Int
    /// Wall-clock timestamp recorded when the main app was last active / unlocked.
    /// `nil` while locked or when the lock was just engaged, forcing extensions to fail closed.
    public let lastActiveAt: Date?

    public init(enabled: Bool = false, delaySeconds: Int = 0, lastActiveAt: Date? = nil) {
        self.enabled = enabled
        self.delaySeconds = max(0, delaySeconds)
        self.lastActiveAt = lastActiveAt
    }

    /// Evaluates whether an out-of-process extension (which cannot share `ContinuousClock`) must
    /// require local authentication at `now`. Fails closed when `lastActiveAt` is missing or when
    /// the wall clock was rolled backwards.
    public func requiresAuthentication(at now: Date = Date()) -> Bool {
        guard enabled else { return false }
        guard delaySeconds > 0 else { return true }
        guard let lastActiveAt else { return true }
        let elapsed = now.timeIntervalSince(lastActiveAt)
        return elapsed < 0 || elapsed >= TimeInterval(delaySeconds)
    }

    /// Merges two independent observations of lock state (for example Keychain lock-state item and
    /// App Group snapshot) by taking the stricter policy so a stale or tampered copy cannot weaken
    /// an active lock.
    public static func strictest(_ lhs: HCAppLockState?, _ rhs: HCAppLockState?) -> HCAppLockState? {
        switch (lhs, rhs) {
        case (nil, nil):
            return nil
        case let (state?, nil), let (nil, state?):
            return state
        case let (a?, b?):
            let enabled = a.enabled || b.enabled
            guard enabled else {
                return HCAppLockState(enabled: false, delaySeconds: min(a.delaySeconds, b.delaySeconds), lastActiveAt: nil)
            }
            let delay: Int
            if a.enabled && b.enabled {
                delay = min(a.delaySeconds, b.delaySeconds)
            } else {
                delay = a.enabled ? a.delaySeconds : b.delaySeconds
            }
            // Take the older (or missing) `lastActiveAt` so neither source can extend the grace window.
            let lastActive: Date?
            if a.enabled && b.enabled {
                switch (a.lastActiveAt, b.lastActiveAt) {
                case let (da?, db?):
                    lastActive = da.timeIntervalSinceReferenceDate <= db.timeIntervalSinceReferenceDate ? da : db
                default:
                    lastActive = nil
                }
            } else {
                lastActive = a.enabled ? a.lastActiveAt : b.lastActiveAt
            }
            return HCAppLockState(enabled: true, delaySeconds: delay, lastActiveAt: lastActive)
        }
    }
}

public enum AppLockStorePersistenceIssue: Equatable, Sendable {
    case primaryWriteFailed(String)
    case sharedMirrorWriteFailed(String)
}

public enum AppLockStoreSaveResult: Equatable, Sendable {
    case persisted
    case partiallyPersisted(issues: [AppLockStorePersistenceIssue])
    case failed(issues: [AppLockStorePersistenceIssue])
}

public struct AppLockStoreLoadResult: Equatable, Sendable {
    public let state: HCAppLockState?
    public let isConverged: Bool
    public let convergenceIssues: [AppLockStorePersistenceIssue]

    public init(
        state: HCAppLockState?,
        isConverged: Bool = true,
        convergenceIssues: [AppLockStorePersistenceIssue] = []
    ) {
        self.state = state
        self.isConverged = isConverged
        self.convergenceIssues = convergenceIssues
    }
}

public protocol AppLockStateStoring: Sendable {
    func load() -> HCAppLockState?
    func loadWithStatus() -> AppLockStoreLoadResult
    func save(_ state: HCAppLockState) throws
    func saveWithResult(_ state: HCAppLockState) -> AppLockStoreSaveResult
    func clear()
}

public extension AppLockStateStoring {
    func loadWithStatus() -> AppLockStoreLoadResult {
        AppLockStoreLoadResult(state: load(), isConverged: true, convergenceIssues: [])
    }

    func saveWithResult(_ state: HCAppLockState) -> AppLockStoreSaveResult {
        do {
            try save(state)
            return .persisted
        } catch {
            return .failed(issues: [.primaryWriteFailed(error.localizedDescription)])
        }
    }
}

/// Keychain store dedicated to the non-biometric App Lock state item (RFC-0001 #115 / N7).
/// Uses `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and `kSecAttrSynchronizable = false`,
/// with NO `SecAccessControl` so both the main app and extensions can read lock state silently
/// without prompting biometric UI.
public final class KeychainAppLockStore: AppLockStateStoring, Sendable {
    public static let defaultPrimaryService = "io.happyclaw.applock"
    public static let defaultSharedService = "io.happyclaw.shared.applock"
    public static let defaultAccount = "happyclaw.applock.state"

    private let service: String
    private let accessGroup: String?
    private let account: String
    private let backing: any KeychainSecItemBacking

    public init(
        service: String = KeychainAppLockStore.defaultPrimaryService,
        accessGroup: String? = nil,
        account: String = KeychainAppLockStore.defaultAccount,
        backing: any KeychainSecItemBacking
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.account = account
        self.backing = backing
    }

    /// Returns the shared-access-group lock state store readable by both the main app and extensions,
    /// or `nil` on unsigned/unentitled builds (failing closed via `validatedExtensionAccessGroup`).
    public static func extensionStore(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> KeychainAppLockStore? {
        extensionStore(
            infoDictionary: infoDictionary, bundleIdentifier: bundleIdentifier,
            backing: SystemKeychainSecItemBacking()
        )
    }

    public static func extensionStore(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        backing: any KeychainSecItemBacking
    ) -> KeychainAppLockStore? {
        guard let group = KeychainStore.validatedExtensionAccessGroup(
            in: infoDictionary,
            bundleIdentifier: bundleIdentifier
        ) else {
            return nil
        }
        return KeychainAppLockStore(
            service: defaultSharedService,
            accessGroup: group,
            backing: backing
        )
    }

    /// Default store for the main app: writes to the app's primary Keychain item and mirrors to the
    /// shared extension access group whenever available so Share Extension sees every update.
    public static func defaultAppStore() -> any AppLockStateStoring {
        defaultAppStore(backing: SystemKeychainSecItemBacking())
    }

    public static func defaultAppStore(
        backing: any KeychainSecItemBacking
    ) -> any AppLockStateStoring {
        let primary = KeychainAppLockStore(service: defaultPrimaryService, accessGroup: nil, backing: backing)
        if let shared = extensionStore(backing: backing) {
            return CompositeAppLockStateStore(primary: primary, mirror: shared)
        }
        return primary
    }

    public func save(_ state: HCAppLockState) throws {
        let data = try JSONEncoder().encode(state)
        let addQuery = makeSaveQuery(data: data)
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

    public func load() -> HCAppLockState? {
        let (status, result) = backing.copyMatching(makeLoadQuery())
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(HCAppLockState.self, from: data)
    }

    public func clear() {
        _ = backing.delete(makeDeleteQuery())
    }

    func makeSaveQuery(data: Data) -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrSynchronizable as String: false,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ])
    }

    func makeLoadQuery() -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ])
    }

    func makeDeleteQuery() -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ])
    }

    private func scoped(_ query: [String: Any]) -> [String: Any] {
        guard let accessGroup else { return query }
        var copy = query
        copy[kSecAttrAccessGroup as String] = accessGroup
        return copy
    }
}

/// Writes lock state to both primary and shared extension Keychain items, reading the stricter of the two.
/// Never silently swallows mirror write errors: if either write fails, the failure is surfaced so
/// callers cannot assume extensions observed the updated lock state.
public final class CompositeAppLockStateStore: AppLockStateStoring, Sendable {
    private let primary: any AppLockStateStoring
    private let mirror: any AppLockStateStoring

    public init(primary: any AppLockStateStoring, mirror: any AppLockStateStoring) {
        self.primary = primary
        self.mirror = mirror
    }

    public func load() -> HCAppLockState? {
        HCAppLockState.strictest(primary.load(), mirror.load())
    }

    public func loadWithStatus() -> AppLockStoreLoadResult {
        let primaryState = primary.load()
        let mirrorState = mirror.load()
        let merged = HCAppLockState.strictest(primaryState, mirrorState)
        guard let merged else {
            return AppLockStoreLoadResult(state: nil, isConverged: true, convergenceIssues: [])
        }
        var issues: [AppLockStorePersistenceIssue] = []
        if primaryState != merged {
            issues.append(.primaryWriteFailed("主钥匙串应用锁状态待同步"))
        }
        if mirrorState != merged {
            issues.append(.sharedMirrorWriteFailed("共享应用锁镜像待同步"))
        }
        return AppLockStoreLoadResult(state: merged, isConverged: issues.isEmpty, convergenceIssues: issues)
    }

    public func save(_ state: HCAppLockState) throws {
        let errors = writeBoth(state)
        if let error = errors.primary ?? errors.mirror { throw error }
    }

    public func saveWithResult(_ state: HCAppLockState) -> AppLockStoreSaveResult {
        let errors = writeBoth(state)
        var issues: [AppLockStorePersistenceIssue] = []
        if let error = errors.primary { issues.append(.primaryWriteFailed(error.localizedDescription)) }
        if let error = errors.mirror { issues.append(.sharedMirrorWriteFailed(error.localizedDescription)) }
        if issues.isEmpty { return .persisted }
        return issues.count == 2 ? .failed(issues: issues) : .partiallyPersisted(issues: issues)
    }

    private func writeBoth(_ state: HCAppLockState) -> (primary: (any Error)?, mirror: (any Error)?) {
        var primaryError: (any Error)?
        do { try primary.save(state) } catch { primaryError = error }
        do { try mirror.save(state) } catch { return (primaryError, error) }
        return (primaryError, nil)
    }

    public func clear() {
        primary.clear()
        mirror.clear()
    }
}

public struct APNsDeviceIdentity: Codable, Equatable, Sendable {
    public let deviceId: String
    public var ownerEpoch = 1
    public var prefsRev = 0
    public var startTokenSeq = 0
    public var activityGen = 0
    public var activityTokenSeq = 0

    public init(deviceId: String = UUID().uuidString.lowercased()) {
        self.deviceId = deviceId
    }
}

/// Serialized by the account lifecycle on MainActor. Never mint a replacement on a read error.
@MainActor
public struct APNsIdentityStore {
    private let backing: any KeychainSecItemBacking
    private let suffix: String

    public init(server: String) {
        self.init(server: server, backing: SystemKeychainSecItemBacking())
    }

    public init(server: String, backing: any KeychainSecItemBacking) {
        self.backing = backing
        suffix = APNsIdentityHashing.sha256PrefixHex(server, byteCount: 16)
    }

    private func key(legacy: Bool) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: legacy ? "io.happyclaw.apns.device-binding" : "io.happyclaw.apns.identity",
         kSecAttrAccount as String: (legacy ? "apns.binding." : "apns.identity.") + suffix,
         kSecAttrSynchronizable as String: false]
    }

    private func read(legacy: Bool) throws -> Data? {
        var query = key(legacy: legacy)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, value) = backing.copyMatching(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return data
    }

    private struct Legacy: Decodable {
        struct Summary: Decodable { let policy_revision, policyRevision: Int? }
        let deviceId: String
        let bindingEpoch, prefsRev, startTokenSeq, startTokenOpSeq: Int?
        let activityGen, reconciliationGen, activityTokenSeq: Int?
        let tokenOpSeqByActivityId: [String: Int]?
        let confirmedPolicySummary: Summary?
    }

    public func load(interactive: Bool) throws -> APNsDeviceIdentity {
        let decoder = JSONDecoder()
        var identity: APNsDeviceIdentity
        var migrated = false
        if let data = try read(legacy: false) {
            identity = try decoder.decode(APNsDeviceIdentity.self, from: data)
            if !interactive { return identity }
        } else if let data = try read(legacy: true) {
            let old = try decoder.decode(Legacy.self, from: data)
            identity = APNsDeviceIdentity(deviceId: old.deviceId)
            identity.ownerEpoch = max(1, old.bindingEpoch ?? 1)
            let policy = old.confirmedPolicySummary
            identity.prefsRev = max(0, old.prefsRev ?? 0, policy?.policy_revision ?? 0, policy?.policyRevision ?? 0)
            identity.startTokenSeq = max(0, old.startTokenSeq ?? 0, old.startTokenOpSeq ?? 0)
            identity.activityGen = max(0, old.reconciliationGen ?? 0, old.activityGen ?? 0)
            identity.activityTokenSeq = max(0, old.activityTokenSeq ?? 0, old.tokenOpSeqByActivityId?.values.max() ?? 0)
            migrated = true
        } else {
            identity = APNsDeviceIdentity()
        }
        if interactive { identity.ownerEpoch += 1 }
        try save(identity)
        if migrated { _ = backing.delete(key(legacy: true)) }
        return identity
    }

    public func save(_ identity: APNsDeviceIdentity) throws {
        let data = try JSONEncoder().encode(identity)
        let match = key(legacy: false)
        var query = match
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = backing.add(query)
        if status == errSecDuplicateItem {
            status = backing.update(match, attributes: [kSecValueData as String: data])
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
