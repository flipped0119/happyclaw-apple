import CoreGraphics
import Testing
@testable import HappyClawDesignSystem

@Suite("HCFirstFittingLabel Selection Tests (FLP-463)")
struct FirstFittingLabelTests {
    @Test func selectsFirstCandidateFittingAvailableWidth() {
        let widths: [CGFloat] = [120, 48]
        #expect(HCFirstFittingLayout.selectIndex(availableWidth: nil, idealWidths: widths) == 0)
        #expect(HCFirstFittingLayout.selectIndex(availableWidth: 160, idealWidths: widths) == 0)
        #expect(HCFirstFittingLayout.selectIndex(availableWidth: 120, idealWidths: widths) == 0)
        #expect(HCFirstFittingLayout.selectIndex(availableWidth: 80, idealWidths: widths) == 1)
        #expect(HCFirstFittingLayout.selectIndex(availableWidth: 32, idealWidths: widths) == 1)
    }
}
