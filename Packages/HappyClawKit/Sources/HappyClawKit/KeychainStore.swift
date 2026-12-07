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

public protocol CredentialStoring: Sendable {
    func save(_ credentials: ServerCredentials) throws
    func save(_ credentials: ServerCredentials, synchronizable: Bool) throws
    func load() -> ServerCredentials?
    func clear()
    func setSynchronizable(_ enabled: Bool) throws
    var isSynchronizableStored: Bool { get }
}

public extension CredentialStoring {
    func save(_ credentials: ServerCredentials, synchronizable: Bool) throws {
        try save(credentials)
    }

    func setSynchronizable(_ enabled: Bool) throws {}

    var isSynchronizableStored: Bool { false }
}

public final class KeychainStore: CredentialStoring, Sendable {
    private let service: String
    private let accessGroup: String?
    private let account = "happyclaw.primary.credentials"

    public init(service: String = "io.happyclaw.ios", accessGroup: String? = nil) {
        self.accessGroup = accessGroup
        self.service = service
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

    /// An opt-in mirror. The primary store keeps its old service/access group, so existing users remain readable.
    public static func extensionStore() -> KeychainStore? {
        guard let group = validatedExtensionAccessGroup(
            in: Bundle.main.infoDictionary,
            bundleIdentifier: Bundle.main.bundleIdentifier
        ) else { return nil }
        return KeychainStore(service: "io.happyclaw.shared.credentials", accessGroup: group)
    }

    public func save(_ credentials: ServerCredentials) throws {
        try save(credentials, synchronizable: false)
    }

    public func save(_ credentials: ServerCredentials, synchronizable: Bool) throws {
        let data = try JSONEncoder().encode(credentials)
        // Add-or-update in place: never delete the previous credentials before the
        // new item is safely written, so a failed write cannot sign the user out.
        let addQuery = makeSaveQuery(data: data, synchronizable: synchronizable)
        var status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecDuplicateItem {
            var match = addQuery
            match.removeValue(forKey: kSecValueData as String)
            match.removeValue(forKey: kSecAttrAccessible as String)
            status = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        var obsolete = addQuery
        obsolete.removeValue(forKey: kSecValueData as String)
        obsolete.removeValue(forKey: kSecAttrAccessible as String)
        obsolete[kSecAttrSynchronizable as String] = !synchronizable
        SecItemDelete(obsolete as CFDictionary)
    }

    public func load() -> ServerCredentials? {
        if let synced = loadSingle(synchronizable: true) {
            return synced
        }
        return loadSingle(synchronizable: false)
    }

    public var isSynchronizableStored: Bool {
        loadSingle(synchronizable: true) != nil
    }

    public func setSynchronizable(_ enabled: Bool) throws {
        guard let existing = load() else { return }
        try save(existing, synchronizable: enabled)
    }

    public func clear() {
        let query = makeDeleteQuery()
        SecItemDelete(query as CFDictionary)
    }

    func makeSaveQuery(data: Data, synchronizable: Bool) -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrSynchronizable as String: synchronizable,
            kSecAttrAccessible as String: synchronizable
                ? kSecAttrAccessibleAfterFirstUnlock
                : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ])
    }

    func makeLoadQuery(synchronizable: Bool) -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ])
    }

    func makeDeleteQuery() -> [String: Any] {
        scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ])
    }

    private func scoped(_ query: [String: Any]) -> [String: Any] {
        guard let accessGroup else { return query }
        var query = query
        query[kSecAttrAccessGroup as String] = accessGroup
        return query
    }

    private func loadSingle(synchronizable: Bool) -> ServerCredentials? {
        let query = makeLoadQuery(synchronizable: synchronizable)
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(ServerCredentials.self, from: data)
    }
}
