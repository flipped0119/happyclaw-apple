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
        // FLP-562: When `.hcSafeAreaBar(edge: .bottom)` already delivered the full dock height via
        // UIKit `safeAreaInsets.bottom` (96pt == 96pt), `extraContentInset` MUST be 0 (never 96).
        #expect(
            ChatCollectionBottomInset.resolvedContentInsetBottom(
                dockOverlap: 96,
                uiKitSafeAreaBottom: 96
            ) == 0
        )
        // When UIKit reports only partial bottom inset (< dockOverlap), only the net delta is added.
        #expect(
            ChatCollectionBottomInset.resolvedContentInsetBottom(
                dockOverlap: 96,
                uiKitSafeAreaBottom: 34
            ) == 62
        )
        // Optional breathing margin adds cleanly without double-insetting UIKit safeAreaBottom.
        #expect(
            ChatCollectionBottomInset.resolvedContentInsetBottom(
                dockOverlap: 96,
                breathingMargin: ChatCollectionBottomInset.breathingMargin,
                uiKitSafeAreaBottom: 96
            ) == ChatCollectionBottomInset.breathingMargin
        )
        #expect(
            ChatCollectionBottomInset.resolvedContentInsetBottom(
                dockOverlap: 96,
                breathingMargin: ChatCollectionBottomInset.breathingMargin,
                uiKitSafeAreaBottom: 34
            ) == 62 + ChatCollectionBottomInset.breathingMargin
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

    @Test("FLP-562: effectiveUIKitBottomInset detects both safeAreaInsets.bottom and adjustedContentInset auto-bar injection without double counting")
    func effectiveUIKitBottomInsetHandlesSafeAreaBarAdjustedContentInset() {
        // Standard UIKit safeAreaInsets.bottom path.
        #expect(
            ChatCollectionBottomInset.effectiveUIKitBottomInset(
                safeAreaBottom: 96,
                adjustedContentInsetBottom: 96,
                contentInsetBottom: 0
            ) == 96
        )
        // iOS 26/27 safeAreaBar adjustment surfaced via adjustedContentInset while safeAreaInsets.bottom == 0.
        #expect(
            ChatCollectionBottomInset.effectiveUIKitBottomInset(
                safeAreaBottom: 0,
                adjustedContentInsetBottom: 192,
                contentInsetBottom: 96
            ) == 96
        )
        // Full-bleed ignoresSafeArea where UIKit applies 0 automatic bottom inset and contentInset holds full overlap.
        #expect(
            ChatCollectionBottomInset.effectiveUIKitBottomInset(
                safeAreaBottom: 0,
                adjustedContentInsetBottom: 83,
                contentInsetBottom: 83
            ) == 0
        )
        // Non-finite or inverted values clamp safely to 0.
        #expect(
            ChatCollectionBottomInset.effectiveUIKitBottomInset(
                safeAreaBottom: .nan,
                adjustedContentInsetBottom: 50,
                contentInsetBottom: 80
            ) == 0
        )
    }

    @Test("FLP-562: collection bottomClearance uses light 8pt breathing margin instead of legacy 44pt void")
    func collectionBottomClearanceUsesLightBreathingMargin() {
        #expect(ChatCollectionBottomInset.breathingMargin == 8)
        #expect(ChatCollectionMetrics.bottomClearance == ChatCollectionBottomInset.breathingMargin)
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
