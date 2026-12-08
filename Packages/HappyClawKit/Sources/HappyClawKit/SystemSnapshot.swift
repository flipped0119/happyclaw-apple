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
    /// When `true`, all session/workspace names are stripped from the snapshot (counts only)
    /// so widgets and App Group storage never leak sensitive titles while App Lock is enabled/locked.
    public let redactWhenLocked: Bool
    /// Mirror of the shared App Lock state contract (`enabled`, `delaySeconds`, `lastActiveAt`)
    /// so widgets and Share Extension can enforce fail-closed redaction and authentication gates.
    public let appLock: HCAppLockState?

    private enum CodingKeys: String, CodingKey {
        case updatedAt
        case running
        case pending
        case recent
        case redactWhenLocked
        case appLock
    }

    public init(
        updatedAt: Date = Date(),
        running: Int = 0,
        pending: Int = 0,
        recent: [RecentSession] = [],
        redactWhenLocked: Bool = false,
        appLock: HCAppLockState? = nil
    ) {
        self.updatedAt = updatedAt
        self.running = running
        self.pending = pending
        self.redactWhenLocked = redactWhenLocked
        self.appLock = appLock
        self.recent = redactWhenLocked ? [] : Array(recent.prefix(5))
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        let running = try container.decode(Int.self, forKey: .running)
        let pending = try container.decode(Int.self, forKey: .pending)
        let decodedRecent = try container.decodeIfPresent([RecentSession].self, forKey: .recent) ?? []
        let redactWhenLocked = try container.decodeIfPresent(Bool.self, forKey: .redactWhenLocked) ?? false
        let appLock = try container.decodeIfPresent(HCAppLockState.self, forKey: .appLock)
        self.init(
            updatedAt: updatedAt,
            running: running,
            pending: pending,
            recent: decodedRecent,
            redactWhenLocked: redactWhenLocked,
            appLock: appLock
        )
    }

    /// Returns a privacy-safe copy for persisting to App Group storage.
    /// Whenever App Lock is enabled or currently locked, strips `recent` and marks `redactWhenLocked = true`,
    /// preserving only aggregate `running` and `pending` counts.
    public func redactedForPersistence(
        isLocked: Bool,
        appLock: HCAppLockState?
    ) -> HCSystemSnapshot {
        let shouldRedact = isLocked || (appLock?.enabled == true)
        return HCSystemSnapshot(
            updatedAt: updatedAt,
            running: running,
            pending: pending,
            recent: shouldRedact ? [] : recent,
            redactWhenLocked: shouldRedact,
            appLock: appLock
        )
    }

    /// Whether widget rendering must hide session/workspace names at `now`.
    public func shouldRedactSensitiveContent(at now: Date = Date()) -> Bool {
        if redactWhenLocked {
            return true
        }
        if let appLock, appLock.requiresAuthentication(at: now) {
            return true
        }
        return false
    }

    /// Sessions safe to display in a widget at `now` (empty whenever redacted/locked).
    public func visibleRecentSessions(at now: Date = Date()) -> [RecentSession] {
        shouldRedactSensitiveContent(at: now) ? [] : recent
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
