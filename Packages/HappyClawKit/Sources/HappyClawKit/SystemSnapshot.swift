import Foundation

/// Semantic, timestamp-free snapshot content used as a stable `.task(id:)` debounce key
/// in `HappyClawRootView` and as the shared widget projection contract (RFC-0002 §4.1).
public struct HCSystemSnapshotContent: Codable, Equatable, Sendable {
    public enum ConnectionStatus: String, Codable, Equatable, Sendable {
        case connected
        case connecting
        case signedOut
        case unknown

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self = ConnectionStatus(rawValue: raw) ?? .unknown
        }
    }

    public enum RedactionState: String, Codable, Equatable, Sendable {
        case none
        case locked
        case privacyPolicy

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Fail closed on unknown future values.
            self = RedactionState(rawValue: raw) ?? .locked
        }
    }

    public struct WorkspaceSummary: Codable, Equatable, Hashable, Sendable, Identifiable {
        public var id: String { entityKey }
        /// Account-and-binding scoped key (`"w:<acc8>:<bind8>:<sha256-12(jid)>"`).
        public let entityKey: String
        public let jid: String
        public let name: String
        public let runningCount: Int
        public let pendingCount: Int

        public init(
            entityKey: String,
            jid: String,
            name: String,
            runningCount: Int = 0,
            pendingCount: Int = 0
        ) {
            self.entityKey = entityKey
            self.jid = jid
            self.name = name
            self.runningCount = max(0, runningCount)
            self.pendingCount = max(0, pendingCount)
        }

        public static func makeEntityKey(
            accountHash: String,
            bindingTag: String,
            workspaceJid: String
        ) -> String {
            let acc8 = String(accountHash.lowercased().prefix(8))
            let bind8 = String(bindingTag.lowercased().prefix(8))
            let jid12 = APNsIdentityHashing.sha256PrefixHex(workspaceJid, byteCount: 6)
            return "w:\(acc8):\(bind8):\(jid12)"
        }
    }

    public struct PendingItemSummary: Codable, Equatable, Hashable, Sendable, Identifiable {
        public let id: String
        public let kind: String
        public let title: String
        public let workspaceName: String
        public let workspaceEntityKey: String?
        public let deepLink: String

        public init(
            id: String,
            kind: String,
            title: String,
            workspaceName: String,
            workspaceEntityKey: String? = nil,
            deepLink: String = "happyclaw://pending"
        ) {
            self.id = id
            self.kind = kind
            self.title = title
            self.workspaceName = workspaceName
            self.workspaceEntityKey = workspaceEntityKey
            self.deepLink = deepLink
        }
    }

    public struct ActiveTaskSummary: Codable, Equatable, Hashable, Sendable, Identifiable {
        public let id: String
        public let kind: String
        public let title: String
        public let subtitle: String?
        public let workspaceName: String
        public let workspaceEntityKey: String?
        public let workflowPhase: String?
        public let progressDone: Int?
        public let progressTotal: Int?
        public let deepLink: String
        public let isBackground: Bool

        public init(
            id: String,
            kind: String,
            title: String,
            subtitle: String? = nil,
            workspaceName: String,
            workspaceEntityKey: String? = nil,
            workflowPhase: String? = nil,
            progressDone: Int? = nil,
            progressTotal: Int? = nil,
            deepLink: String = "happyclaw://pending",
            isBackground: Bool = false
        ) {
            self.id = id
            self.kind = kind
            self.title = title
            self.subtitle = subtitle
            self.workspaceName = workspaceName
            self.workspaceEntityKey = workspaceEntityKey
            self.workflowPhase = workflowPhase
            self.progressDone = progressDone
            self.progressTotal = progressTotal
            self.deepLink = deepLink
            self.isBackground = isBackground
        }
    }

    public static let maxRecentCount = 5
    public static let maxWorkspaceCount = 24
    public static let maxPendingItemCount = 8
    public static let maxActiveTaskCount = 8

    public let accountHash: String?
    public let bindingTag: String?
    public let privacyGeneration: Int
    public let connectionStatus: ConnectionStatus
    public let running: Int
    public let pending: Int
    public let recent: [HCSystemSnapshot.RecentSession]
    public let workspaces: [WorkspaceSummary]
    public let pendingItems: [PendingItemSummary]
    public let activeTasks: [ActiveTaskSummary]
    public let redactionState: RedactionState

    public init(
        accountHash: String? = nil,
        bindingTag: String? = nil,
        privacyGeneration: Int = 0,
        connectionStatus: ConnectionStatus = .unknown,
        running: Int = 0,
        pending: Int = 0,
        recent: [HCSystemSnapshot.RecentSession] = [],
        workspaces: [WorkspaceSummary] = [],
        pendingItems: [PendingItemSummary] = [],
        activeTasks: [ActiveTaskSummary] = [],
        redactionState: RedactionState = .none
    ) {
        let shouldStrip = redactionState != .none
        self.accountHash = accountHash
        self.bindingTag = bindingTag
        self.privacyGeneration = max(0, privacyGeneration)
        self.connectionStatus = connectionStatus
        self.running = max(0, running)
        self.pending = max(0, pending)
        self.redactionState = redactionState
        self.recent = shouldStrip ? [] : Array(recent.prefix(Self.maxRecentCount))
        self.workspaces = shouldStrip ? [] : Array(workspaces.prefix(Self.maxWorkspaceCount))
        self.pendingItems = shouldStrip ? [] : Array(pendingItems.prefix(Self.maxPendingItemCount))
        self.activeTasks = shouldStrip ? [] : Array(activeTasks.prefix(Self.maxActiveTaskCount))
    }
}

public struct HCSystemSnapshot: Codable, Equatable, Sendable {
    public struct RecentSession: Codable, Equatable, Hashable, Sendable, Identifiable {
        public var id: String { "\(workspace)#\(session)" }
        public let workspace: String
        public let workspaceName: String
        public let session: String
        public let name: String

        public init(workspace: String, workspaceName: String, session: String, name: String) {
            self.workspace = workspace
            self.workspaceName = workspaceName
            self.session = session
            self.name = name
        }
    }

    public static let currentSchemaVersion = 2
    public static let maxDisplayTextUTF8Bytes = 64
    public static let maxIdentifierUTF8Bytes = 256
    public static let maxDeepLinkUTF8Bytes = 256
    public static let maxEncodedSnapshotBytes = 32_768
    public static let fallbackDeepLink = "happyclaw://pending"

    public let schemaVersion: Int
    public let updatedAt: Date
    /// Last authentic server refresh timestamp for Status domain (inbox / workspaces / sessions).
    public let statusUpdatedAt: Date?
    /// Last authentic server refresh timestamp for Activity domain (active tasks / workflows / workers).
    public let activityUpdatedAt: Date?
    /// Disk write timestamp only (advanced on redaction rewrites without faking data freshness).
    public let persistedAt: Date?

    public let accountHash: String?
    public let bindingTag: String?
    public let privacyGeneration: Int
    /// Schema v2 stores the server privacy epoch under the original snapshot key.
    public var privacyEpoch: Int { privacyGeneration }
    public let connectionStatus: HCSystemSnapshotContent.ConnectionStatus
    public let running: Int
    public let pending: Int
    public let recent: [RecentSession]
    public let workspaces: [HCSystemSnapshotContent.WorkspaceSummary]
    public let pendingItems: [HCSystemSnapshotContent.PendingItemSummary]
    public let activeTasks: [HCSystemSnapshotContent.ActiveTaskSummary]
    public let redactionState: HCSystemSnapshotContent.RedactionState

    /// When `true`, all session/workspace names are stripped from the snapshot (counts only)
    /// so widgets and App Group storage never leak sensitive titles while App Lock is enabled/locked.
    public let redactWhenLocked: Bool
    /// Mirror of the shared App Lock state contract (`enabled`, `delaySeconds`, `lastActiveAt`)
    /// so widgets and Share Extension can enforce fail-closed redaction and authentication gates.
    public let appLock: HCAppLockState?

    public var content: HCSystemSnapshotContent {
        HCSystemSnapshotContent(
            accountHash: accountHash,
            bindingTag: bindingTag,
            privacyGeneration: privacyGeneration,
            connectionStatus: connectionStatus,
            running: running,
            pending: pending,
            recent: recent,
            workspaces: workspaces,
            pendingItems: pendingItems,
            activeTasks: activeTasks,
            redactionState: redactionState
        )
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case updatedAt
        case statusUpdatedAt
        case activityUpdatedAt
        case persistedAt
        case accountHash
        case bindingTag
        case privacyGeneration
        case connectionStatus
        case running
        case pending
        case recent
        case workspaces
        case pendingItems
        case activeTasks
        case redactionState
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
        self.init(
            schemaVersion: Self.currentSchemaVersion,
            updatedAt: updatedAt,
            statusUpdatedAt: nil,
            activityUpdatedAt: nil,
            persistedAt: nil,
            accountHash: nil,
            bindingTag: nil,
            privacyGeneration: 0,
            connectionStatus: .unknown,
            running: running,
            pending: pending,
            recent: recent,
            workspaces: [],
            pendingItems: [],
            activeTasks: [],
            redactionState: redactWhenLocked ? .locked : .none,
            redactWhenLocked: redactWhenLocked,
            appLock: appLock
        )
    }

    public init(
        schemaVersion: Int = HCSystemSnapshot.currentSchemaVersion,
        updatedAt: Date? = nil,
        statusUpdatedAt: Date? = nil,
        activityUpdatedAt: Date? = nil,
        persistedAt: Date? = nil,
        content: HCSystemSnapshotContent,
        redactWhenLocked: Bool? = nil,
        appLock: HCAppLockState? = nil
    ) {
        let effectiveRedact = redactWhenLocked ?? (content.redactionState != .none)
        let effectiveUpdatedAt = updatedAt
            ?? Self.latestDate(statusUpdatedAt, activityUpdatedAt)
            ?? persistedAt
            ?? Date()
        self.init(
            schemaVersion: schemaVersion,
            updatedAt: effectiveUpdatedAt,
            statusUpdatedAt: statusUpdatedAt,
            activityUpdatedAt: activityUpdatedAt,
            persistedAt: persistedAt,
            accountHash: content.accountHash,
            bindingTag: content.bindingTag,
            privacyGeneration: content.privacyGeneration,
            connectionStatus: content.connectionStatus,
            running: content.running,
            pending: content.pending,
            recent: content.recent,
            workspaces: content.workspaces,
            pendingItems: content.pendingItems,
            activeTasks: content.activeTasks,
            redactionState: effectiveRedact && content.redactionState == .none ? .locked : content.redactionState,
            redactWhenLocked: effectiveRedact,
            appLock: appLock
        )
    }

    public init(
        schemaVersion: Int = HCSystemSnapshot.currentSchemaVersion,
        updatedAt: Date = Date(),
        statusUpdatedAt: Date? = nil,
        activityUpdatedAt: Date? = nil,
        persistedAt: Date? = nil,
        accountHash: String? = nil,
        bindingTag: String? = nil,
        privacyGeneration: Int = 0,
        connectionStatus: HCSystemSnapshotContent.ConnectionStatus = .unknown,
        running: Int = 0,
        pending: Int = 0,
        recent: [RecentSession] = [],
        workspaces: [HCSystemSnapshotContent.WorkspaceSummary] = [],
        pendingItems: [HCSystemSnapshotContent.PendingItemSummary] = [],
        activeTasks: [HCSystemSnapshotContent.ActiveTaskSummary] = [],
        redactionState: HCSystemSnapshotContent.RedactionState = .none,
        redactWhenLocked: Bool = false,
        appLock: HCAppLockState? = nil
    ) {
        let effectiveRedact = redactWhenLocked || redactionState != .none
        let effectiveRedactionState: HCSystemSnapshotContent.RedactionState =
            redactionState != .none ? redactionState : (redactWhenLocked ? .locked : .none)
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.statusUpdatedAt = statusUpdatedAt
        self.activityUpdatedAt = activityUpdatedAt
        self.persistedAt = persistedAt
        self.accountHash = accountHash
        self.bindingTag = bindingTag
        self.privacyGeneration = max(0, privacyGeneration)
        self.connectionStatus = connectionStatus
        self.running = max(0, running)
        self.pending = max(0, pending)
        self.redactionState = effectiveRedactionState
        self.redactWhenLocked = effectiveRedact
        self.appLock = appLock
        self.recent = effectiveRedact ? [] : Array(recent.prefix(HCSystemSnapshotContent.maxRecentCount))
        self.workspaces = effectiveRedact ? [] : Array(workspaces.prefix(HCSystemSnapshotContent.maxWorkspaceCount))
        self.pendingItems = effectiveRedact ? [] : Array(pendingItems.prefix(HCSystemSnapshotContent.maxPendingItemCount))
        self.activeTasks = effectiveRedact ? [] : Array(activeTasks.prefix(HCSystemSnapshotContent.maxActiveTaskCount))
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        let updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        let statusUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .statusUpdatedAt)
        let activityUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .activityUpdatedAt)
        let persistedAt = try container.decodeIfPresent(Date.self, forKey: .persistedAt)
        let accountHash = try container.decodeIfPresent(String.self, forKey: .accountHash)
        let bindingTag = try container.decodeIfPresent(String.self, forKey: .bindingTag)
        let privacyGeneration = try container.decodeIfPresent(Int.self, forKey: .privacyGeneration) ?? 0
        let connectionStatus = try container.decodeIfPresent(HCSystemSnapshotContent.ConnectionStatus.self, forKey: .connectionStatus) ?? .unknown
        let running = try container.decode(Int.self, forKey: .running)
        let pending = try container.decode(Int.self, forKey: .pending)
        let decodedRecent = try container.decodeIfPresent([RecentSession].self, forKey: .recent) ?? []
        let decodedWorkspaces = try container.decodeIfPresent([HCSystemSnapshotContent.WorkspaceSummary].self, forKey: .workspaces) ?? []
        let decodedPendingItems = try container.decodeIfPresent([HCSystemSnapshotContent.PendingItemSummary].self, forKey: .pendingItems) ?? []
        let decodedActiveTasks = try container.decodeIfPresent([HCSystemSnapshotContent.ActiveTaskSummary].self, forKey: .activeTasks) ?? []
        let redactWhenLocked = try container.decodeIfPresent(Bool.self, forKey: .redactWhenLocked) ?? false
        let decodedRedactionState = try container.decodeIfPresent(HCSystemSnapshotContent.RedactionState.self, forKey: .redactionState)
            ?? (redactWhenLocked ? .locked : .none)
        let appLock = try container.decodeIfPresent(HCAppLockState.self, forKey: .appLock)
        self.init(
            schemaVersion: schemaVersion,
            updatedAt: updatedAt,
            statusUpdatedAt: statusUpdatedAt,
            activityUpdatedAt: activityUpdatedAt,
            persistedAt: persistedAt,
            accountHash: accountHash,
            bindingTag: bindingTag,
            privacyGeneration: privacyGeneration,
            connectionStatus: connectionStatus,
            running: running,
            pending: pending,
            recent: decodedRecent,
            workspaces: decodedWorkspaces,
            pendingItems: decodedPendingItems,
            activeTasks: decodedActiveTasks,
            redactionState: decodedRedactionState,
            redactWhenLocked: redactWhenLocked,
            appLock: appLock
        )
    }

    /// Returns a privacy-safe copy for persisting to App Group storage.
    /// Whenever App Lock is enabled or currently locked, strips sensitive titles/lists while
    /// preserving aggregate counts and never advancing authentic data freshness timestamps.
    public func redactedForPersistence(
        isLocked: Bool,
        appLock: HCAppLockState?,
        persistedAt overridePersistedAt: Date? = nil,
        privacyGeneration overrideGeneration: Int? = nil
    ) -> HCSystemSnapshot {
        let shouldRedact = isLocked || (appLock?.enabled == true) || redactionState != .none
        let resolvedState: HCSystemSnapshotContent.RedactionState = {
            if isLocked || (appLock?.enabled == true) {
                return .locked
            }
            return redactionState
        }()
        return HCSystemSnapshot(
            schemaVersion: Self.currentSchemaVersion,
            updatedAt: updatedAt,
            statusUpdatedAt: statusUpdatedAt,
            activityUpdatedAt: activityUpdatedAt,
            persistedAt: overridePersistedAt ?? persistedAt,
            accountHash: accountHash,
            bindingTag: bindingTag,
            privacyGeneration: overrideGeneration ?? privacyGeneration,
            connectionStatus: connectionStatus,
            running: running,
            pending: pending,
            recent: shouldRedact ? [] : recent,
            workspaces: shouldRedact ? [] : workspaces,
            pendingItems: shouldRedact ? [] : pendingItems,
            activeTasks: shouldRedact ? [] : activeTasks,
            redactionState: resolvedState,
            redactWhenLocked: shouldRedact,
            appLock: appLock
        )
    }

    /// Whether widget rendering must hide session/workspace names at `now`.
    public func shouldRedactSensitiveContent(at now: Date = Date()) -> Bool {
        if redactWhenLocked || redactionState != .none {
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

    /// Applies RFC-0002 §4.1 differential field trimming and enforces the `<= 32,768 B` JSON budget:
    /// - Display text truncated to ≤ 64 UTF-8 bytes on grapheme cluster boundaries;
    /// - Identifiers never truncated (entries with identifier > 256 UTF-8 bytes are dropped);
    /// - Deep links never half-truncated (deep links > 256 UTF-8 bytes or invalid scheme fall back to `happyclaw://pending`);
    /// - Total JSON payload trimmed to `<= 32,768 B`.
    public func trimmedForPersistence() -> HCSystemSnapshot {
        var sanitizedRecent: [RecentSession] = recent.compactMap { item in
            guard item.workspace.utf8.count <= Self.maxIdentifierUTF8Bytes,
                  item.session.utf8.count <= Self.maxIdentifierUTF8Bytes else {
                return nil
            }
            return RecentSession(
                workspace: item.workspace,
                workspaceName: Self.truncateUTF8Graphemes(item.workspaceName, maxBytes: Self.maxDisplayTextUTF8Bytes),
                session: item.session,
                name: Self.truncateUTF8Graphemes(item.name, maxBytes: Self.maxDisplayTextUTF8Bytes)
            )
        }
        var sanitizedWorkspaces: [HCSystemSnapshotContent.WorkspaceSummary] = workspaces.compactMap { ws in
            guard ws.entityKey.utf8.count <= Self.maxIdentifierUTF8Bytes,
                  ws.jid.utf8.count <= Self.maxIdentifierUTF8Bytes else {
                return nil
            }
            return HCSystemSnapshotContent.WorkspaceSummary(
                entityKey: ws.entityKey,
                jid: ws.jid,
                name: Self.truncateUTF8Graphemes(ws.name, maxBytes: Self.maxDisplayTextUTF8Bytes),
                runningCount: ws.runningCount,
                pendingCount: ws.pendingCount
            )
        }
        var sanitizedPending: [HCSystemSnapshotContent.PendingItemSummary] = pendingItems.compactMap { item in
            guard item.id.utf8.count <= Self.maxIdentifierUTF8Bytes else { return nil }
            if let key = item.workspaceEntityKey, key.utf8.count > Self.maxIdentifierUTF8Bytes { return nil }
            return HCSystemSnapshotContent.PendingItemSummary(
                id: item.id,
                kind: Self.truncateUTF8Graphemes(item.kind, maxBytes: 32),
                title: Self.truncateUTF8Graphemes(item.title, maxBytes: Self.maxDisplayTextUTF8Bytes),
                workspaceName: Self.truncateUTF8Graphemes(item.workspaceName, maxBytes: Self.maxDisplayTextUTF8Bytes),
                workspaceEntityKey: item.workspaceEntityKey,
                deepLink: Self.sanitizeDeepLink(item.deepLink)
            )
        }
        var sanitizedActive: [HCSystemSnapshotContent.ActiveTaskSummary] = activeTasks.compactMap { task in
            guard task.id.utf8.count <= Self.maxIdentifierUTF8Bytes else { return nil }
            if let key = task.workspaceEntityKey, key.utf8.count > Self.maxIdentifierUTF8Bytes { return nil }
            return HCSystemSnapshotContent.ActiveTaskSummary(
                id: task.id,
                kind: Self.truncateUTF8Graphemes(task.kind, maxBytes: 32),
                title: Self.truncateUTF8Graphemes(task.title, maxBytes: Self.maxDisplayTextUTF8Bytes),
                subtitle: task.subtitle.map { Self.truncateUTF8Graphemes($0, maxBytes: Self.maxDisplayTextUTF8Bytes) },
                workspaceName: Self.truncateUTF8Graphemes(task.workspaceName, maxBytes: Self.maxDisplayTextUTF8Bytes),
                workspaceEntityKey: task.workspaceEntityKey,
                workflowPhase: task.workflowPhase.map { Self.truncateUTF8Graphemes($0, maxBytes: Self.maxDisplayTextUTF8Bytes) },
                progressDone: task.progressDone,
                progressTotal: task.progressTotal,
                deepLink: Self.sanitizeDeepLink(task.deepLink),
                isBackground: task.isBackground
            )
        }

        let encoder = JSONEncoder()
        func makeCandidate() -> HCSystemSnapshot {
            HCSystemSnapshot(
                schemaVersion: schemaVersion,
                updatedAt: updatedAt,
                statusUpdatedAt: statusUpdatedAt,
                activityUpdatedAt: activityUpdatedAt,
                persistedAt: persistedAt,
                accountHash: accountHash,
                bindingTag: bindingTag,
                privacyGeneration: privacyGeneration,
                connectionStatus: connectionStatus,
                running: running,
                pending: pending,
                recent: sanitizedRecent,
                workspaces: sanitizedWorkspaces,
                pendingItems: sanitizedPending,
                activeTasks: sanitizedActive,
                redactionState: redactionState,
                redactWhenLocked: redactWhenLocked,
                appLock: appLock
            )
        }

        var candidate = makeCandidate()
        while let encoded = try? encoder.encode(candidate), encoded.count > Self.maxEncodedSnapshotBytes {
            if !sanitizedRecent.isEmpty {
                sanitizedRecent.removeLast()
            } else if !sanitizedActive.isEmpty {
                sanitizedActive.removeLast()
            } else if !sanitizedPending.isEmpty {
                sanitizedPending.removeLast()
            } else if !sanitizedWorkspaces.isEmpty {
                sanitizedWorkspaces.removeLast()
            } else {
                break
            }
            candidate = makeCandidate()
        }
        return candidate
    }

    private static func latestDate(_ a: Date?, _ b: Date?) -> Date? {
        switch (a, b) {
        case let (lhs?, rhs?):
            return lhs.timeIntervalSinceReferenceDate >= rhs.timeIntervalSinceReferenceDate ? lhs : rhs
        case let (lhs?, nil):
            return lhs
        case let (nil, rhs?):
            return rhs
        case (nil, nil):
            return nil
        }
    }

    private static func sanitizeDeepLink(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maxDeepLinkUTF8Bytes,
              trimmed.lowercased().hasPrefix("happyclaw://"),
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "happyclaw" else {
            return fallbackDeepLink
        }
        return trimmed
    }

    static func truncateUTF8Graphemes(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes { return text }
        var result = ""
        var usedBytes = 0
        for ch in text {
            let bytes = String(ch).utf8.count
            if usedBytes + bytes > maxBytes {
                break
            }
            result.append(ch)
            usedBytes += bytes
        }
        return result
    }
}

/// The group contains display data only; tokens stay in a separate Keychain access group.
public struct HCSystemSnapshotStore: Sendable {
    public enum SnapshotReadError: Error, Equatable, Sendable {
        case fileTooLarge(limit: Int)
    }

    public static let snapshotFileName = "system-snapshot.json"
    /// Hard read limit on `system-snapshot.json` (single-FD bounded loop reads up to `65_537 B`).
    public static let maxReadBytes = 65_536

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var snapshotFileURL: URL {
        directory.appendingPathComponent(Self.snapshotFileName, isDirectory: false)
    }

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

    /// Reads `system-snapshot.json` from a single opened file handle using a bounded read loop
    /// up to `65_537` bytes (`maxReadBytes + 1`). Throws `SnapshotReadError.fileTooLarge` if exceeded.
    public func read() throws -> HCSystemSnapshot {
        let data: Data
        do {
            data = try HCBoundedFileReader.read(url: snapshotFileURL, maxBytes: Self.maxReadBytes)
        } catch HCBoundedFileReadError.fileTooLarge(let limit) {
            throw SnapshotReadError.fileTooLarge(limit: limit)
        }
        return try JSONDecoder().decode(HCSystemSnapshot.self, from: data)
    }

    /// Non-throwing convenience wrapper for Widget rendering paths.
    public func readForDisplay() -> HCSystemSnapshot? {
        try? read()
    }

    public func write(_ snapshot: HCSystemSnapshot) throws {
        let trimmed = snapshot.trimmedForPersistence()
        let data = try JSONEncoder().encode(trimmed)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: snapshotFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: snapshotFileURL, options: .atomic)
        #endif
    }

    public func removeSnapshot() {
        _ = snapshotFileURL.path.withCString { unlink($0) }
    }
}
