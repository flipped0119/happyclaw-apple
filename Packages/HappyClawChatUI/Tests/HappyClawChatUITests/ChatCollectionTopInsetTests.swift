import CoreGraphics
import Testing
@testable import HappyClawChatUI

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
}
