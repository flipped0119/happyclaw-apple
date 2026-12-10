import Testing
@testable import HappyClawFeatures

@Suite("RFC-0003 P1-8 cache bounds")
struct CacheBoundsTests {
    @Test("No eviction at or below target")
    func underTarget() {
        #expect(HCCacheBounds.evictions(["a", "b"], target: 2) { _ in false }.isEmpty)
    }

    @Test("Evicts exactly the excess and never a protected key")
    func protectedKeysSurvive() {
        let keys = (0..<10).map { "k\($0)" }
        let drop = HCCacheBounds.evictions(keys, target: 4) { $0 == "k0" || $0 == "k1" }
        #expect(drop.count == 6)
        #expect(!drop.contains("k0") && !drop.contains("k1"))
    }

    @Test("When everything is protected the bound yields")
    func allProtected() {
        #expect(HCCacheBounds.evictions(["a", "b", "c"], target: 1) { _ in true }.isEmpty)
    }

    @Test("Evicts oldest first along insertion order")
    func oldestFirst() {
        let keys: Set<String> = ["new", "mid", "old"]
        let drop = HCCacheBounds.evictions(keys, insertionOrder: ["old", "mid", "new"], target: 1) { _ in false }
        #expect(drop == ["old", "mid"])
    }

    @Test("Insertion order appends new keys and forgets removed ones")
    func insertionOrderTracking() {
        let order = HCCacheBounds.updatedInsertionOrder(["a", "b"], old: ["a": 1, "b": 2], new: ["b": 2, "c": 3])
        #expect(order == ["b", "c"])
    }

    @Test("Trace keys of visible sessions and their workspace are protected")
    func traceKeyVisibility() {
        let visible: Set<String> = ["web:w#agent:s"]
        #expect(HCCacheBounds.isTraceKey("ns::web:w#agent:s::t1", visibleIn: visible))
        #expect(HCCacheBounds.isTraceKey("ns::web:w::t1", visibleIn: visible))
        #expect(!HCCacheBounds.isTraceKey("ns::web:x#agent:s::t1", visibleIn: visible))
        #expect(!HCCacheBounds.isTraceKey("ns::web:w#agent:s2::t1", visibleIn: visible))
        #expect(HCCacheBounds.isTraceKey("https://[::1]:3000|u::web:w#agent:s::t1", visibleIn: visible))
    }
}
