import CoreGraphics
import Testing
@testable import HappyClawFeatures

struct ShareCardExportGeometryTests {
    @Test func smallCardKeepsPreferredScale() {
        #expect(HCShareCardExportGeometry.exportScale(width: 390, height: 800) == 3)
    }

    @Test func tallCardScalesDownWithinBudget() {
        let scale = HCShareCardExportGeometry.exportScale(width: 390, height: 6_000)
        #expect(scale < 3)
        #expect(scale >= 1)
        #expect(390 * 6_000 * scale * scale <= HCShareCardExportGeometry.maxPixels + 1)
    }

    @Test func neverBelowOne() {
        #expect(HCShareCardExportGeometry.exportScale(width: 4_000, height: 40_000) == 1)
    }

    @Test func degenerateSizeUsesPreferred() {
        #expect(HCShareCardExportGeometry.exportScale(width: 0, height: 0) == 3)
        #expect(HCShareCardExportGeometry.exportScale(width: 390, height: 900, preferred: 2) == 2)
    }

    @Test func exactBudgetBoundaryKeepsPreferred() {
        // 1_000 * 1_555.55 * 9 ≈ 14M
        let h = HCShareCardExportGeometry.maxPixels / 9 / 1_000
        #expect(HCShareCardExportGeometry.exportScale(width: 1_000, height: h) == 3)
    }
}
