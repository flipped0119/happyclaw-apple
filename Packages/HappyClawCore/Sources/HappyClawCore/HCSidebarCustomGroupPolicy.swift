import Foundation

/// User-defined custom sidebar group stored per account.
public struct HCSidebarCustomGroup: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var createdAt: TimeInterval

    public init(id: String = UUID().uuidString, name: String, createdAt: TimeInterval = 0) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        createdAt = try c.decodeIfPresent(TimeInterval.self, forKey: .createdAt) ?? 0
    }
}

/// Exclusive sidebar slot for a conversation/workspace item.
/// Every item occupies at most one slot among `.pinned`, `.customGroup`, and `.recent`.
public enum HCSidebarSlot: Equatable, Hashable, Sendable {
    case pinned
    case customGroup(String)
    case recent
}

public struct HCSidebarProjectedCustomGroupSection<Item: Sendable>: Identifiable, Sendable {
    public let group: HCSidebarCustomGroup
    public let items: [Item]

    public var id: String { group.id }

    public init(group: HCSidebarCustomGroup, items: [Item]) {
        self.group = group
        self.items = items
    }
}

public struct HCSidebarSingleSlotPartition<Item: Sendable>: Sendable {
    public let pinned: [Item]
    public let customGroups: [HCSidebarProjectedCustomGroupSection<Item>]
    public let recent: [Item]

    public init(
        pinned: [Item],
        customGroups: [HCSidebarProjectedCustomGroupSection<Item>],
        recent: [Item]
    ) {
        self.pinned = pinned
        self.customGroups = customGroups
        self.recent = recent
    }
}

/// Pure single-slot sidebar projection guaranteeing mutual exclusion across
/// Pinned, Custom Groups, and Recent with zero duplicates.
public enum HCSidebarSlotProjection {
    public static func normalizedGroupName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(32))
    }

    public static func resolveSlot(
        isPinned: Bool,
        customGroupId: String?,
        definedGroupIds: Set<String>
    ) -> HCSidebarSlot {
        if isPinned {
            return .pinned
        }
        if let customGroupId, definedGroupIds.contains(customGroupId) {
            return .customGroup(customGroupId)
        }
        return .recent
    }

    public static func partition<Item: Sendable>(
        _ items: [Item],
        groups: [HCSidebarCustomGroup],
        key: (Item) -> String,
        isPinned: (Item) -> Bool,
        assignedGroupId: (String) -> String?
    ) -> HCSidebarSingleSlotPartition<Item> {
        let definedIds = Set(groups.map(\.id))
        var seenKeys = Set<String>()
        var pinned: [Item] = []
        var byGroupId: [String: [Item]] = [:]
        var recent: [Item] = []

        for item in items {
            let itemKey = key(item)
            guard seenKeys.insert(itemKey).inserted else { continue }
            switch resolveSlot(
                isPinned: isPinned(item),
                customGroupId: assignedGroupId(itemKey),
                definedGroupIds: definedIds
            ) {
            case .pinned:
                pinned.append(item)
            case let .customGroup(groupId):
                byGroupId[groupId, default: []].append(item)
            case .recent:
                recent.append(item)
            }
        }

        let projectedGroups = groups.compactMap { group -> HCSidebarProjectedCustomGroupSection<Item>? in
            guard let members = byGroupId[group.id], !members.isEmpty else { return nil }
            return HCSidebarProjectedCustomGroupSection(group: group, items: members)
        }
        return HCSidebarSingleSlotPartition(pinned: pinned, customGroups: projectedGroups, recent: recent)
    }
}

public enum HCSidebarDeleteEligibility: Equatable, Sendable {
    case allowed
    case protectedInCustomGroup(groupName: String)

    public var isAllowed: Bool {
        self == .allowed
    }
}

/// Delete protection for resident sidebar items in custom groups.
/// Unarchived items residing in a defined custom group cannot be deleted until removed from the group or archived.
public enum HCSidebarSessionRemovalPolicy {
    public static func eligibility(
        isArchived: Bool,
        customGroupId: String?,
        groups: [HCSidebarCustomGroup]
    ) -> HCSidebarDeleteEligibility {
        guard !isArchived,
              let customGroupId,
              let group = groups.first(where: { $0.id == customGroupId })
        else {
            return .allowed
        }
        return .protectedInCustomGroup(groupName: group.name)
    }

    public static func protectionMessage(groupName: String) -> String {
        "该会话位于自定义分组「\(groupName)」中，请先将其移出分组或归档后再删除。"
    }
}
