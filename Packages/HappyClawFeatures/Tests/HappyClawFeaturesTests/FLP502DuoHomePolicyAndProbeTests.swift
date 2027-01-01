import CoreGraphics
import Foundation
import SwiftUI
import Testing
import HappyClawCore
@testable import HappyClawFeatures

@Suite("FLP-502 · Duo home overlay drawer, zero-UIKit-split policy & focus/IME protection")
struct FLP502DuoHomePolicyAndProbeTests {
    @Test("Wide ⇄ Book ⇄ Tall state transitions use floating overlay drawer without UISplitViewController and apply crease insets only in Book")
    func wideBookTallTransitionsAndCreaseInsets() {
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: 1.8)
        let flat = HCDuoHingeState(status: .fullyOpen, angleRadians: .pi)

        // 1. Wide flat (951×669) -> `.wide` (floating overlay drawer over 100%-width detail, zero crease insets).
        let wideWantsBook = HCDuoAdaptiveLayoutPolicy.isBookPosture(
            posture: .wideRegular,
            hingeState: flat,
            forcedBookOverride: false
        )
        #expect(!wideWantsBook)
        let wideMode = HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isBookPosture: wideWantsBook
        )
        #expect(wideMode == .wide)
        #expect(wideMode.usesOverlayDrawer)
        #expect(HCDuoHomeLayoutPolicy.splitBehavior(for: wideMode) == .overlay)
        #expect(HCDuoAdaptiveLayoutPolicy.creaseInsets(isBookPosture: wideMode.usesBookArrangement, containerWidth: 951) == .zero)

        // 2. Half-fold wide (951×669) -> `.book` with standard 12pt symmetric crease insets.
        let bookWantsBook = HCDuoAdaptiveLayoutPolicy.isBookPosture(
            posture: .wideRegular,
            hingeState: halfOpen,
            forcedBookOverride: false
        )
        #expect(bookWantsBook)
        let bookMode = HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isBookPosture: bookWantsBook,
            previousMode: wideMode
        )
        #expect(bookMode == .book)
        #expect(HCDuoHomeLayoutPolicy.shouldMigratePanes(from: wideMode, to: bookMode))
        let bookCrease = HCDuoAdaptiveLayoutPolicy.creaseInsets(isBookPosture: true, containerWidth: 951)
        #expect(bookCrease == HCDuoCreaseInsets(primaryTrailing: 12, secondaryLeading: 12))

        // 3. Rotate upright to tall (669×951) -> `.tall` (floating overlay drawer) migrates back and clears crease insets.
        let tallWantsBook = HCDuoAdaptiveLayoutPolicy.isBookPosture(
            posture: .tallRegular,
            hingeState: halfOpen,
            forcedBookOverride: false
        )
        #expect(!tallWantsBook)
        let tallMode = HCDuoHomeLayoutPolicy.resolveMode(
            size: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isBookPosture: tallWantsBook,
            previousMode: bookMode
        )
        #expect(tallMode == .tall)
        #expect(tallMode.usesOverlayDrawer)
        #expect(HCDuoHomeLayoutPolicy.shouldMigratePanes(from: bookMode, to: tallMode))
        #expect(HCDuoHomeLayoutPolicy.splitBehavior(for: tallMode) == .overlay)
        #expect(HCDuoAdaptiveLayoutPolicy.creaseInsets(isBookPosture: false, containerWidth: 669) == .zero)
    }

    @Test("Zero UIKit NavigationSplitView policy forces single-column NavigationStack for PlatformHubView and AgentsFeatureView on iOS/iPadOS/Duo and uses sidebar.leading")
    func zeroUIKitSplitViewAndSidebarLeadingSymbol() {
        #expect(HCDuoHomeLayoutPolicy.sidebarToggleSymbolName == "sidebar.leading")

        for width: CGFloat in [0, 390, 466, 640, 720, 951, 1194, 1366] {
            for regular in [false, true] {
                for embedded in [false, true] {
                    #expect(PlatformHubView.effectiveLayoutMode(
                        isEmbeddedInSheet: embedded,
                        isRegularWidth: regular,
                        containerWidth: width,
                        forbidsSplitView: true
                    ) == .singleStack)
                    #expect(PlatformHubView.resolvedTwoColumnState(
                        isEmbeddedInSheet: embedded,
                        isRegularWidth: regular,
                        measuredWidth: width,
                        forbidsSplitView: true
                    ) == false)
                    #expect(HCShellChromePolicy.agentsUsesSingleStack(
                        isRegularWidth: regular,
                        embeddedInUnifiedSplit: embedded,
                        containerWidth: width,
                        forbidsSplitView: true
                    ))
                }
            }
        }
    }

    @MainActor
    @Test("HCDuoWindowModalProbeBox protects active text input, IME, voice dictation, and modals across wide ⇄ book")
    func modalProbeProtectsTextInputIMEAndVoiceAcrossBookMigration() {
        let probe = HCDuoWindowModalProbeBox()
        var textInputActive = true
        var modalOpen = false
        probe.textInputActiveOverride = { textInputActive }
        probe.modalPresentationOverride = { modalOpen }

        var committed = false
        probe.latestDesiredBookPosture = true
        committed = probe.resolvedNextPosture(currentBookPosture: committed)
        #expect(!committed)

        textInputActive = false
        committed = probe.resolvedNextPosture(currentBookPosture: committed)
        #expect(committed)

        modalOpen = true
        probe.latestDesiredBookPosture = false
        committed = probe.resolvedNextPosture(currentBookPosture: committed)
        #expect(committed)

        modalOpen = false
        committed = probe.resolvedNextPosture(currentBookPosture: committed)
        #expect(!committed)
    }
}
