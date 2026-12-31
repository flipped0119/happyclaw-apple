import Foundation
import Testing
@testable import HappyClawCore

@Suite("Workspace custom order & reorder diff")
struct WorkspaceCustomOrderTests {
    private struct SampleItem: Identifiable, Equatable, Sendable {
        let id: String
    }

    // MARK: - HCReorderOperation

    @Test("Move item forward before an earlier item")
    func moveBackwardToEarlierPosition() {
        var items = ["a", "b", "c", "d"]
        HCReorderOperation(sources: ["c"], destination: .before("a")).apply(to: &items)
        #expect(items == ["c", "a", "b", "d"])
    }

    @Test("Move item backward before a later item")
    func moveForwardToLaterPosition() {
        var items = ["a", "b", "c", "d"]
        HCReorderOperation(sources: ["a"], destination: .before("d")).apply(to: &items)
        #expect(items == ["b", "c", "a", "d"])
    }

    @Test("Move item to end")
    func moveToEnd() {
        var items = [SampleItem(id: "a"), SampleItem(id: "b"), SampleItem(id: "c")]
        HCReorderOperation(sources: ["a"], destination: .end).apply(to: &items)
        #expect(items.map(\.id) == ["b", "c", "a"])
    }

    @Test("Multi-source reorder preserves relative order of moved elements")
    func multiSourceReorderPreservesRelativeOrder() {
        var items = ["a", "b", "c", "d", "e"]
        // Even if `sources` is passed out of order, the single-pass Set algorithm captures
        // moved elements in their existing collection order.
        HCReorderOperation(sources: ["d", "b"], destination: .before("a")).apply(to: &items)
        #expect(items == ["b", "d", "a", "c", "e"])

        var moveToEnd = ["a", "b", "c", "d", "e"]
        HCReorderOperation(sources: ["e", "b", "c"], destination: .end).apply(to: &moveToEnd)
        #expect(moveToEnd == ["a", "d", "b", "c", "e"])
    }

    @Test("Missing destination target ID appends moved elements to end")
    func missingTargetIDAppendsToEnd() {
        var items = ["a", "b", "c"]
        HCReorderOperation(sources: ["a"], destination: .before("missing")).apply(to: &items)
        #expect(items == ["b", "c", "a"])
    }

    @Test("Moving an item onto itself or adjacent next item is a stable no-op")
    func moveToOwnPositionIsNoOp() {
        var middle = ["a", "b", "c", "d"]
        HCReorderOperation(sources: ["b"], destination: .before("b")).apply(to: &middle)
        #expect(middle == ["a", "b", "c", "d"])

        var last = ["a", "b", "c"]
        HCReorderOperation(sources: ["c"], destination: .before("c")).apply(to: &last)
        #expect(last == ["a", "b", "c"])

        var adjacent = ["a", "b", "c"]
        HCReorderOperation(sources: ["a"], destination: .before("b")).apply(to: &adjacent)
        #expect(adjacent == ["a", "b", "c"])

        var multiIncludingTarget = ["a", "b", "c", "d"]
        HCReorderOperation(sources: ["b", "c"], destination: .before("b")).apply(to: &multiIncludingTarget)
        #expect(multiIncludingTarget == ["a", "b", "c", "d"])
    }

    @Test("Empty collection, empty sources, and unknown sources are safe no-ops")
    func emptyAndUnknownBoundaries() {
        var empty: [String] = []
        HCReorderOperation(sources: ["a"], destination: .end).apply(to: &empty)
        #expect(empty.isEmpty)

        var items = ["a", "b", "c"]
        HCReorderOperation(sources: [], destination: .before("a")).apply(to: &items)
        #expect(items == ["a", "b", "c"])

        HCReorderOperation(sources: ["ghost"], destination: .before("a")).apply(to: &items)
        #expect(items == ["a", "b", "c"])
    }

    // MARK: - HCWorkspaceCustomOrderStore

    @Test("Merges saved order with newly added and deleted workspaces")
    func mergesAddedAndDeletedWorkspaces() {
        let resolved = HCWorkspaceCustomOrderStore.orderedWorkspaceJids(
            from: ["w1", "w2", "w4", "w5"],
            savedOrder: ["w3", "w2", "w1", "w3"]
        )
        // w3 was deleted -> dropped; w2, w1 kept in saved order; w4, w5 stably appended.
        #expect(resolved == ["w2", "w1", "w4", "w5"])

        let elements = [SampleItem(id: "w1"), SampleItem(id: "w2"), SampleItem(id: "w4")]
        let orderedElements = HCWorkspaceCustomOrderStore.ordering(
            elements,
            by: \.id,
            savedOrder: ["w4", "w2", "deleted"]
        )
        #expect(orderedElements.map(\.id) == ["w4", "w2", "w1"])
    }

    @Test("Persists reorder, isolates per accountKey, and resets to default")
    func persistenceAccountIsolationAndReset() throws {
        let defaults = try #require(TestDefaults.suite(named: "workspace-custom-order-\(UUID().uuidString)"))
        let accountA = HCWorkspaceCustomOrderStore(userDefaults: defaults, accountKey: "serverA.uid.1")
        let accountB = HCWorkspaceCustomOrderStore(userDefaults: defaults, accountKey: "serverA.uid.2")

        #expect(accountA.hasCustomOrder == false)
        #expect(accountB.hasCustomOrder == false)

        // No-op move does not persist a custom order.
        let noop = accountA.applyReorder(
            currentOrder: ["w1", "w2", "w3"],
            sources: ["w2"],
            destination: .before("w2")
        )
        #expect(noop == ["w1", "w2", "w3"])
        #expect(accountA.hasCustomOrder == false)

        // Real reorder persists for accountA only.
        let updatedA = accountA.applyReorder(
            currentOrder: ["w1", "w2", "w3"],
            sources: ["w3"],
            destination: .before("w1")
        )
        #expect(updatedA == ["w3", "w1", "w2"])
        #expect(accountA.hasCustomOrder == true)
        #expect(accountA.loadOrder() == ["w3", "w1", "w2"])

        // Account B stays completely isolated.
        #expect(accountB.hasCustomOrder == false)
        #expect(accountB.orderedWorkspaceJids(from: ["w1", "w2", "w3"]) == ["w1", "w2", "w3"])

        let updatedB = accountB.applyReorder(
            currentOrder: ["w1", "w2", "w3"],
            sources: ["w1"],
            destination: .end
        )
        #expect(updatedB == ["w2", "w3", "w1"])
        #expect(accountA.loadOrder() == ["w3", "w1", "w2"])
        #expect(accountB.loadOrder() == ["w2", "w3", "w1"])

        // Reloading with a new store instance for accountA reads the persisted order.
        let reloadedA = HCWorkspaceCustomOrderStore(userDefaults: defaults, accountKey: "serverA.uid.1")
        #expect(reloadedA.orderedWorkspaceJids(from: ["w1", "w2", "w3", "w4"]) == ["w3", "w1", "w2", "w4"])

        // Resetting accountA restores default ordering without affecting accountB.
        accountA.resetOrder()
        #expect(accountA.hasCustomOrder == false)
        #expect(accountA.orderedWorkspaceJids(from: ["w1", "w2", "w3"]) == ["w1", "w2", "w3"])
        #expect(accountB.loadOrder() == ["w2", "w3", "w1"])
    }

    @Test("Non-persistent store does not write to UserDefaults")
    func nonPersistentStoreDoesNotPersist() throws {
        let defaults = try #require(TestDefaults.suite(named: "workspace-custom-order-ephemeral-\(UUID().uuidString)"))
        let ephemeral = HCWorkspaceCustomOrderStore(
            userDefaults: defaults,
            accountKey: "demo",
            isPersistent: false
        )

        let reordered = ephemeral.applyReorder(
            currentOrder: ["w1", "w2"],
            sources: ["w2"],
            destination: .before("w1")
        )
        #expect(reordered == ["w2", "w1"])
        #expect(ephemeral.hasCustomOrder == false)
        #expect(defaults.object(forKey: ephemeral.storageKey) == nil)
    }
}
