import CoreGraphics
import Testing
@testable import HappyClawChatUI
#if canImport(UIKit)
import UIKit
#endif

@Suite("ChatCollectionTopInset & ChatTraceStyle")
struct ChatCollectionTopInsetTests {
    @Test("Preserves SwiftUI safeAreaBar top clearance when ignoresSafeArea zeroes UIKit safeAreaInsets")
    func preservesSafeAreaBarInsetWhenUIKitSafeAreaIsZero() {
        #expect(
            ChatCollectionTopInset.resolvedContentInsetTop(
                extraTopInset: 0,
                minimumSafeAreaTop: 114,
                uiKitSafeAreaTop: 0
            ) == 114
        )
    }

    @Test("Never double-insets when UIKit already received full top safe area")
    func avoidsDoubleInsettingWhenUIKitMatchesSafeArea() {
        #expect(
            ChatCollectionTopInset.resolvedContentInsetTop(
                extraTopInset: 0,
                minimumSafeAreaTop: 106,
                uiKitSafeAreaTop: 106
            ) == 0
        )
    }

    @Test("Applies only the missing delta when UIKit only received status bar safe area")
    func appliesDeltaBetweenSafeAreaBarAndStatusBar() {
        #expect(
            ChatCollectionTopInset.resolvedContentInsetTop(
                extraTopInset: 0,
                minimumSafeAreaTop: 114,
                uiKitSafeAreaTop: 62
            ) == 52
        )
    }

    @Test("Honors explicit extraTopInset when larger than safe-area delta and clamps negatives")
    func honorsExtraTopInsetAndClampsNegatives() {
        #expect(
            ChatCollectionTopInset.resolvedContentInsetTop(
                extraTopInset: 56,
                minimumSafeAreaTop: 100,
                uiKitSafeAreaTop: 62
            ) == 56
        )
        #expect(
            ChatCollectionTopInset.resolvedContentInsetTop(
                extraTopInset: -10,
                minimumSafeAreaTop: -20,
                uiKitSafeAreaTop: -5
            ) == 0
        )
    }

    @Test("Trace disclosures use frameless flat container on both iOS and macOS")
    func traceDisclosuresUseFlatContainerOnAllPlatforms() {
        #expect(ChatTraceStyle.usesFlatContainer(isMac: false) == true)
        #expect(ChatTraceStyle.usesFlatContainer(isMac: true) == true)
    }

    @Test("Chat collection list enforces visible soft scroll-edge blur on both top and bottom (FLP-488)")
    @MainActor
    func chatCollectionEnforcesSoftTopAndBottomEdgeEffects() {
        #expect(ChatCollectionEdgeEffectPolicy.topStyle == .soft)
        #expect(ChatCollectionEdgeEffectPolicy.isTopHidden == false)
        #expect(ChatCollectionEdgeEffectPolicy.bottomStyle == .soft)
        #expect(ChatCollectionEdgeEffectPolicy.isBottomHidden == false)
        #if canImport(UIKit)
        if #available(iOS 26.0, *) {
            let scrollView = UIScrollView()
            scrollView.topEdgeEffect.style = .automatic
            scrollView.topEdgeEffect.isHidden = true
            scrollView.bottomEdgeEffect.style = .automatic
            scrollView.bottomEdgeEffect.isHidden = true
            ChatCollectionList.applyEdgeEffects(to: scrollView)
            #expect(scrollView.topEdgeEffect.style == .soft)
            #expect(scrollView.topEdgeEffect.isHidden == false)
            #expect(scrollView.bottomEdgeEffect.style == .soft)
            #expect(scrollView.bottomEdgeEffect.isHidden == false)
        }
        #endif
    }
}
