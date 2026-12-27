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
    }

    private let userDefaults: UserDefaults
    private let isPersistent: Bool
    private var namespace: String
    private var userId: String?
    private var snapshot = Snapshot()

    public var archivedJids: Set<String> { snapshot.archivedJids }
    public var expandedAllAgentIds: Set<String> { snapshot.expandedAllAgentIds }
    public var customIcons: [String: String] { snapshot.customIcons }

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

    private static func normalized(_ id: String?) -> String? {
        guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        return id
    }

    public func rebindNamespace(_ namespace: String, userId: String? = nil) {
        let uid = Self.normalized(userId)
        guard self.namespace != namespace || self.userId != uid else { return }
        self.namespace = namespace
        self.userId = uid
        load()
    }

    public func resetForAccountUserChange(previousUserId: String?, newUserId: String) {
        clearInMemory()
        if let oldId = Self.normalized(previousUserId) ?? userId, let oldKey = key(for: oldId) {
            userDefaults.removeObject(forKey: oldKey)
        }
        if let legacyKey = key(for: nil) { userDefaults.removeObject(forKey: legacyKey) }
        userId = Self.normalized(newUserId)
        load()
    }

    public func clearInMemory() { snapshot = Snapshot() }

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
    }

    private func save() {
        guard let key, let data = try? JSONEncoder().encode(snapshot) else { return }
        userDefaults.set(data, forKey: key)
    }
}
