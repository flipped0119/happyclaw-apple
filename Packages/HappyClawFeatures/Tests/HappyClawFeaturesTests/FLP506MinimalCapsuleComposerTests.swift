import CoreGraphics
import Testing
import HappyClawChatUI
@testable import HappyClawFeatures

@Suite("FLP-506 Minimal 48pt Floating Capsule, Detached Queued Tray & Alma Home Indicator Bottom Padding")
struct FLP506MinimalCapsuleComposerTests {
    @Test("All mobile form factors (iPhone, Duo folded/unfolded, iPad) rest as 48pt capsule while macOS keeps card")
    func mobileRestUses48ptCapsuleAndOnlyMacKeepsCardAtRest() {
        let mobileAtRest = HCComposerPresentation.keepsCardAtRest(isMac: false)
        let macAtRest = HCComposerPresentation.keepsCardAtRest(isMac: true)
        #expect(mobileAtRest == false)
        #expect(macAtRest == true)

        // Regular-width mobile (iPad / unfolded iPhone Duo) rests as `.capsule`, not `.card`.
        #expect(
            HCComposerPresentation.resolve(
                isDesktop: mobileAtRest,
                focused: false,
                hasDraft: false,
                hasAttachments: false,
                hasQueuedItems: false,
                holdingCardAfterSend: false
            ) == .capsule
        )
        // Post-send hold and focus restoration apply to all mobile form factors including iPad / Duo unfolded.
        #expect(
            HCComposerPostSendHoldPolicy.shouldHoldCardOnSend(
                isDesktop: mobileAtRest,
                isKeyboardActive: true,
                isComposerFocused: true
            ) == true
        )
        #expect(
            HCComposerPostSendHoldPolicy.shouldRestoreFocusAfterSend(
                isDesktop: mobileAtRest,
                isKeyboardActive: true,
                wasComposerFocused: true
            ) == true
        )
        // macOS stays `.card` at rest and does not arm mobile post-send card hold.
        #expect(
            HCComposerPresentation.resolve(
                isDesktop: macAtRest,
                focused: false,
                hasDraft: false,
                hasAttachments: false,
                hasQueuedItems: false,
                holdingCardAfterSend: false
            ) == .card
        )
        #expect(
            HCComposerPostSendHoldPolicy.shouldHoldCardOnSend(
                isDesktop: macAtRest,
                isKeyboardActive: true,
                isComposerFocused: true
            ) == false
        )

        // Exact 48pt pill geometry preserving 44pt minimum touch targets.
        #expect(HCComposerMetrics.capsuleRestingHeight == 48)
        #expect(HCComposerMetrics.capsuleFieldHeight >= HCComposerHitTarget.minimum)
        #expect(HCComposerMetrics.radius * 2 >= HCComposerMetrics.capsuleRestingHeight)
    }

    @Test("Queued follow-ups stay detached above mobile composer across capsule/card transitions so scroll position and editor focus persist")
    func queuedFollowUpsDetachAboveCapsuleAndFuseInsideCard() {
        let mobileKeepsCard = HCComposerPresentation.keepsCardAtRest(isMac: false)
        let macKeepsCard = HCComposerPresentation.keepsCardAtRest(isMac: true)
        let idlePresentation = HCComposerPresentation.resolve(
            isDesktop: mobileKeepsCard,
            focused: false,
            hasDraft: false,
            hasAttachments: false,
            hasQueuedItems: true,
            holdingCardAfterSend: false
        )
        #expect(idlePresentation == .capsule)
        #expect(
            HCComposerQueuedTrayPlacement.resolve(keepsCardAtRest: mobileKeepsCard, hasQueuedItems: true)
                == .detachedAboveComposer
        )
        #expect(HCQueuedFollowUpsPresentationPolicy.collapsedBarHeight == 32)
        #expect(HCComposerMetrics.detachedQueuedTrayRadius == HCQueuedFollowUpsPresentationPolicy.collapsedBarHeight / 2)
        #expect(HCComposerMetrics.queuedTrayCapsuleSpacing == 6)

        // Tapping the composer to type transitions to `.card` while keeping the detached tray's
        // SwiftUI identity stable so an expanded queue never resets scroll position.
        let focusedPresentation = HCComposerPresentation.resolve(
            isDesktop: mobileKeepsCard,
            focused: HCComposerPresentation.isComposerFocusedForPresentation(
                isComposerFieldFocused: true,
                isKeyboardActive: true,
                isEditingQueuedItem: false
            ),
            hasDraft: false,
            hasAttachments: false,
            hasQueuedItems: true,
            holdingCardAfterSend: false
        )
        #expect(focusedPresentation == .card)
        #expect(
            HCComposerQueuedTrayPlacement.resolve(keepsCardAtRest: mobileKeepsCard, hasQueuedItems: true)
                == .detachedAboveComposer
        )

        // Inline queued-item editing does not falsely treat keyboard activity as composer focus.
        let editingQueuedPresentation = HCComposerPresentation.resolve(
            isDesktop: mobileKeepsCard,
            focused: HCComposerPresentation.isComposerFocusedForPresentation(
                isComposerFieldFocused: false,
                isKeyboardActive: true,
                isEditingQueuedItem: true
            ),
            hasDraft: false,
            hasAttachments: false,
            hasQueuedItems: true,
            holdingCardAfterSend: false
        )
        #expect(editingQueuedPresentation == .capsule)

        // macOS keeps the always-card fused placement.
        #expect(
            HCComposerQueuedTrayPlacement.resolve(keepsCardAtRest: macKeepsCard, hasQueuedItems: true)
                == .fusedInsideCard
        )
    }

    @Test("Bottom dock padding aligns with Alma: 0pt over Home Indicator, 8pt over keyboard or edge-to-edge zero safe area")
    func homeIndicatorAndKeyboardDockBottomPaddingMatchesAlma() {
        let iphoneInset = HCComposerMetrics.resolvedBottomSafeAreaInset(dockMaxY: 810, extendedBottomMaxY: 844)
        let duoInset = HCComposerMetrics.resolvedBottomSafeAreaInset(dockMaxY: 657, extendedBottomMaxY: 678)
        let seInset = HCComposerMetrics.resolvedBottomSafeAreaInset(dockMaxY: 667, extendedBottomMaxY: 667)
        #expect(iphoneInset == 34)
        #expect(duoInset == 21)
        #expect(seInset == 0)

        #expect(
            HCComposerMetrics.dockBottomPadding(
                isMac: false,
                isSoftwareKeyboardVisible: false,
                bottomSafeAreaInset: iphoneInset
            ) == 0
        )
        #expect(
            HCComposerMetrics.dockBottomPadding(
                isMac: false,
                isSoftwareKeyboardVisible: false,
                bottomSafeAreaInset: duoInset
            ) == 0
        )
        #expect(
            HCComposerMetrics.dockBottomPadding(
                isMac: false,
                isSoftwareKeyboardVisible: true,
                bottomSafeAreaInset: iphoneInset
            ) == 8
        )
        #expect(
            HCComposerMetrics.dockBottomPadding(
                isMac: false,
                isSoftwareKeyboardVisible: false,
                bottomSafeAreaInset: seInset
            ) == 8
        )
        #expect(
            HCComposerMetrics.dockBottomPadding(
                isMac: true,
                isSoftwareKeyboardVisible: false,
                bottomSafeAreaInset: 0
            ) == 8
        )
    }
}
