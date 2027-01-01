import CoreGraphics
import Testing
@testable import HappyClawChatUI

@Suite("Composer capsule / card presentation")
struct ComposerPresentationTests {
    @Test func restsAsCapsuleAcrossAllMobileFormFactorsAndCardOnlyOnMac() {
        #expect(HCComposerPresentation.keepsCardAtRest(isMac: false) == false)
        #expect(HCComposerPresentation.keepsCardAtRest(isMac: true) == true)

        #expect(HCComposerPresentation.resolve(isDesktop: false, focused: false, hasDraft: false, hasAttachments: false, hasQueuedItems: false) == .capsule)
        #expect(HCComposerPresentation.resolve(isDesktop: true, focused: false, hasDraft: false, hasAttachments: false, hasQueuedItems: false) == .card)
    }

    @Test func queuedFollowUpsKeepIdleMobileComposerInCapsuleWithDetachedTray() {
        let restingWithQueue = HCComposerPresentation.resolve(
            isDesktop: false,
            focused: false,
            hasDraft: false,
            hasAttachments: false,
            hasQueuedItems: true
        )
        #expect(restingWithQueue == .capsule)
        // Mobile always uses `.detachedAboveComposer` (both at rest and when expanded to `.card`)
        // so `QueuedFollowUpsPanel` keeps stable SwiftUI identity and scroll/editor focus across transitions.
        #expect(
            HCComposerQueuedTrayPlacement.resolve(keepsCardAtRest: false, hasQueuedItems: true)
                == .detachedAboveComposer
        )
        #expect(
            HCComposerQueuedTrayPlacement.resolve(keepsCardAtRest: false, hasQueuedItems: false)
                == .hidden
        )
        #expect(
            HCComposerQueuedTrayPlacement.resolve(keepsCardAtRest: true, hasQueuedItems: true)
                == .fusedInsideCard
        )

        // While editing an inline queued item (without focusing the composer field), keyboard
        // activity belongs to the queued editor so the composer remains a compact `.capsule`.
        #expect(
            HCComposerPresentation.isComposerFocusedForPresentation(
                isComposerFieldFocused: false,
                isKeyboardActive: true,
                isEditingQueuedItem: true
            ) == false
        )
        // Focusing the composer field itself opens `.card` even while a queued item is in edit state.
        #expect(
            HCComposerPresentation.isComposerFocusedForPresentation(
                isComposerFieldFocused: true,
                isKeyboardActive: true,
                isEditingQueuedItem: true
            ) == true
        )
        #expect(
            HCComposerPresentation.isComposerFocusedForPresentation(
                isComposerFieldFocused: false,
                isKeyboardActive: true,
                isEditingQueuedItem: false
            ) == true
        )
    }

    @Test func opensIntoCardForEditingDraftOrAttachments() {
        #expect(HCComposerPresentation.resolve(isDesktop: false, focused: true, hasDraft: false, hasAttachments: false, hasQueuedItems: false) == .card)
        #expect(HCComposerPresentation.resolve(isDesktop: false, focused: false, hasDraft: true, hasAttachments: false, hasQueuedItems: false) == .card)
        #expect(HCComposerPresentation.resolve(isDesktop: false, focused: false, hasDraft: false, hasAttachments: true, hasQueuedItems: false) == .card)
        #expect(HCComposerPresentation.resolve(isDesktop: false, focused: true, hasDraft: false, hasAttachments: false, hasQueuedItems: true) == .card)
    }

    @Test func capsuleMetricsAndAlmaHomeIndicatorDockPadding() {
        #expect(HCComposerMetrics.capsuleFieldHeight == 44)
        #expect(HCComposerMetrics.capsuleRestingHeight == 48)
        #expect(HCComposerMetrics.queuedTrayCapsuleSpacing == 6)
        #expect(HCComposerMetrics.detachedQueuedTrayRadius == 16)

        // Bottom safe-area derivation from safe-area dock maxY vs full-bleed backing maxY.
        #expect(HCComposerMetrics.resolvedBottomSafeAreaInset(dockMaxY: 810, extendedBottomMaxY: 844) == 34)
        #expect(HCComposerMetrics.resolvedBottomSafeAreaInset(dockMaxY: 657, extendedBottomMaxY: 678) == 21)
        #expect(HCComposerMetrics.resolvedBottomSafeAreaInset(dockMaxY: 667, extendedBottomMaxY: 667) == 0)
        #expect(HCComposerMetrics.resolvedBottomSafeAreaInset(dockMaxY: 700, extendedBottomMaxY: 680) == 0)
        #expect(HCComposerMetrics.resolvedBottomSafeAreaInset(dockMaxY: .nan, extendedBottomMaxY: 844) == 0)

        // Floating over Home Indicator (iPhone 34pt, Duo 21pt, iPad 20pt): flush 0pt gap.
        #expect(HCComposerMetrics.dockBottomPadding(isMac: false, isSoftwareKeyboardVisible: false, bottomSafeAreaInset: 34) == 0)
        #expect(HCComposerMetrics.dockBottomPadding(isMac: false, isSoftwareKeyboardVisible: false, bottomSafeAreaInset: 21) == 0)
        #expect(HCComposerMetrics.dockBottomPadding(isMac: false, isSoftwareKeyboardVisible: false, bottomSafeAreaInset: 20) == 0)
        // Docked software keyboard: 8pt clearance above the keyboard even if safe area is non-zero.
        #expect(HCComposerMetrics.dockBottomPadding(isMac: false, isSoftwareKeyboardVisible: true, bottomSafeAreaInset: 0) == 8)
        #expect(HCComposerMetrics.dockBottomPadding(isMac: false, isSoftwareKeyboardVisible: true, bottomSafeAreaInset: 34) == 8)
        // Home-button device / floating window with no bottom safe area: 8pt clearance from edge.
        #expect(HCComposerMetrics.dockBottomPadding(isMac: false, isSoftwareKeyboardVisible: false, bottomSafeAreaInset: 0) == 8)
        #expect(HCComposerMetrics.dockBottomPadding(isMac: false, isSoftwareKeyboardVisible: false, bottomSafeAreaInset: .nan) == 8)
        // macOS desktop: 8pt window-bottom clearance.
        #expect(HCComposerMetrics.dockBottomPadding(isMac: true, isSoftwareKeyboardVisible: false, bottomSafeAreaInset: 0) == 8)
    }

    @Test func placeholderFollowsFollowUpMode() {
        #expect(HCComposerPlaceholder.text(streaming: false, steer: true) == "发消息，/ 命令，@ 文件")
        #expect(HCComposerPlaceholder.text(streaming: true, steer: false) == "追问（排队发送）")
        #expect(HCComposerPlaceholder.text(streaming: true, steer: true) == "插队引导当前回复…")
    }

    @Test func motionMatchesSpec() {
        #expect(HCComposerMotion.pressScale == 0.75)
        #expect(HCComposerMotion.swapFrom < 0.01)
        #expect(HCComposerMotion.swapTo == 0.2)
    }
}
