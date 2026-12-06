import Foundation

public struct HCSystemSnapshot: Codable, Equatable, Sendable {
    public struct RecentSession: Codable, Equatable, Sendable, Identifiable {
        public var id: String { "\(workspace)#\(session)" }
        public let workspace: String
        public let workspaceName: String
        public let session: String
        public let name: String
        public init(workspace: String, workspaceName: String, session: String, name: String) {
            self.workspace = workspace; self.workspaceName = workspaceName; self.session = session; self.name = name
        }
    }
    public let updatedAt: Date
    public let running: Int
    public let pending: Int
    public let recent: [RecentSession]
    public init(updatedAt: Date = Date(), running: Int = 0, pending: Int = 0, recent: [RecentSession] = []) {
        self.updatedAt = updatedAt; self.running = running; self.pending = pending; self.recent = Array(recent.prefix(5))
    }
}

/// The group contains display data only; tokens stay in a separate Keychain access group.
public struct HCSystemSnapshotStore: Sendable {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }
    public static func configured() -> Self? {
        #if os(iOS)
        guard let group = Bundle.main.object(forInfoDictionaryKey: "HappyClawAppGroup") as? String,
              !group.isEmpty, !group.contains("$("),
              let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return Self(directory: directory)
        #else
        return nil
        #endif
    }
    public func read() throws -> HCSystemSnapshot {
        try JSONDecoder().decode(HCSystemSnapshot.self, from: Data(contentsOf: directory.appendingPathComponent("system-snapshot.json")))
    }
    public func write(_ snapshot: HCSystemSnapshot) throws {
        let data = try JSONEncoder().encode(snapshot)
        #if os(iOS)
        try data.write(to: directory.appendingPathComponent("system-snapshot.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: directory.appendingPathComponent("system-snapshot.json"), options: .atomic)
        #endif
    }
}
