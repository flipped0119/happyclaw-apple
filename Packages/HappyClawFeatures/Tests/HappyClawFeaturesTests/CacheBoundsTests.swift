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
}
