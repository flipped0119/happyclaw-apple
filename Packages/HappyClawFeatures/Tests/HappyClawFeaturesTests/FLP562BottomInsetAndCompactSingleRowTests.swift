import CoreGraphics
import SwiftUI
import Testing
import HappyClawChatUI
@testable import HappyClawFeatures

@Suite("FLP-562 · Bottom Inset Dedup & Compact Single-Row Dock Policy")
struct FLP562BottomInsetAndCompactSingleRowTests {
    @Test("Compact collapsed mode merges BackgroundWorkDockView inline on the leading side of the 44pt bottom row")
    func compactCollapsedMergesBackgroundWorkDockInlineSingleRow() {
        #expect(
            HCChatBottomAccessoryLayoutPolicy.backgroundDockPlacement(
                isTabletopDeck: false,
                isCompactFloatingCollapsed: true,
                hasBlockingApprovalBanner: false
            ) == .inlineLeadingWithCompactCluster
        )

        // Single-row compact collapsed bar stays strictly 48–56pt tall (48pt above Home Indicator).
        let overHomeIndicatorHeight = HCChatBottomAccessoryLayoutPolicy.compactCollapsedRowHeight(
            bottomPadding: HCComposerMetrics.dockBottomPadding(
                isMac: false,
                isSoftwareKeyboardVisible: false,
                bottomSafeAreaInset: 35
            )
        )
        #expect(overHomeIndicatorHeight == 48)

        let noSafeAreaHeight = HCChatBottomAccessoryLayoutPolicy.compactCollapsedRowHeight(
            bottomPadding: HCComposerMetrics.dockBottomPadding(
                isMac: false,
                isSoftwareKeyboardVisible: false,
                bottomSafeAreaInset: 0
            )
        )
        #expect(noSafeAreaHeight == 56)
        #expect(HCChatBottomAccessoryLayoutPolicy.compactCollapsedMinSpacerWidth >= 8)
    }

    @Test("Expanded composer, Tabletop deck, and blocking approval banner preserve FLP-533 upper trailing dock placement")
    @MainActor
    func expandedTabletopAndApprovalBannerKeepUpperTrailingPlacement() {
        #expect(
            HCChatBottomAccessoryLayoutPolicy.backgroundDockPlacement(
                isTabletopDeck: false,
                isCompactFloatingCollapsed: false,
                hasBlockingApprovalBanner: false
            ) == .upperTrailingRow
        )
        #expect(
            HCChatBottomAccessoryLayoutPolicy.backgroundDockPlacement(
                isTabletopDeck: true,
                isCompactFloatingCollapsed: true,
                hasBlockingApprovalBanner: false
            ) == .upperTrailingRow
        )
        #expect(
            HCChatBottomAccessoryLayoutPolicy.backgroundDockPlacement(
                isTabletopDeck: false,
                isCompactFloatingCollapsed: true,
                hasBlockingApprovalBanner: true
            ) == .upperTrailingRow
        )
        #expect(BackgroundWorkDockView.dockHorizontalAlignment == .trailing)
        #expect(HCChatBottomAccessoryLayoutPolicy.backgroundDockAlignment == .trailing)
        #expect(HCChatBottomAccessoryLayoutPolicy.usesLeadingSpacer == true)
        #expect(HCChatBottomAccessoryLayoutPolicy.placesJumpButtonTrailingOfBackgroundDock == true)
    }

    @Test("BackgroundWorkDockView allows leading override for compact single-row while defaulting to trailing")
    @MainActor
    func backgroundWorkDockHorizontalAlignmentOverride() {
        let defaultDock = BackgroundWorkDockView()
        #expect(defaultDock.horizontalAlignment == .trailing)

        let compactInlineDock = BackgroundWorkDockView(
            isKeyboardActive: false,
            bottomSpacing: 0,
            horizontalAlignment: .leading
        )
        #expect(compactInlineDock.horizontalAlignment == .leading)
    }

    @Test("Live visibility gate ignores delayed outgoing dock onDisappear(false) after replacement dock appears across collapsed/expanded switches")
    @MainActor
    func visibilityGateIgnoresStaleOutgoingDisappearAcrossPlacementSwitches() {
        let gate = HCBackgroundWorkDockVisibilityGate(activePlacement: .inlineLeadingWithCompactCluster)
        var hasCapsule = false

        // Inline collapsed dock appears and reports visible.
        hasCapsule = gate.resolvedVisibility(true, from: .inlineLeadingWithCompactCluster, current: hasCapsule)
        #expect(hasCapsule == true)

        // User taps expand: placement switches to `.upperTrailingRow`, new upper dock reports `true`,
        // THEN the outgoing inline dock fires delayed `.onDisappear -> onVisibilityChange(false)`.
        gate.setActivePlacement(.upperTrailingRow)
        hasCapsule = gate.resolvedVisibility(true, from: .upperTrailingRow, current: hasCapsule)
        #expect(hasCapsule == true)
        hasCapsule = gate.resolvedVisibility(false, from: .inlineLeadingWithCompactCluster, current: hasCapsule)
        #expect(hasCapsule == true)

        // Legitimate hide from the currently active upper dock still clears `hasCapsule`.
        hasCapsule = gate.resolvedVisibility(false, from: .upperTrailingRow, current: hasCapsule)
        #expect(hasCapsule == false)

        // Symmetric reverse transition (expanded -> collapsed): outgoing upper `.onDisappear(false)`
        // after inline dock reported `true` must not wipe out `hasCapsule`.
        gate.setActivePlacement(.inlineLeadingWithCompactCluster)
        hasCapsule = gate.resolvedVisibility(true, from: .inlineLeadingWithCompactCluster, current: hasCapsule)
        #expect(hasCapsule == true)
        hasCapsule = gate.resolvedVisibility(false, from: .upperTrailingRow, current: hasCapsule)
        #expect(hasCapsule == true)
    }
}
