import SwiftUI
import Testing
@testable import HappyClawDesignSystem

@Suite("HCDuoOuterLayoutPolicy (FLP-473)")
struct HCDuoOuterLayoutPolicyTests {
    @Test("Half-screen medium/large sheets stay enabled on Duo outer & split views; full-height only on compact-height landscape")
    func fullHeightSheetGating() {
        #expect(HCDuoOuterLayoutPolicy.usesFullHeightSheet(hasVerticalToolbar: false) == false)
        #expect(HCDuoOuterLayoutPolicy.usesFullHeightSheet(hasVerticalToolbar: true) == false)
        #expect(HCDuoOuterLayoutPolicy.usesFullHeightSheet(hasVerticalToolbar: false, isCompactHeight: true) == true)
        #expect(HCDuoOuterLayoutPolicy.usesFullHeightSheet(hasVerticalToolbar: true, isCompactHeight: true) == true)
    }

    @Test("Inset-grouped alignment trims redundant outer padding on the vertical toolbar edge only")
    func insetGroupedAlignedPadding() {
        let standard = HCDuoOuterLayoutPolicy.insetGroupedAlignedPadding(base: 16, verticalToolbarEdge: nil)
        #expect(standard == EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))

        let trailingBar = HCDuoOuterLayoutPolicy.insetGroupedAlignedPadding(base: 16, verticalToolbarEdge: .trailing)
        #expect(trailingBar == EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 0))

        let leadingBar = HCDuoOuterLayoutPolicy.insetGroupedAlignedPadding(base: 16, verticalToolbarEdge: .leading)
        #expect(leadingBar == EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 16))

        let footerTrailingBar = HCDuoOuterLayoutPolicy.insetGroupedAlignedPadding(
            base: 20,
            verticalToolbarEdge: .trailing,
            verticalEdgePadding: 4
        )
        #expect(footerTrailingBar == EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 4))
    }

    @Test("Compact scope title reclaims horizontal width on iPhone Duo outer screen")
    func compactScopeTitleWidthBudget() {
        // Standard iPhone 393pt: retains existing 260pt chrome reserve (clamped to baseMinWidth 130).
        #expect(
            HCDuoOuterLayoutPolicy.compactScopeTitleMaxWidth(
                listWidth: 393,
                baseMinWidth: 130,
                hasVerticalToolbar: false,
                hasInlineInboxButton: true
            ) == 133
        )

        // Folded iPhone Duo (384pt safe width) with inline inbox badge: reclaims trailing rail buttons.
        #expect(
            HCDuoOuterLayoutPolicy.compactScopeTitleMaxWidth(
                listWidth: 384,
                baseMinWidth: 130,
                hasVerticalToolbar: true,
                hasInlineInboxButton: true
            ) == 236
        )

        // Folded iPhone Duo (384pt safe width) without inline inbox button: caps cleanly at 240pt.
        #expect(
            HCDuoOuterLayoutPolicy.compactScopeTitleMaxWidth(
                listWidth: 384,
                baseMinWidth: 130,
                hasVerticalToolbar: true,
                hasInlineInboxButton: false
            ) == 240
        )
    }

    @Test("Composer compensation adds bezel breathing room opposite the vertical system bar on compact widths")
    func composerVerticalBarCompensation() {
        #expect(
            HCDuoOuterLayoutPolicy.composerVerticalBarCompensation(isCompactWidth: true, verticalToolbarEdge: nil)
                == EdgeInsets()
        )
        #expect(
            HCDuoOuterLayoutPolicy.composerVerticalBarCompensation(isCompactWidth: true, verticalToolbarEdge: .trailing)
                == EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 0)
        )
        #expect(
            HCDuoOuterLayoutPolicy.composerVerticalBarCompensation(isCompactWidth: true, verticalToolbarEdge: .leading)
                == EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 6)
        )
        #expect(
            HCDuoOuterLayoutPolicy.composerVerticalBarCompensation(isCompactWidth: false, verticalToolbarEdge: .trailing)
                == EdgeInsets()
        )
    }
}
