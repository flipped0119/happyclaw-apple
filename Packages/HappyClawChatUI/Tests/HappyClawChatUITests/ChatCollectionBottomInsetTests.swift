import CoreGraphics
import Testing
@testable import HappyClawChatUI

@Suite("FLP-498 Floating Glass Bottom Inset & Slim Composer Metrics")
struct ChatCollectionBottomInsetTests {
    @Test("Computes exact overlap from full-bleed list bottom to floating dock top across keyboard states")
    func floatingDockOverlapAcrossKeyboardStates() {
        // iPhone portrait, keyboard down: list reaches physical bottom 844, dock rests above 34pt Home Indicator.
        #expect(ChatCollectionBottomInset.overlap(listMaxY: 844, dockMinY: 724) == 120)
        // Software keyboard up: list shrinks to keyboard top 508, 88pt dock sits right above keyboard.
        #expect(ChatCollectionBottomInset.overlap(listMaxY: 508, dockMinY: 420) == 88)
        // Non-overlapping or invalid coordinates clamp safely to 0.
        #expect(ChatCollectionBottomInset.overlap(listMaxY: 500, dockMinY: 520) == 0)
        #expect(ChatCollectionBottomInset.overlap(listMaxY: .nan, dockMinY: 400) == 0)
        #expect(ChatCollectionBottomInset.overlap(listMaxY: 800, dockMinY: .infinity) == 0)
    }

    @Test("Resolves contentInset.bottom without double-insetting UIKit safeAreaInsets.bottom")
    func resolvedContentInsetBottomAvoidsDoubleInsetting() {
        // Full-bleed ignoresSafeArea zeroes UIKit safeAreaInsets.bottom -> full overlap applied.
        #expect(
            ChatCollectionBottomInset.resolvedContentInsetBottom(
                dockOverlap: 120,
                uiKitSafeAreaBottom: 0
            ) == 120
        )
        // When UIKit already reports Home Indicator safe area, only the delta is added.
        #expect(
            ChatCollectionBottomInset.resolvedContentInsetBottom(
                dockOverlap: 120,
                uiKitSafeAreaBottom: 34
            ) == 86
        )
        // Clamps negative or non-finite inputs safely.
        #expect(
            ChatCollectionBottomInset.resolvedContentInsetBottom(
                dockOverlap: 20,
                uiKitSafeAreaBottom: 34
            ) == 0
        )
        #expect(
            ChatCollectionBottomInset.resolvedContentInsetBottom(
                dockOverlap: .nan,
                uiKitSafeAreaBottom: -5
            ) == 0
        )
    }

    @Test("Composer surface stays translucent Liquid Glass while floating and solid when docked or Reduce Transparency")
    func composerSurfaceTranslucentWhenFloating() {
        #expect(HCComposerSurface.usesSolidBacking(flat: false, reduceTransparency: false, reduceGlassEffects: false) == false)
        #expect(HCComposerSurface.usesSolidBacking(flat: true, reduceTransparency: false, reduceGlassEffects: false) == true)
        #expect(HCComposerSurface.usesSolidBacking(flat: false, reduceTransparency: true, reduceGlassEffects: false) == true)
        #expect(HCComposerSurface.usesSolidBacking(flat: false, reduceTransparency: false, reduceGlassEffects: true) == true)
    }

    @Test("Slim resting empty composer fits within 82–88pt target while keeping 44pt touch hit targets")
    func slimEmptyComposerHeightBudget() {
        let textMinHeight = HCComposerLayoutPolicy.composerTextMinHeight(isKeyboardActive: false, hasQueuedItems: false)
        let toolbarRowHeight = HCComposerHitTarget.minimum + HCComposerMetrics.toolbarBottomInset
        let estimatedEmptyCardHeight = textMinHeight + toolbarRowHeight
        #expect(HCComposerLayoutPolicy.emptyCardTargetHeightRange.contains(estimatedEmptyCardHeight))
        #expect(HCComposerHitTarget.minimum >= 44)
        #expect(HCComposerMetrics.radius * 2 >= HCComposerMetrics.capsuleFieldHeight + 2 * HCComposerMetrics.capsuleVerticalInset)
    }
}
