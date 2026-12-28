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

public struct SystemKeychainSecItemBacking: KeychainSecItemBacking, Sendable {
    public init() {}

    public func add(_ query: [String: Any]) -> OSStatus {
        SecItemAdd(query as CFDictionary, nil)
    }

    public func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    public func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    public func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }

    public func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) {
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

public protocol AppLockStateStoring: Sendable {
    func load() -> HCAppLockState?
    func save(_ state: HCAppLockState) throws
    func clear()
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
        backing: any KeychainSecItemBacking = SystemKeychainSecItemBacking()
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
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        backing: any KeychainSecItemBacking = SystemKeychainSecItemBacking()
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
    public static func defaultAppStore(
        backing: any KeychainSecItemBacking = SystemKeychainSecItemBacking()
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

    public func save(_ state: HCAppLockState) throws {
        var primaryError: (any Error)?
        do {
            try primary.save(state)
        } catch {
            primaryError = error
        }
        var mirrorError: (any Error)?
        do {
            try mirror.save(state)
        } catch {
            mirrorError = error
        }
        if let primaryError {
            throw primaryError
        }
        if let mirrorError {
            throw mirrorError
        }
    }

    public func clear() {
        primary.clear()
        mirror.clear()
    }
}

// MARK: - Device-Only APNs Binding Record & Keychain Store (RFC-0002 §2.3)

/// Complete local non-synchronizable installation & binding recovery record scoped per
/// normalized server URL (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, `kSecAttrSynchronizable = false`).
public struct APNsPersistedBindingRecord: Codable, Equatable, Sendable {
    public var normalizedServerURL: String
    public var deviceId: String
    public var deviceSecret: String
    public var bindingEpoch: Int
    public var userId: String?
    public var accountHash: String?
    public var bindingId: String?
    public var bindingTag: String?
    public var serverGeneration: Int?
    public var confirmedPolicySummary: ConfirmedDevicePolicy?
    public var minAllowedPrivacyEpoch: Int
    public var startTokenOpSeq: Int
    public var tokenOpSeqByActivityId: [String: Int]
    public var reconciliationGen: Int
    /// Ordinary APNs `registration_id` values scoped by `"\(normalizedServerURL)|\(bindingId)|\(token)"`.
    public var ordinaryRegistrationIdsByScopeKey: [String: String]

    public init(
        normalizedServerURL: String,
        deviceId: String = UUID().uuidString.lowercased(),
        deviceSecret: String = APNsIdentityHashing.generateDeviceSecretHex(),
        bindingEpoch: Int = 1,
        userId: String? = nil,
        accountHash: String? = nil,
        bindingId: String? = nil,
        bindingTag: String? = nil,
        serverGeneration: Int? = nil,
        confirmedPolicySummary: ConfirmedDevicePolicy? = nil,
        minAllowedPrivacyEpoch: Int = 1,
        startTokenOpSeq: Int = 0,
        tokenOpSeqByActivityId: [String: Int] = [:],
        reconciliationGen: Int = 0,
        ordinaryRegistrationIdsByScopeKey: [String: String] = [:]
    ) {
        self.normalizedServerURL = normalizedServerURL
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
        self.bindingEpoch = max(1, bindingEpoch)
        self.userId = userId
        self.accountHash = accountHash
        self.bindingId = bindingId
        self.bindingTag = bindingTag
        self.serverGeneration = serverGeneration
        self.confirmedPolicySummary = confirmedPolicySummary
        self.minAllowedPrivacyEpoch = min(
            max(minAllowedPrivacyEpoch, HCFleetLocalPrivacyGate.minPrivacyEpoch),
            HCFleetLocalPrivacyGate.maxPrivacyEpoch
        )
        self.startTokenOpSeq = max(0, startTokenOpSeq)
        self.tokenOpSeqByActivityId = tokenOpSeqByActivityId
        self.reconciliationGen = max(0, reconciliationGen)
        self.ordinaryRegistrationIdsByScopeKey = ordinaryRegistrationIdsByScopeKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.normalizedServerURL = try c.decode(String.self, forKey: .normalizedServerURL)
        self.deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? UUID().uuidString.lowercased()
        self.deviceSecret = try c.decodeIfPresent(String.self, forKey: .deviceSecret) ?? APNsIdentityHashing.generateDeviceSecretHex()
        self.bindingEpoch = max(1, try c.decodeIfPresent(Int.self, forKey: .bindingEpoch) ?? 1)
        self.userId = try c.decodeIfPresent(String.self, forKey: .userId)
        self.accountHash = try c.decodeIfPresent(String.self, forKey: .accountHash)
        self.bindingId = try c.decodeIfPresent(String.self, forKey: .bindingId)
        self.bindingTag = try c.decodeIfPresent(String.self, forKey: .bindingTag)
        self.serverGeneration = try c.decodeIfPresent(Int.self, forKey: .serverGeneration)
        self.confirmedPolicySummary = try c.decodeIfPresent(ConfirmedDevicePolicy.self, forKey: .confirmedPolicySummary)
        let decodedMinEpoch = try c.decodeIfPresent(Int.self, forKey: .minAllowedPrivacyEpoch) ?? 1
        self.minAllowedPrivacyEpoch = min(
            max(decodedMinEpoch, HCFleetLocalPrivacyGate.minPrivacyEpoch),
            HCFleetLocalPrivacyGate.maxPrivacyEpoch
        )
        self.startTokenOpSeq = max(0, try c.decodeIfPresent(Int.self, forKey: .startTokenOpSeq) ?? 0)
        self.tokenOpSeqByActivityId = try c.decodeIfPresent([String: Int].self, forKey: .tokenOpSeqByActivityId) ?? [:]
        self.reconciliationGen = max(0, try c.decodeIfPresent(Int.self, forKey: .reconciliationGen) ?? 0)
        self.ordinaryRegistrationIdsByScopeKey = try c.decodeIfPresent([String: String].self, forKey: .ordinaryRegistrationIdsByScopeKey) ?? [:]
    }

    public static func ordinaryRegistrationScopeKey(
        normalizedServerURL: String,
        bindingId: String,
        token: String
    ) -> String {
        "\(normalizedServerURL)|\(bindingId)|\(token)"
    }

    public func ordinaryRegistrationId(bindingId: String, token: String) -> String? {
        ordinaryRegistrationIdsByScopeKey[
            Self.ordinaryRegistrationScopeKey(
                normalizedServerURL: normalizedServerURL,
                bindingId: bindingId,
                token: token
            )
        ]
    }

    public mutating func setOrdinaryRegistrationId(
        _ registrationId: String?,
        bindingId: String,
        token: String
    ) {
        let key = Self.ordinaryRegistrationScopeKey(
            normalizedServerURL: normalizedServerURL,
            bindingId: bindingId,
            token: token
        )
        if let registrationId, !registrationId.isEmpty {
            ordinaryRegistrationIdsByScopeKey[key] = registrationId
        } else {
            ordinaryRegistrationIdsByScopeKey.removeValue(forKey: key)
        }
    }

    public var currentDeviceIdentity: APNsDeviceIdentity? {
        guard let bindingId, !bindingId.isEmpty,
              let bindingTag, !bindingTag.isEmpty,
              let accountHash, !accountHash.isEmpty else {
            return nil
        }
        return APNsDeviceIdentity(
            deviceId: deviceId,
            deviceSecret: deviceSecret,
            bindingId: bindingId,
            bindingTag: bindingTag,
            accountHash: accountHash,
            bindingEpoch: bindingEpoch,
            serverGeneration: serverGeneration ?? 1
        )
    }

    public mutating func resetBindingScopedStateForNewBinding(
        userId: String,
        accountHash: String,
        bindingId: String,
        bindingTag: String,
        serverGeneration: Int,
        confirmedPolicy: ConfirmedDevicePolicy
    ) {
        self.userId = userId
        self.accountHash = accountHash
        self.bindingId = bindingId
        self.bindingTag = bindingTag
        self.serverGeneration = serverGeneration
        self.confirmedPolicySummary = confirmedPolicy
        self.minAllowedPrivacyEpoch = max(1, confirmedPolicy.privacyEpoch)
        self.startTokenOpSeq = 0
        self.tokenOpSeqByActivityId = [:]
        self.reconciliationGen = 0
        self.ordinaryRegistrationIdsByScopeKey = [:]
    }
}

public protocol APNsBindingRecordStoring: Sendable {
    func load(forNormalizedServerURL normalizedServerURL: String) -> APNsPersistedBindingRecord?
    func save(_ record: APNsPersistedBindingRecord) throws
    func clear(forNormalizedServerURL normalizedServerURL: String)
}

/// Device-only non-synchronizable Keychain store for `APNsPersistedBindingRecord` (RFC-0002 §2.3).
/// Each normalized server URL maps to its own Keychain account (`apns.binding.<sha256-16>`),
/// preserving `device_secret`, `binding_epoch`, and `minAllowedPrivacyEpoch` across app restarts
/// and ENOSPC App Group file unlinks.
public final class APNsBindingKeychainStore: APNsBindingRecordStoring, Sendable {
    public static let defaultService = "io.happyclaw.apns.device-binding"

    private let service: String
    private let backing: any KeychainSecItemBacking

    public init(
        service: String = APNsBindingKeychainStore.defaultService,
        backing: any KeychainSecItemBacking = SystemKeychainSecItemBacking()
    ) {
        self.service = service
        self.backing = backing
    }

    public static func accountKey(forNormalizedServerURL normalizedServerURL: String) -> String {
        let digest = APNsIdentityHashing.sha256PrefixHex(normalizedServerURL, byteCount: 16)
        return "apns.binding.\(digest)"
    }

    public func load(forNormalizedServerURL normalizedServerURL: String) -> APNsPersistedBindingRecord? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.accountKey(forNormalizedServerURL: normalizedServerURL),
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        let (status, result) = backing.copyMatching(query)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(APNsPersistedBindingRecord.self, from: data)
    }

    public func save(_ record: APNsPersistedBindingRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        let account = Self.accountKey(forNormalizedServerURL: record.normalizedServerURL)
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrSynchronizable as String: false,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = backing.add(addQuery)
        if status == errSecDuplicateItem {
            let match: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: false,
            ]
            status = backing.update(match, attributes: [kSecValueData as String: data])
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    public func clear(forNormalizedServerURL normalizedServerURL: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.accountKey(forNormalizedServerURL: normalizedServerURL),
            kSecAttrSynchronizable as String: false,
        ]
        _ = backing.delete(query)
    }
}
