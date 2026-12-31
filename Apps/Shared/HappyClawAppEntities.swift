import AppIntents
import CoreSpotlight
import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawFeatures
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

// MARK: - Workspace Entity

/// Spotlight-indexed App Entity representing a HappyClaw workspace (`jid`).
struct HCWorkspaceAppEntity: AppEntity, IndexedEntity, Sendable, Hashable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "工作区",
        numericFormat: "\(placeholder: .int) 个工作区"
    )
    static let defaultQuery = HCWorkspaceEntityQuery()

    let id: String
    let isSharedWorkspace: Bool
    let iconEmoji: String?

    @Property(title: "名称", indexingKey: \.displayName)
    var name: String

    @Property(title: "目录")
    var folder: String

    @ComputedProperty(title: "工作区标题", indexingKey: \.title)
    var spotlightTitle: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? id : trimmed
    }

    @ComputedProperty(title: "工作区描述", indexingKey: \.contentDescription)
    var spotlightDescription: String {
        let trimmedFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedFolder.isEmpty {
            return "HappyClaw 工作区 · \(id)"
        }
        return "HappyClaw 工作区 · \(trimmedFolder)"
    }

    init(
        id: String,
        name: String,
        folder: String = "",
        isSharedWorkspace: Bool = false,
        iconEmoji: String? = nil
    ) {
        self.id = id
        self.isSharedWorkspace = isSharedWorkspace
        self.iconEmoji = iconEmoji
        self.name = name
        self.folder = folder
    }

    init(workspace: WorkspaceGroup) {
        self.init(
            id: workspace.jid,
            name: workspace.name,
            folder: workspace.folder,
            isSharedWorkspace: Self.isShared(workspace: workspace),
            iconEmoji: workspace.iconEmoji
        )
    }

    var displayRepresentation: DisplayRepresentation {
        let titleText = spotlightTitle
        let trimmedFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        return DisplayRepresentation(
            title: "\(titleText)",
            subtitle: trimmedFolder.isEmpty ? nil : "\(trimmedFolder)",
            image: .init(systemName: isSharedWorkspace ? "person.2.fill" : "folder.fill")
        )
    }

    static func isShared(workspace: WorkspaceGroup) -> Bool {
        if workspace.isHome == true || workspace.isMyHome == true {
            return false
        }
        if let source = workspace.conversationSource?.trimmingCharacters(in: .whitespacesAndNewlines),
           !source.isEmpty,
           source.lowercased() != "web" {
            return true
        }
        if let kind = workspace.kind?.trimmingCharacters(in: .whitespacesAndNewlines),
           !kind.isEmpty,
           kind.lowercased() != "web" {
            return true
        }
        return false
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.name == rhs.name
            && lhs.folder == rhs.folder
            && lhs.isSharedWorkspace == rhs.isSharedWorkspace
            && lhs.iconEmoji == rhs.iconEmoji
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(name)
        hasher.combine(folder)
        hasher.combine(isSharedWorkspace)
        hasher.combine(iconEmoji)
    }
}

// MARK: - Session Entity

/// Spotlight-indexed App Entity representing a HappyClaw session keyed by deterministic `workspaceJid::sessionId`.
struct HCSessionAppEntity: AppEntity, IndexedEntity, Sendable, Hashable {
    static let compositeIDSeparator = "::"
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "会话",
        numericFormat: "\(placeholder: .int) 个会话"
    )
    static let defaultQuery = HCSessionEntityQuery()

    let id: String
    let workspaceJid: String
    let sessionId: String
    let isSharedWorkspace: Bool

    @Property(title: "标题", indexingKey: \.title)
    var title: String

    @Property(title: "工作区", indexingKey: \.containerTitle)
    var workspaceName: String

    @Property(title: "摘要")
    var preview: String?

    @ComputedProperty(title: "显示名称", indexingKey: \.displayName)
    var spotlightDisplayName: String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = trimmedTitle.isEmpty ? sessionId : trimmedTitle
        let trimmedWorkspace = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedWorkspace.isEmpty ? resolvedTitle : "\(trimmedWorkspace) · \(resolvedTitle)"
    }

    @ComputedProperty(title: "内容描述", indexingKey: \.contentDescription)
    var spotlightDescription: String {
        if let trimmedPreview = preview?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedPreview.isEmpty {
            return trimmedPreview
        }
        let trimmedWorkspace = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedWorkspace.isEmpty ? "HappyClaw 会话" : "\(trimmedWorkspace) 中的 HappyClaw 会话"
    }

    init(
        workspaceJid: String,
        sessionId: String,
        title: String,
        workspaceName: String,
        preview: String? = nil,
        isSharedWorkspace: Bool = false
    ) {
        self.id = Self.makeIdentifier(workspaceJid: workspaceJid, sessionId: sessionId)
        self.workspaceJid = workspaceJid
        self.sessionId = sessionId
        self.isSharedWorkspace = isSharedWorkspace
        self.title = title
        self.workspaceName = workspaceName
        self.preview = preview
    }

    init(workspace: WorkspaceGroup, session: SessionInfo) {
        self.init(
            workspaceJid: workspace.jid,
            sessionId: session.id,
            title: session.name,
            workspaceName: workspace.name,
            preview: session.lastMessagePreview,
            isSharedWorkspace: HCWorkspaceAppEntity.isShared(workspace: workspace)
        )
    }

    var displayRepresentation: DisplayRepresentation {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = trimmedTitle.isEmpty ? sessionId : trimmedTitle
        let trimmedWorkspace = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return DisplayRepresentation(
            title: "\(resolvedTitle)",
            subtitle: trimmedWorkspace.isEmpty ? nil : "\(trimmedWorkspace)",
            image: .init(systemName: "bubble.left.and.bubble.right.fill")
        )
    }

    static func makeIdentifier(workspaceJid: String, sessionId: String) -> String {
        "\(workspaceJid)\(compositeIDSeparator)\(sessionId)"
    }

    static func parseIdentifier(_ identifier: String) -> (workspaceJid: String, sessionId: String)? {
        guard let separatorRange = identifier.range(of: compositeIDSeparator) else {
            return nil
        }
        let workspaceJid = String(identifier[..<separatorRange.lowerBound])
        let sessionId = String(identifier[separatorRange.upperBound...])
        guard !workspaceJid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return (workspaceJid: workspaceJid, sessionId: sessionId)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.workspaceJid == rhs.workspaceJid
            && lhs.sessionId == rhs.sessionId
            && lhs.title == rhs.title
            && lhs.workspaceName == rhs.workspaceName
            && lhs.preview == rhs.preview
            && lhs.isSharedWorkspace == rhs.isSharedWorkspace
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(workspaceJid)
        hasher.combine(sessionId)
        hasher.combine(title)
        hasher.combine(workspaceName)
        hasher.combine(preview)
        hasher.combine(isSharedWorkspace)
    }
}

// MARK: - Entity Queries

/// Fail-closed workspace query reading from the active unlocked `AppEnvironment`.
struct HCWorkspaceEntityQuery: EntityStringQuery, Sendable {
    init() {}

    func entities(for identifiers: [HCWorkspaceAppEntity.ID]) async throws -> [HCWorkspaceAppEntity] {
        await MainActor.run {
            Self.resolveEntities(for: identifiers, in: AppEnvironment.active, appLock: .shared)
        }
    }

    func entities(matching string: String) async throws -> [HCWorkspaceAppEntity] {
        await MainActor.run {
            Self.searchEntities(matching: string, in: AppEnvironment.active, appLock: .shared)
        }
    }

    func suggestedEntities() async throws -> [HCWorkspaceAppEntity] {
        await MainActor.run {
            Self.snapshotEntities(in: AppEnvironment.active, appLock: .shared)
        }
    }

    @MainActor
    static func snapshotEntities(
        in environment: AppEnvironment?,
        appLock: AppLockCoordinator
    ) -> [HCWorkspaceAppEntity] {
        guard !appLock.effectiveIsLocked,
              let session = environment?.currentSession,
              !session.isClosed,
              session.hasVerifiedOwnership,
              case .connected = session.store.connectionState else {
            return []
        }
        var seen = Set<String>()
        var results: [HCWorkspaceAppEntity] = []
        results.reserveCapacity(session.store.workspaces.count)
        for workspace in session.store.workspaces where seen.insert(workspace.jid).inserted {
            results.append(HCWorkspaceAppEntity(workspace: workspace))
        }
        return results
    }

    @MainActor
    static func resolveEntities(
        for identifiers: [HCWorkspaceAppEntity.ID],
        in environment: AppEnvironment?,
        appLock: AppLockCoordinator
    ) -> [HCWorkspaceAppEntity] {
        let all = snapshotEntities(in: environment, appLock: appLock)
        guard !all.isEmpty, !identifiers.isEmpty else { return [] }
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var seen = Set<String>()
        var results: [HCWorkspaceAppEntity] = []
        results.reserveCapacity(identifiers.count)
        for identifier in identifiers where seen.insert(identifier).inserted {
            if let match = byID[identifier] {
                results.append(match)
            }
        }
        return results
    }

    @MainActor
    static func searchEntities(
        matching query: String,
        in environment: AppEnvironment?,
        appLock: AppLockCoordinator
    ) -> [HCWorkspaceAppEntity] {
        let all = snapshotEntities(in: environment, appLock: appLock)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return all }
        return all.filter { entity in
            entity.name.localizedCaseInsensitiveContains(needle)
                || entity.folder.localizedCaseInsensitiveContains(needle)
                || entity.id.localizedCaseInsensitiveContains(needle)
        }
    }
}

/// Fail-closed session query reading from the active unlocked `AppEnvironment`.
struct HCSessionEntityQuery: EntityStringQuery, Sendable {
    static let defaultSuggestionLimit = 25

    init() {}

    func entities(for identifiers: [HCSessionAppEntity.ID]) async throws -> [HCSessionAppEntity] {
        await MainActor.run {
            Self.resolveEntities(for: identifiers, in: AppEnvironment.active, appLock: .shared)
        }
    }

    func entities(matching string: String) async throws -> [HCSessionAppEntity] {
        await MainActor.run {
            Self.searchEntities(matching: string, in: AppEnvironment.active, appLock: .shared)
        }
    }

    func suggestedEntities() async throws -> [HCSessionAppEntity] {
        await MainActor.run {
            Array(Self.snapshotEntities(in: AppEnvironment.active, appLock: .shared).prefix(Self.defaultSuggestionLimit))
        }
    }

    @MainActor
    static func snapshotEntities(
        in environment: AppEnvironment?,
        appLock: AppLockCoordinator
    ) -> [HCSessionAppEntity] {
        guard !appLock.effectiveIsLocked,
              let session = environment?.currentSession,
              !session.isClosed,
              session.hasVerifiedOwnership,
              case .connected = session.store.connectionState else {
            return []
        }
        let store = session.store
        var seen = Set<String>()
        var results: [HCSessionAppEntity] = []
        for workspace in store.workspaces {
            let sessions = store.sessionsByWorkspace[workspace.jid] ?? []
            for item in sessions {
                let entity = HCSessionAppEntity(workspace: workspace, session: item)
                if seen.insert(entity.id).inserted {
                    results.append(entity)
                }
            }
        }
        return results
    }

    @MainActor
    static func resolveEntities(
        for identifiers: [HCSessionAppEntity.ID],
        in environment: AppEnvironment?,
        appLock: AppLockCoordinator
    ) -> [HCSessionAppEntity] {
        let all = snapshotEntities(in: environment, appLock: appLock)
        guard !all.isEmpty, !identifiers.isEmpty else { return [] }
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var seen = Set<String>()
        var results: [HCSessionAppEntity] = []
        results.reserveCapacity(identifiers.count)
        for identifier in identifiers where seen.insert(identifier).inserted {
            if let match = byID[identifier] {
                results.append(match)
            }
        }
        return results
    }

    @MainActor
    static func searchEntities(
        matching query: String,
        in environment: AppEnvironment?,
        appLock: AppLockCoordinator
    ) -> [HCSessionAppEntity] {
        let all = snapshotEntities(in: environment, appLock: appLock)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return Array(all.prefix(defaultSuggestionLimit)) }
        return all.filter { entity in
            entity.title.localizedCaseInsensitiveContains(needle)
                || entity.workspaceName.localizedCaseInsensitiveContains(needle)
                || (entity.preview?.localizedCaseInsensitiveContains(needle) ?? false)
                || entity.sessionId.localizedCaseInsensitiveContains(needle)
        }
    }
}

// MARK: - Fail-Closed Spotlight Entity Indexing & Security Invalidation

/// Serializes Spotlight AppEntity writes and purges behind a monotonic invalidation epoch so App Lock
/// activation/enablement, sign-out, and account switches always wipe persisted Spotlight entries and
/// prevent any in-flight reindex from repopulating invalidated data.
@MainActor
final class HCSpotlightEntityIndexCoordinator {
    static let shared = HCSpotlightEntityIndexCoordinator()

    struct AccountBinding: Equatable, Sendable {
        let accountID: AccountSessionID
        let identityGeneration: UUID
    }

    struct Driver: Sendable {
        var indexWorkspaces: @Sendable ([HCWorkspaceAppEntity]) async throws -> Void
        var indexSessions: @Sendable ([HCSessionAppEntity]) async throws -> Void
        var deleteAll: @Sendable () async throws -> Void

        static let live = Driver(
            indexWorkspaces: { entities in
                try await CSSearchableIndex.default().indexAppEntities(entities)
            },
            indexSessions: { entities in
                try await CSSearchableIndex.default().indexAppEntities(entities)
            },
            deleteAll: {
                try await CSSearchableIndex.default().deleteAllSearchableItems()
            }
        )
    }

    private let driver: Driver
    private var invalidationEpoch: UInt64 = 0
    private var serializedTail: Task<Void, Never>?

    init(driver: Driver = .live) {
        self.driver = driver
    }

    /// Returns the authorized account binding only when unlocked, App Lock is disabled (matching
    /// widget plaintext redaction policy), and an active connected `AccountSession` is mounted.
    static func captureAuthorizedBinding(
        in environment: AppEnvironment?,
        appLock: AppLockCoordinator
    ) -> AccountBinding? {
        guard !appLock.effectiveIsLocked,
              !appLock.isEnabled,
              let session = environment?.currentSession,
              !session.isClosed,
              session.hasVerifiedOwnership,
              case .connected = session.store.connectionState else {
            return nil
        }
        return AccountBinding(accountID: session.id, identityGeneration: session.identityGeneration)
    }

    /// Advances the local invalidation epoch synchronously and queues a serialized Spotlight purge
    /// after any in-flight write, guaranteeing no stale or locked entries survive.
    @discardableResult
    func invalidate() -> Task<Void, Never> {
        invalidationEpoch &+= 1
        let driver = self.driver
        let previous = serializedTail
        let task = Task { @MainActor in
            await previous?.value
            do {
                try await driver.deleteAll()
            } catch {
                HCDiagnosticSink.record(
                    category: .app,
                    level: .warning,
                    title: "Spotlight entity index invalidation failed",
                    detail: error.localizedDescription
                )
            }
        }
        serializedTail = task
        return task
    }

    func reindexWorkspaces(
        identifiers: [HCWorkspaceAppEntity.ID]? = nil,
        in environment: AppEnvironment? = AppEnvironment.active,
        appLock: AppLockCoordinator = .shared
    ) async throws {
        try await enqueueReindex(
            in: environment,
            appLock: appLock,
            snapshot: { env, lock in
                if let identifiers {
                    return HCWorkspaceEntityQuery.resolveEntities(for: identifiers, in: env, appLock: lock)
                }
                return HCWorkspaceEntityQuery.snapshotEntities(in: env, appLock: lock)
            },
            write: driver.indexWorkspaces
        )
    }

    func reindexSessions(
        identifiers: [HCSessionAppEntity.ID]? = nil,
        in environment: AppEnvironment? = AppEnvironment.active,
        appLock: AppLockCoordinator = .shared
    ) async throws {
        try await enqueueReindex(
            in: environment,
            appLock: appLock,
            snapshot: { env, lock in
                if let identifiers {
                    return HCSessionEntityQuery.resolveEntities(for: identifiers, in: env, appLock: lock)
                }
                return HCSessionEntityQuery.snapshotEntities(in: env, appLock: lock)
            },
            write: driver.indexSessions
        )
    }

    /// Waits for all queued Spotlight operations to settle (used by tests).
    func drainPendingOperations() async {
        while let tail = serializedTail {
            await tail.value
            if serializedTail == nil || serializedTail == tail {
                break
            }
        }
    }

    private func enqueueReindex<Entity: Sendable>(
        in environment: AppEnvironment?,
        appLock: AppLockCoordinator,
        snapshot: @MainActor (AppEnvironment?, AppLockCoordinator) -> [Entity],
        write: @escaping @Sendable ([Entity]) async throws -> Void
    ) async throws {
        guard let initialBinding = Self.captureAuthorizedBinding(in: environment, appLock: appLock) else {
            await invalidate().value
            return
        }
        let expectedEpoch = invalidationEpoch
        let expectedBridgeGeneration = HCSpotlightIndexBridge.invalidationGeneration
        let entities = snapshot(environment, appLock)
        guard !entities.isEmpty else { return }

        let driver = self.driver
        let previous = serializedTail
        let operation = Task<Void, Error> { @MainActor [weak self, weak environment, weak appLock] in
            await previous?.value
            guard let self,
                  self.invalidationEpoch == expectedEpoch,
                  HCSpotlightIndexBridge.invalidationGeneration == expectedBridgeGeneration,
                  let appLock,
                  let currentBinding = Self.captureAuthorizedBinding(in: environment, appLock: appLock),
                  currentBinding == initialBinding else {
                return
            }
            try await write(entities)
            // Defense in depth: if an invalidation or binding shift happened while suspended in
            // CoreSpotlight XPC (even before a host invalidator was registered), purge immediately.
            let stillValid = self.invalidationEpoch == expectedEpoch
                && HCSpotlightIndexBridge.invalidationGeneration == expectedBridgeGeneration
                && Self.captureAuthorizedBinding(in: environment, appLock: appLock) == initialBinding
            if !stillValid {
                try? await driver.deleteAll()
            }
        }
        serializedTail = Task { @MainActor in
            _ = try? await operation.value
        }
        try await operation.value
    }
}

// MARK: - iOS / macOS 27 Cross-Device Identity, Ownership & System Reindexing

#if compiler(>=6.4)
@available(iOS 27.0, macOS 27.0, *)
extension HCWorkspaceAppEntity: SyncableEntity, OwnershipProvidingEntity {
    /// Deterministic cross-device identifier pairing local and stable workspace keys.
    var syncableIdentifier: SyncableEntityIdentifier<String, String> {
        SyncableEntityIdentifier(id: id)
    }

    /// Own/private workspaces return `[]` (`.unknown`); collaborative/IM workspaces return `.shared`.
    var ownership: EntityOwnership {
        isSharedWorkspace ? .shared : []
    }
}

@available(iOS 27.0, macOS 27.0, *)
extension HCSessionAppEntity: SyncableEntity, OwnershipProvidingEntity {
    /// Deterministic cross-device identifier pairing local and stable composite session keys.
    var syncableIdentifier: SyncableEntityIdentifier<String, String> {
        SyncableEntityIdentifier(id: id)
    }

    /// Own/private sessions return `[]` (`.unknown`); collaborative/IM sessions return `.shared`.
    var ownership: EntityOwnership {
        isSharedWorkspace ? .shared : []
    }
}

@available(iOS 27.0, macOS 27.0, *)
extension HCWorkspaceEntityQuery: IndexedEntityQuery {
    func reindexEntities(
        for identifiers: [HCWorkspaceAppEntity.ID],
        indexDescription: CSSearchableIndexDescription
    ) async throws {
        try await HCSpotlightEntityIndexCoordinator.shared.reindexWorkspaces(identifiers: identifiers)
    }

    func reindexAllEntities(
        indexDescription: CSSearchableIndexDescription
    ) async throws {
        try await HCSpotlightEntityIndexCoordinator.shared.reindexWorkspaces(identifiers: nil)
    }
}

@available(iOS 27.0, macOS 27.0, *)
extension HCSessionEntityQuery: IndexedEntityQuery {
    func reindexEntities(
        for identifiers: [HCSessionAppEntity.ID],
        indexDescription: CSSearchableIndexDescription
    ) async throws {
        try await HCSpotlightEntityIndexCoordinator.shared.reindexSessions(identifiers: identifiers)
    }

    func reindexAllEntities(
        indexDescription: CSSearchableIndexDescription
    ) async throws {
        try await HCSpotlightEntityIndexCoordinator.shared.reindexSessions(identifiers: nil)
    }
}
#endif
