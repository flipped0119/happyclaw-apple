import CoreGraphics
import Foundation
import SwiftUI
import Testing
import HappyClawCore
import HappyClawDesignSystem
@testable import HappyClawFeatures

@Suite("FLP-553 · Folded Duo Bottom Bubble, Inspector Hardening & Posture Transition")
struct FLP553DuoCompactBubbleInspectorAndTransitionTests {
    @Test("Folded Duo outer screen enables bottom floating bubble without duplicating top floating capsule")
    @MainActor
    func foldedDuoOuterEnablesBottomFloatingBubbleWithoutTopCapsule() {
        let controller = HCCompactFloatingController()
        let duoOuter = controller.inputs(
            preferenceEnabled: true,
            isCompactWidth: true,
            hasActiveSession: true,
            isSearchBarVisible: false,
            hasVerticalSystemToolbar: true,
            isFocused: false
        )
        #expect(!duoOuter.isTopChromeEligible)
        #expect(!duoOuter.isEligible)
        #expect(duoOuter.isBottomFloatingEligible)
        #expect(controller.isCollapsed(for: duoOuter))

        // Expanding to type on folded Duo keeps the full composer open until empty focus/scroll settles.
        let t0 = Date(timeIntervalSince1970: 12_000)
        controller.expandAndFocus(now: t0)
        #expect(!controller.isCollapsed(for: duoOuter))
        #expect(controller.handleFocusOrDraftSettled(inputs: duoOuter, now: t0.addingTimeInterval(0.5)))
        #expect(controller.isCollapsed(for: duoOuter))

        // Search or disabled preference still expands the full composer on folded Duo.
        let searchingDuo = controller.inputs(
            preferenceEnabled: true,
            isCompactWidth: true,
            hasActiveSession: true,
            isSearchBarVisible: true,
            hasVerticalSystemToolbar: true,
            isFocused: false
        )
        #expect(!searchingDuo.isBottomFloatingEligible)
        #expect(!controller.isCollapsed(for: searchingDuo))

        let prefOffDuo = controller.inputs(
            preferenceEnabled: false,
            isCompactWidth: true,
            hasActiveSession: true,
            isSearchBarVisible: false,
            hasVerticalSystemToolbar: true,
            isFocused: false
        )
        #expect(!prefOffDuo.isBottomFloatingEligible)
        #expect(!controller.isCollapsed(for: prefOffDuo))

        // Trailing vertical toolbar receives extra breathing room so orbs never crowd the system rail.
        #expect(HCDuoOuterLayoutPolicy.compactBottomClusterTrailingPadding(verticalToolbarEdge: .trailing) == 16)
        #expect(HCDuoOuterLayoutPolicy.compactBottomClusterTrailingPadding(verticalToolbarEdge: .leading) == 14)
        #expect(HCDuoOuterLayoutPolicy.compactBottomClusterTrailingPadding(verticalToolbarEdge: nil) == 14)
    }

    @Test("Standalone inspector toolbar button hides on Duo vertical toolbar and compact widths while remaining on wide regular windows")
    func standaloneInspectorToolbarHiddenOnDuoVerticalBarAndCompactWidth() {
        // Folded Duo outer (compact + vertical toolbar) & standard iPhone (compact): hidden.
        #expect(!HCDuoAdaptiveLayoutPolicy.showsStandaloneInspectorToolbarButton(
            hasActiveSession: true,
            isRegularWidth: false,
            hasVerticalSystemToolbar: true
        ))
        #expect(!HCDuoAdaptiveLayoutPolicy.showsStandaloneInspectorToolbarButton(
            hasActiveSession: true,
            isRegularWidth: false,
            hasVerticalSystemToolbar: false
        ))
        // Unfolded Duo landscape (regular + vertical toolbar): hidden to prevent right-thumb mistaps.
        #expect(!HCDuoAdaptiveLayoutPolicy.showsStandaloneInspectorToolbarButton(
            hasActiveSession: true,
            isRegularWidth: true,
            hasVerticalSystemToolbar: true
        ))
        // Wide iPad / macOS / unfolded portrait without vertical rail: shown only when a session is active.
        #expect(HCDuoAdaptiveLayoutPolicy.showsStandaloneInspectorToolbarButton(
            hasActiveSession: true,
            isRegularWidth: true,
            hasVerticalSystemToolbar: false
        ))
        #expect(!HCDuoAdaptiveLayoutPolicy.showsStandaloneInspectorToolbarButton(
            hasActiveSession: false,
            isRegularWidth: true,
            hasVerticalSystemToolbar: false
        ))
    }

    @Test("Regular shell uses explicit sheet for all < 1100pt windows and Book Posture, reserving trailing .inspector for >= 1100pt")
    func regularInspectorUsesSheetBelow1100ptAndBookPostureOnlyTrailingOnWide() {
        let duoPortrait = ShellLayoutMetrics.resolve(
            size: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isiPadOnMac: false,
            previous: nil
        )
        let duoLandscape = ShellLayoutMetrics.resolve(
            size: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isiPadOnMac: false,
            previous: nil
        )
        let narrowPad = ShellLayoutMetrics.resolve(
            size: CGSize(width: 834, height: 1194),
            isRegularWidth: true,
            isiPadOnMac: false,
            previous: nil
        )
        let widePad = ShellLayoutMetrics.resolve(
            size: CGSize(width: 1194, height: 834),
            isRegularWidth: true,
            isiPadOnMac: false,
            previous: nil
        )

        #expect(duoPortrait.protectsInspectorSpace)
        #expect(duoLandscape.protectsInspectorSpace)
        #expect(narrowPad.protectsInspectorSpace)
        #expect(!widePad.protectsInspectorSpace)

        // All < 1100pt windows use `.sheetOverlay` even when flat (never mounting SwiftUI `.inspector`).
        #expect(HCDuoAdaptiveLayoutPolicy.regularInspectorPresentationMode(
            isBookPosture: false,
            protectsInspectorSpace: duoPortrait.protectsInspectorSpace
        ) == .sheetOverlay)
        #expect(HCDuoAdaptiveLayoutPolicy.regularInspectorPresentationMode(
            isBookPosture: false,
            protectsInspectorSpace: duoLandscape.protectsInspectorSpace
        ) == .sheetOverlay)
        #expect(HCDuoAdaptiveLayoutPolicy.regularInspectorPresentationMode(
            isBookPosture: false,
            protectsInspectorSpace: narrowPad.protectsInspectorSpace
        ) == .sheetOverlay)

        // Wide >= 1100pt flat windows retain trailing `.inspector`, switching to `.sheetOverlay` only in Book Posture.
        #expect(HCDuoAdaptiveLayoutPolicy.regularInspectorPresentationMode(
            isBookPosture: false,
            protectsInspectorSpace: widePad.protectsInspectorSpace
        ) == .trailingColumn)
        #expect(HCDuoAdaptiveLayoutPolicy.regularInspectorPresentationMode(
            isBookPosture: true,
            protectsInspectorSpace: widePad.protectsInspectorSpace
        ) == .sheetOverlay)

        // Sheet visibility remains strictly gated on the Chat detail section (never leaks over Agents/Automations).
        #expect(HCDuoAdaptiveLayoutPolicy.showsBookInspectorSheet(
            isBookPosture: false,
            protectsInspectorSpace: true,
            activeDetailSection: .chat,
            inspectorPresented: true
        ))
        #expect(!HCDuoAdaptiveLayoutPolicy.showsBookInspectorSheet(
            isBookPosture: false,
            protectsInspectorSpace: true,
            activeDetailSection: .agents,
            inspectorPresented: true
        ))
        #expect(!HCDuoAdaptiveLayoutPolicy.showsBookInspectorSheet(
            isBookPosture: false,
            protectsInspectorSpace: false,
            activeDetailSection: .chat,
            inspectorPresented: true
        ))
    }

    @Test("Cross-shell posture transition plan preserves active chat on warm fold, resets inspector, ignores cold launch, and honors Reduce Motion")
    func shellPostureTransitionPlanPreservesActiveChatResetsInspectorAndHonorsReduceMotion() {
        // Cold launch initial geometry measurement never triggers a transition snapshot or hijacks list root.
        #expect(HCShellPostureTransitionPolicy.transitionPlan(
            hasMeasuredPreviousShell: false,
            wasRegular: false,
            nowRegular: true,
            reduceMotion: false,
            activeTab: .chat,
            settingsSheetPresented: false,
            chatInboxPresented: false,
            hasActiveSession: true,
            inspectorPresented: false
        ) == nil)

        // Same-polarity updates produce no transition plan.
        #expect(HCShellPostureTransitionPolicy.transitionPlan(
            hasMeasuredPreviousShell: true,
            wasRegular: true,
            nowRegular: true,
            reduceMotion: false,
            activeTab: .chat,
            settingsSheetPresented: false,
            chatInboxPresented: false,
            hasActiveSession: true,
            inspectorPresented: false
        ) == nil)

        // Warm fold from unfolded portrait (669x951) to folded outer (466x678) while viewing a chat:
        // animates snapshot, preserves active conversation, and closes any stale Inspector state.
        let warmFold = HCShellPostureTransitionPolicy.transitionPlan(
            hasMeasuredPreviousShell: true,
            wasRegular: true,
            nowRegular: false,
            reduceMotion: false,
            activeTab: .chat,
            settingsSheetPresented: false,
            chatInboxPresented: false,
            hasActiveSession: true,
            inspectorPresented: true
        )
        #expect(warmFold == .init(
            direction: .regularToCompact,
            animatesSnapshot: true,
            preservesActiveChat: true,
            resetsInspector: true
        ))
        #expect(HCShellPostureTransitionPolicy.overlayEndScale(for: .regularToCompact) < 1.0)

        // Reduce Motion suppresses snapshot animation while retaining continuity and inspector reset.
        let reducedMotionFold = HCShellPostureTransitionPolicy.transitionPlan(
            hasMeasuredPreviousShell: true,
            wasRegular: true,
            nowRegular: false,
            reduceMotion: true,
            activeTab: .chat,
            settingsSheetPresented: false,
            chatInboxPresented: false,
            hasActiveSession: true,
            inspectorPresented: true
        )
        #expect(reducedMotionFold == .init(
            direction: .regularToCompact,
            animatesSnapshot: false,
            preservesActiveChat: true,
            resetsInspector: true
        ))

        // Unfolding from compact (466x678) to unfolded portrait (669x951): animates expansion and resets inspector.
        let warmUnfold = HCShellPostureTransitionPolicy.transitionPlan(
            hasMeasuredPreviousShell: true,
            wasRegular: false,
            nowRegular: true,
            reduceMotion: false,
            activeTab: .chat,
            settingsSheetPresented: false,
            chatInboxPresented: false,
            hasActiveSession: true,
            inspectorPresented: true
        )
        #expect(warmUnfold == .init(
            direction: .compactToRegular,
            animatesSnapshot: true,
            preservesActiveChat: false,
            resetsInspector: true
        ))
        #expect(HCShellPostureTransitionPolicy.overlayEndScale(for: .compactToRegular) > 1.0)

        // Folding while Settings Sheet or Agents tab is active does not hijack compact route into chat.
        let foldFromSettings = HCShellPostureTransitionPolicy.transitionPlan(
            hasMeasuredPreviousShell: true,
            wasRegular: true,
            nowRegular: false,
            reduceMotion: false,
            activeTab: .chat,
            settingsSheetPresented: true,
            chatInboxPresented: false,
            hasActiveSession: true,
            inspectorPresented: false
        )
        #expect(foldFromSettings?.preservesActiveChat == false)

        let foldFromAgents = HCShellPostureTransitionPolicy.transitionPlan(
            hasMeasuredPreviousShell: true,
            wasRegular: true,
            nowRegular: false,
            reduceMotion: false,
            activeTab: .agents,
            settingsSheetPresented: false,
            chatInboxPresented: false,
            hasActiveSession: true,
            inspectorPresented: false
        )
        #expect(foldFromAgents?.preservesActiveChat == false)
    }

    @Test("Atomic shell layout resolution commits polarity and inspector protection together across size-first and trait-first fold/unfold orders")
    func atomicShellLayoutResolutionCommitsPolarityAndInspectorProtectionAcrossEventOrders() {
        let initialCompact = HCShellLayoutResolution.resolve(
            size: CGSize(width: 466, height: 678),
            isRegularWidthTrait: false,
            isiPadOnMac: false,
            previousMetrics: nil
        )
        #expect(!initialCompact.usesSectionShell)
        #expect(!initialCompact.layoutMetrics.protectsInspectorSpace)

        // Order A (size-first unfold): 669×951 arrives while trait is still compact -> stays compact,
        // then trait flips regular -> immediately resolves BOTH `usesSectionShell == true` AND
        // `protectsInspectorSpace == true` (never mounting trailing `.inspector` on a narrow frame).
        let unfoldSizeFirstStep1 = HCShellLayoutResolution.resolve(
            size: CGSize(width: 669, height: 951),
            isRegularWidthTrait: false,
            isiPadOnMac: false,
            previousMetrics: initialCompact.layoutMetrics
        )
        #expect(!unfoldSizeFirstStep1.usesSectionShell)
        #expect(!unfoldSizeFirstStep1.layoutMetrics.protectsInspectorSpace)

        let unfoldSizeFirstStep2 = HCShellLayoutResolution.resolve(
            size: CGSize(width: 669, height: 951),
            isRegularWidthTrait: true,
            isiPadOnMac: false,
            previousMetrics: unfoldSizeFirstStep1.layoutMetrics
        )
        #expect(unfoldSizeFirstStep2.usesSectionShell)
        #expect(unfoldSizeFirstStep2.layoutMetrics.posture == .tallRegular)
        #expect(unfoldSizeFirstStep2.layoutMetrics.protectsInspectorSpace)
        #expect(HCDuoAdaptiveLayoutPolicy.regularInspectorPresentationMode(
            isBookPosture: false,
            protectsInspectorSpace: unfoldSizeFirstStep2.layoutMetrics.protectsInspectorSpace
        ) == .sheetOverlay)

        // Order B (trait-first unfold): trait flips regular while width is still 466pt (< 600pt) ->
        // stays compact (fail-closed FLP-499), then 669×951 arrives -> commits regular + protectsInspectorSpace.
        let unfoldTraitFirstStep1 = HCShellLayoutResolution.resolve(
            size: CGSize(width: 466, height: 678),
            isRegularWidthTrait: true,
            isiPadOnMac: false,
            previousMetrics: initialCompact.layoutMetrics
        )
        #expect(!unfoldTraitFirstStep1.usesSectionShell)

        let unfoldTraitFirstStep2 = HCShellLayoutResolution.resolve(
            size: CGSize(width: 669, height: 951),
            isRegularWidthTrait: true,
            isiPadOnMac: false,
            previousMetrics: unfoldTraitFirstStep1.layoutMetrics
        )
        #expect(unfoldTraitFirstStep2.usesSectionShell)
        #expect(unfoldTraitFirstStep2.layoutMetrics.posture == .tallRegular)
        #expect(unfoldTraitFirstStep2.layoutMetrics.protectsInspectorSpace)

        // Size-first fold (669×951 -> 466×678 while trait lags regular): immediately switches back to compact.
        let foldSizeFirst = HCShellLayoutResolution.resolve(
            size: CGSize(width: 466, height: 678),
            isRegularWidthTrait: true,
            isiPadOnMac: false,
            previousMetrics: unfoldSizeFirstStep2.layoutMetrics
        )
        #expect(!foldSizeFirst.usesSectionShell)
        #expect(foldSizeFirst.layoutMetrics.posture == .compact)
        #expect(!foldSizeFirst.layoutMetrics.protectsInspectorSpace)

        // Trait-first fold (compact trait arrives while measured width is still 669pt, then shrinks to 466pt):
        // commits compact posture and clears inspector protection immediately at both steps.
        let foldTraitFirstStep1 = HCShellLayoutResolution.resolve(
            size: CGSize(width: 669, height: 951),
            isRegularWidthTrait: false,
            isiPadOnMac: false,
            previousMetrics: unfoldSizeFirstStep2.layoutMetrics
        )
        #expect(!foldTraitFirstStep1.usesSectionShell)
        #expect(foldTraitFirstStep1.layoutMetrics.posture == .compact)
        #expect(!foldTraitFirstStep1.layoutMetrics.protectsInspectorSpace)

        let foldTraitFirstStep2 = HCShellLayoutResolution.resolve(
            size: CGSize(width: 466, height: 678),
            isRegularWidthTrait: false,
            isiPadOnMac: false,
            previousMetrics: foldTraitFirstStep1.layoutMetrics
        )
        #expect(!foldTraitFirstStep2.usesSectionShell)
        #expect(foldTraitFirstStep2.layoutMetrics.posture == .compact)
        #expect(!foldTraitFirstStep2.layoutMetrics.protectsInspectorSpace)
    }
}
