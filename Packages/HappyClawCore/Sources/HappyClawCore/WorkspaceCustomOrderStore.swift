import Foundation

/// Platform-independent target position for a drag-to-reorder operation.
/// Mirrors `SwiftUI.ReorderDifference.Destination.Position` without importing SwiftUI.
public enum HCReorderDestination<ID: Hashable & Sendable>: Equatable, Hashable, Sendable {
    /// Insert the moved items immediately before the item with the given identifier.
    case before(ID)
    /// Append the moved items to the end of the collection.
    case end
}

/// Platform-independent reorder diff with an O(N) in-place, order-preserving algorithm.
public struct HCReorderOperation<ID: Hashable & Sendable>: Equatable, Hashable, Sendable {
    public typealias Position = HCReorderDestination<ID>

    public let sources: [ID]
    public let destination: Position

    public init(sources: [ID], destination: Position) {
        self.sources = sources
        self.destination = destination
    }

    /// Applies the reorder operation in place to a collection of `Identifiable` elements.
    public func apply<C>(to collection: inout C)
        where C: RangeReplaceableCollection,
              C.Element: Identifiable,
              C.Element.ID == ID
    {
        apply(to: &collection, id: \.id)
    }

    /// Applies the reorder operation in place to a collection of raw identifiers.
    public func apply<C>(to ids: inout C)
        where C: RangeReplaceableCollection,
              C.Element == ID
    {
        apply(to: &ids, id: { $0 })
    }

    /// Applies the reorder operation in a single O(N) in-place pass using a `Set` for O(1) membership.
    ///
    /// Edge cases handled:
    /// - Empty `collection` or empty `sources`: no-op.
    /// - `sources` containing IDs absent from `collection`: absent IDs are ignored; if none match, no-op.
    /// - Multi-source move: preserves the moved elements' relative order from `collection`.
    /// - Moving to own position (`destination == .before(id)` where `id` is itself in `sources`):
    ///   anchors to the first non-moving element after `id` (or `.end` if none follows) so moving
    ///   an item onto itself is a clean no-op rather than jumping to the end.
    /// - Missing target ID (`destination == .before(missingID)`): appends moved elements to `.end`,
    ///   matching Apple's `ReorderDifference` reference implementation.
    public func apply<C>(to collection: inout C, id: (C.Element) -> ID)
        where C: RangeReplaceableCollection
    {
        let moving = Set(sources)
        guard !moving.isEmpty, !collection.isEmpty else { return }

        let targetID: ID?
        let targetIsMoving: Bool
        switch destination {
        case .before(let anchorID):
            targetID = anchorID
            targetIsMoving = moving.contains(anchorID)
        case .end:
            targetID = nil
            targetIsMoving = false
        }

        var moved: [C.Element] = []
        moved.reserveCapacity(moving.count)
        var keptCount = 0
        var insertOffset: Int?
        var seenTarget = false

        collection.removeAll { element in
            let elementID = id(element)
            if moving.contains(elementID) {
                if targetIsMoving, elementID == targetID {
                    seenTarget = true
                }
                moved.append(element)
                return true
            }

            if insertOffset == nil {
                if targetIsMoving {
                    if seenTarget {
                        insertOffset = keptCount
                    }
                } else if let targetID, elementID == targetID {
                    insertOffset = keptCount
                }
            }
            keptCount += 1
            return false
        }

        guard !moved.isEmpty else { return }

        switch destination {
        case .before:
            if let offset = insertOffset {
                let insertionIndex = collection.index(collection.startIndex, offsetBy: offset)
                collection.insert(contentsOf: moved, at: insertionIndex)
            } else {
                collection.append(contentsOf: moved)
            }
        case .end:
            collection.append(contentsOf: moved)
        }
    }

    /// Returns a reordered copy of an `Identifiable` collection.
    public func applying<C>(to collection: C) -> C
        where C: RangeReplaceableCollection,
              C.Element: Identifiable,
              C.Element.ID == ID
    {
        var copy = collection
        apply(to: &copy)
        return copy
    }

    /// Returns a reordered copy of an identifier collection.
    public func applying<C>(to ids: C) -> C
        where C: RangeReplaceableCollection,
              C.Element == ID
    {
        var copy = ids
        apply(to: &copy)
        return copy
    }
}

/// Persists account-scoped custom workspace ordering in `UserDefaults`.
public final class HCWorkspaceCustomOrderStore: @unchecked Sendable {
    public static let defaultsKeyPrefix = "happyclaw.workspace_custom_order.v1"

    public let accountKey: String?
    public let isPersistent: Bool
    public let storageKey: String

    private let userDefaults: UserDefaults

    public init(
        userDefaults: UserDefaults = .standard,
        accountKey: String? = nil,
        isPersistent: Bool = true
    ) {
        self.userDefaults = userDefaults
        let normalizedAccountKey = Self.normalizedAccountKey(accountKey)
        self.accountKey = normalizedAccountKey
        self.isPersistent = isPersistent
        if let normalizedAccountKey {
            self.storageKey = "\(Self.defaultsKeyPrefix).\(normalizedAccountKey)"
        } else {
            self.storageKey = "\(Self.defaultsKeyPrefix).default"
        }
    }

    /// Loads the persisted workspace JID order for this account scope (empty if unset or non-persistent).
    public func loadOrder() -> [String] {
        guard isPersistent else { return [] }
        let stored = userDefaults.stringArray(forKey: storageKey) ?? []
        return Self.normalizedJids(stored)
    }

    /// Saves a normalized (deduplicated, non-empty) workspace JID order.
    /// Passing an empty array clears the persisted custom order.
    @discardableResult
    public func saveOrder(_ jids: [String]) -> [String] {
        let normalized = Self.normalizedJids(jids)
        guard isPersistent else { return normalized }
        if normalized.isEmpty {
            userDefaults.removeObject(forKey: storageKey)
        } else {
            userDefaults.set(normalized, forKey: storageKey)
        }
        return normalized
    }

    /// Whether a custom workspace order is currently saved for this account scope.
    public var hasCustomOrder: Bool {
        !loadOrder().isEmpty
    }

    /// Clears the saved custom order so callers revert to the default server/activity order.
    public func resetOrder() {
        guard isPersistent else { return }
        userDefaults.removeObject(forKey: storageKey)
    }

    /// Resolves `availableJids` against `savedOrder`:
    /// - Preserves the saved relative order for JIDs still present in `availableJids`.
    /// - Appends newly added / unrecorded JIDs in their original relative order.
    /// - Drops deleted JIDs that no longer exist in `availableJids`.
    public static func orderedWorkspaceJids(
        from availableJids: [String],
        savedOrder: [String]
    ) -> [String] {
        let uniqueAvailable = normalizedJids(availableJids)
        guard !savedOrder.isEmpty else { return uniqueAvailable }

        let availableSet = Set(uniqueAvailable)
        var result: [String] = []
        result.reserveCapacity(uniqueAvailable.count)
        var placed = Set<String>()
        placed.reserveCapacity(uniqueAvailable.count)

        for jid in savedOrder where availableSet.contains(jid) && placed.insert(jid).inserted {
            result.append(jid)
        }
        for jid in uniqueAvailable where placed.insert(jid).inserted {
            result.append(jid)
        }
        return result
    }

    /// Instance convenience using either an explicit `savedOrder` or the store's persisted order.
    public func orderedWorkspaceJids(
        from availableJids: [String],
        savedOrder: [String]? = nil
    ) -> [String] {
        Self.orderedWorkspaceJids(from: availableJids, savedOrder: savedOrder ?? loadOrder())
    }

    /// Orders arbitrary elements (such as `WorkspaceGroup` or `HCWorkspaceAttentionCandidate`)
    /// by their workspace JID using `savedOrder`.
    public static func ordering<Element>(
        _ elements: [Element],
        by id: (Element) -> String,
        savedOrder: [String]
    ) -> [Element] {
        guard !savedOrder.isEmpty, elements.count > 1 else { return elements }

        let orderedIds = orderedWorkspaceJids(from: elements.map(id), savedOrder: savedOrder)
        var elementsById: [String: Element] = [:]
        elementsById.reserveCapacity(elements.count)
        for element in elements {
            let key = id(element)
            if elementsById[key] == nil {
                elementsById[key] = element
            }
        }
        return orderedIds.compactMap { elementsById[$0] }
    }

    /// Applies a reorder diff to `currentOrder` and persists the resulting order when changed.
    @discardableResult
    public func applyReorder(
        currentOrder: [String],
        sources: [String],
        destination: HCReorderDestination<String>
    ) -> [String] {
        var updated = Self.normalizedJids(currentOrder)
        let original = updated
        HCReorderOperation(sources: sources, destination: destination).apply(to: &updated)
        if updated != original {
            return saveOrder(updated)
        }
        return updated
    }

    private static func normalizedAccountKey(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func normalizedJids(_ jids: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(jids.count)
        for jid in jids where !jid.isEmpty && seen.insert(jid).inserted {
            result.append(jid)
        }
        return result
    }
}
