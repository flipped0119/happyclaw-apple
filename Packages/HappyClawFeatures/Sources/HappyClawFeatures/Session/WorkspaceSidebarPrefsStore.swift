import Foundation
import HappyClawCore
import Observation

@MainActor
@Observable
public final class WorkspaceSidebarPrefsStore {
    private struct Snapshot: Codable {
        var archivedJids: Set<String> = []
        var expandedAllAgentIds: Set<String> = []
        var customIcons: [String: String] = [:]
        var customGroups: [HCSidebarCustomGroup] = []
        var sessionGroupByRuntimeKey: [String: String] = [:]
        var archivedSessionKeys: Set<String> = []

        init() {}

        enum CodingKeys: String, CodingKey {
            case archivedJids
            case expandedAllAgentIds
            case customIcons
            case customGroups
            case sessionGroupByRuntimeKey
            case archivedSessionKeys
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            archivedJids = try c.decodeIfPresent(Set<String>.self, forKey: .archivedJids) ?? []
            expandedAllAgentIds = try c.decodeIfPresent(Set<String>.self, forKey: .expandedAllAgentIds) ?? []
            customIcons = try c.decodeIfPresent([String: String].self, forKey: .customIcons) ?? [:]
            customGroups = try c.decodeIfPresent([HCSidebarCustomGroup].self, forKey: .customGroups) ?? []
            sessionGroupByRuntimeKey = try c.decodeIfPresent([String: String].self, forKey: .sessionGroupByRuntimeKey) ?? [:]
            archivedSessionKeys = try c.decodeIfPresent(Set<String>.self, forKey: .archivedSessionKeys) ?? []
        }
    }

    private let userDefaults: UserDefaults
    private let isPersistent: Bool
    private var namespace: String
    private var userId: String?
    private var snapshot = Snapshot()
    @ObservationIgnored private var archiveRevisionBySessionKey: [String: UInt64] = [:]
    @ObservationIgnored public private(set) var accountIdentityEpoch: UInt64 = 0
    public private(set) var groupsRevision: UInt64 = 0

    public var archivedJids: Set<String> { snapshot.archivedJids }
    public var expandedAllAgentIds: Set<String> { snapshot.expandedAllAgentIds }
    public var customIcons: [String: String] { snapshot.customIcons }
    public var customGroups: [HCSidebarCustomGroup] { snapshot.customGroups }
    public var sessionGroupByRuntimeKey: [String: String] { snapshot.sessionGroupByRuntimeKey }
    public var archivedSessionKeys: Set<String> { snapshot.archivedSessionKeys }

    public init(userDefaults: UserDefaults, namespace: String, userId: String? = nil, isPersistent: Bool = true) {
        self.userDefaults = userDefaults
        self.namespace = namespace
        self.userId = Self.normalized(userId)
        self.isPersistent = isPersistent
        load()
    }

    public func isArchived(_ jid: String) -> Bool { archivedJids.contains(jid) }

    public func setArchived(_ archived: Bool, for jid: String) {
        guard archived != isArchived(jid) else { return }
        if archived { snapshot.archivedJids.insert(jid) } else { snapshot.archivedJids.remove(jid) }
        save()
    }

    public func toggleArchived(_ jid: String) { setArchived(!isArchived(jid), for: jid) }

    public func isAgentExpandedAll(_ id: String) -> Bool { expandedAllAgentIds.contains(id) }

    public func setAgentExpandedAll(_ expanded: Bool, for id: String) {
        guard expanded != isAgentExpandedAll(id) else { return }
        if expanded { snapshot.expandedAllAgentIds.insert(id) } else { snapshot.expandedAllAgentIds.remove(id) }
        save()
    }

    public func toggleAgentExpandedAll(_ id: String) {
        setAgentExpandedAll(!isAgentExpandedAll(id), for: id)
    }

    public func customIcon(for jid: String) -> String? { customIcons[jid] }

    public func setCustomIcon(_ icon: String?, for jid: String) {
        let value = icon?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value {
            guard value.count == 1, let character = value.first,
                  HCAccountAvatarContent.isPictographic(character) else { return }
        }
        guard value != customIcon(for: jid) else { return }
        snapshot.customIcons[jid] = value
        save()
    }

    // MARK: - Custom Sidebar Groups & Session Archive State

    @discardableResult
    public func createCustomGroup(
        named rawName: String,
        id: String = UUID().uuidString,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> HCSidebarCustomGroup? {
        guard let normalized = HCSidebarSlotProjection.normalizedGroupName(rawName) else { return nil }
        if let existing = snapshot.customGroups.first(where: { $0.name.caseInsensitiveCompare(normalized) == .orderedSame }) {
            return existing
        }
        let group = HCSidebarCustomGroup(id: id, name: normalized, createdAt: now)
        snapshot.customGroups.append(group)
        groupsRevision &+= 1
        save()
        return group
    }

    public func deleteCustomGroup(id: String) {
        let beforeCount = snapshot.customGroups.count
        snapshot.customGroups.removeAll { $0.id == id }
        let removedAnyMapping = snapshot.sessionGroupByRuntimeKey.values.contains(id)
        if removedAnyMapping {
            snapshot.sessionGroupByRuntimeKey = snapshot.sessionGroupByRuntimeKey.filter { $0.value != id }
        }
        guard snapshot.customGroups.count != beforeCount || removedAnyMapping else { return }
        groupsRevision &+= 1
        save()
    }

    public func customGroupId(forSessionKey runtimeKey: String) -> String? {
        guard let groupId = snapshot.sessionGroupByRuntimeKey[runtimeKey],
              snapshot.customGroups.contains(where: { $0.id == groupId })
        else { return nil }
        return groupId
    }

    public func customGroup(forSessionKey runtimeKey: String) -> HCSidebarCustomGroup? {
        guard let groupId = customGroupId(forSessionKey: runtimeKey) else { return nil }
        return snapshot.customGroups.first { $0.id == groupId }
    }

    public func assignSession(
        _ runtimeKey: String,
        toGroup groupId: String?,
        clearsArchiveOnAssign: Bool = true
    ) {
        let validatedGroupId: String?
        if let groupId, snapshot.customGroups.contains(where: { $0.id == groupId }) {
            validatedGroupId = groupId
        } else {
            validatedGroupId = nil
        }
        let clearsArchive = clearsArchiveOnAssign && validatedGroupId != nil && snapshot.archivedSessionKeys.contains(runtimeKey)
        guard snapshot.sessionGroupByRuntimeKey[runtimeKey] != validatedGroupId || clearsArchive else { return }
        if clearsArchive {
            snapshot.archivedSessionKeys.remove(runtimeKey)
        }
        if let validatedGroupId {
            snapshot.sessionGroupByRuntimeKey[runtimeKey] = validatedGroupId
        } else {
            snapshot.sessionGroupByRuntimeKey.removeValue(forKey: runtimeKey)
        }
        groupsRevision &+= 1
        save()
    }

    public func isSessionArchived(_ runtimeKey: String) -> Bool {
        snapshot.archivedSessionKeys.contains(runtimeKey)
    }

    func archiveRevision(for runtimeKey: String) -> UInt64 {
        archiveRevisionBySessionKey[runtimeKey] ?? 0
    }

    public func setSessionArchived(_ archived: Bool, for runtimeKey: String) {
        guard archived != isSessionArchived(runtimeKey) else { return }
        if archived {
            snapshot.archivedSessionKeys.insert(runtimeKey)
        } else {
            snapshot.archivedSessionKeys.remove(runtimeKey)
        }
        archiveRevisionBySessionKey[runtimeKey, default: 0] &+= 1
        groupsRevision &+= 1
        save()
    }

    public func removeSessionMetadata(for runtimeKey: String) {
        let removedGroup = snapshot.sessionGroupByRuntimeKey.removeValue(forKey: runtimeKey) != nil
        let removedArchive = snapshot.archivedSessionKeys.remove(runtimeKey) != nil
        guard removedGroup || removedArchive else { return }
        groupsRevision &+= 1
        save()
    }

    private static func normalized(_ id: String?) -> String? {
        guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        return id
    }

    public func rebindNamespace(_ namespace: String, userId: String? = nil) {
        let uid = Self.normalized(userId)
        guard self.namespace != namespace || self.userId != uid else { return }
        self.namespace = namespace
        self.userId = uid
        accountIdentityEpoch &+= 1
        load()
    }

    public func resetForAccountUserChange(previousUserId: String?, newUserId: String) {
        accountIdentityEpoch &+= 1
        clearInMemory()
        if let oldId = Self.normalized(previousUserId) ?? userId, let oldKey = key(for: oldId) {
            userDefaults.removeObject(forKey: oldKey)
        }
        if let legacyKey = key(for: nil) { userDefaults.removeObject(forKey: legacyKey) }
        userId = Self.normalized(newUserId)
        load()
    }

    public func clearInMemory() {
        accountIdentityEpoch &+= 1
        snapshot = Snapshot()
        groupsRevision &+= 1
    }

    private var key: String? { key(for: userId) }

    private func key(for uid: String?) -> String? {
        guard isPersistent, !namespace.isEmpty, namespace != "signed-out" else { return nil }
        let base = "happyclaw.sidebar_workspace_prefs.v1.\(namespace)"
        return uid.map { "\(base).uid.\($0)" } ?? base
    }

    private func load() {
        guard let key, let data = userDefaults.data(forKey: key),
              let stored = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            clearInMemory()
            return
        }
        snapshot = stored
        groupsRevision &+= 1
    }

    private func save() {
        guard let key, let data = try? JSONEncoder().encode(snapshot) else { return }
        userDefaults.set(data, forKey: key)
    }
}
