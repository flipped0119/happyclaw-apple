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
                    lastActive = min(da, db)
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
        try primary.save(state)
        // Best-effort mirror to the shared extension access group; if the shared group fails on an
        // unentitled build, primary Keychain remains authoritative for the main app.
        try? mirror.save(state)
    }

    public func clear() {
        primary.clear()
        mirror.clear()
    }
}

/// Thread-safe in-memory lock-state store for unit tests.
public final class InMemoryAppLockStateStore: AppLockStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: HCAppLockState?

    public init(initialState: HCAppLockState? = nil) {
        self.state = initialState
    }

    public func load() -> HCAppLockState? {
        lock.withLock { state }
    }

    public func save(_ state: HCAppLockState) throws {
        lock.withLock { self.state = state }
    }

    public func clear() {
        lock.withLock { self.state = nil }
    }
}
