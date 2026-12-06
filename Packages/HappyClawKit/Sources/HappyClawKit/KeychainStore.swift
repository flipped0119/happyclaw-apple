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
    private let account = "happyclaw.primary.credentials"

    public init(service: String = "io.happyclaw.ios") {
        self.service = service
    }

    public func save(_ credentials: ServerCredentials) throws {
        try save(credentials, synchronizable: false)
    }

    public func save(_ credentials: ServerCredentials, synchronizable: Bool) throws {
        let data = try JSONEncoder().encode(credentials)
        clear()

        let addQuery = makeSaveQuery(data: data, synchronizable: synchronizable)
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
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
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrSynchronizable as String: synchronizable,
            kSecAttrAccessible as String: synchronizable
                ? kSecAttrAccessibleAfterFirstUnlock
                : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
    }

    func makeLoadQuery(synchronizable: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
    }

    func makeDeleteQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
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
