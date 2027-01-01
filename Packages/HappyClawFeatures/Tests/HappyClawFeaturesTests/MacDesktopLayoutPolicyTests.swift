import Testing
import HappyClawChatUI
import HappyClawDesignSystem
import CoreGraphics
@testable import HappyClawFeatures

@Suite("macOS desktop layout policies (#189)")
struct MacDesktopLayoutPolicyTests {
    @Test func sidebarWidthClampsToRange() {
        #expect(HCMacSidebarWidthPolicy.clamp(100) == 240)
        #expect(HCMacSidebarWidthPolicy.clamp(999) == 420)
        #expect(HCMacSidebarWidthPolicy.clamp(333) == 333)
        #expect(HCMacSidebarWidthPolicy.clamp(0) == HCMacSidebarWidthPolicy.defaultWidth)
        #expect(HCMacSidebarWidthPolicy.clamp(.nan) == HCMacSidebarWidthPolicy.defaultWidth)
        #expect(HCMacSidebarWidthPolicy.clamp(.infinity) == HCMacSidebarWidthPolicy.defaultWidth)
    }

    @Test func sidebarWidthPersistsOnlyRealChanges() {
        #expect(HCMacSidebarWidthPolicy.shouldPersist(measured: 360, stored: 300))
        #expect(!HCMacSidebarWidthPolicy.shouldPersist(measured: 300.4, stored: 300))
        #expect(!HCMacSidebarWidthPolicy.shouldPersist(measured: 0, stored: 300))
        #expect(!HCMacSidebarWidthPolicy.shouldPersist(measured: .nan, stored: 300))
        #expect(!HCMacSidebarWidthPolicy.shouldPersist(measured: 500, stored: 420))
    }

    @Test func readingColumnUsesUnified760WidthAcrossRegularPlatforms() {
        #expect(HCReadingColumnPolicy.contentMaxWidth(isMac: true) == 760)
        #expect(HCReadingColumnPolicy.composerMaxWidth(isMac: true) == 760)
        #expect(HCReadingColumnPolicy.contentMaxWidth(isMac: false) == 760)
        #expect(HCReadingColumnPolicy.composerMaxWidth(isMac: false) == 760)
        #expect(HCReadingColumnPolicy.regularHorizontalPadding == 24)
    }

    @Test func chatToolbarMinimizationDisablesScrollCollapseInRegularAndFloatingModes() {
        #expect(ChatFeatureView.toolbarMinimizationPolicy(isRegularWidth: true, isCompactFloatingEligible: false) == .never)
        #expect(ChatFeatureView.toolbarMinimizationPolicy(isRegularWidth: true, isCompactFloatingEligible: true) == .never)
        #expect(ChatFeatureView.toolbarMinimizationPolicy(isRegularWidth: false, isCompactFloatingEligible: true) == .never)
        #expect(ChatFeatureView.toolbarMinimizationPolicy(isRegularWidth: false, isCompactFloatingEligible: false) == .onScrollDown)
    }

    @Test func chatTitleCapsuleBoundsAndVoiceOverLabel() {
        // Regular width (iPad / unfolded Duo) and compact width with vertical system toolbar
        // (folded Duo outer screen, where top bar has no leading/trailing controls) both expand to 320pt.
        #expect(ChatTitleCapsuleLayout.maxWidth(isRegularWidth: true, hasVerticalSystemToolbar: false) == 320)
        #expect(ChatTitleCapsuleLayout.maxWidth(isRegularWidth: true, hasVerticalSystemToolbar: true) == 320)
        #expect(ChatTitleCapsuleLayout.maxWidth(isRegularWidth: false, hasVerticalSystemToolbar: true) == 320)
        // Standard compact iPhone reserves room for leading back + trailing toolbar actions.
        #expect(ChatTitleCapsuleLayout.maxWidth(isRegularWidth: false, hasVerticalSystemToolbar: false) == 220)
        let label = ChatTitleCapsuleLayout.accessibilityLabel(sessionName: "架构评审", workspaceName: "主工作区")
        #expect(label.contains("架构评审"))
        #expect(label.contains("主工作区"))
        let fallback = ChatTitleCapsuleLayout.accessibilityLabel(sessionName: nil, workspaceName: nil)
        #expect(fallback.contains("新对话"))
    }

    @Test func chatTitleCapsuleCappedWidthHugsShortTitlesAndCapsLongTitles() {
        // Short title inside a wide 380pt Duo outer-screen toolbar stays tightly fitted (never stretched to 320pt).
        #expect(ChatTitleCapsuleLayout.cappedProposedWidth(proposedWidth: 380, maxWidth: 320) == 320)
        #expect(ChatTitleCapsuleLayout.resolvedWidth(fittedWidth: 96, proposedWidth: 380, maxWidth: 320) == 96)

        // Long title inside a wide 380pt toolbar caps cleanly at 320pt.
        #expect(ChatTitleCapsuleLayout.resolvedWidth(fittedWidth: 420, proposedWidth: 380, maxWidth: 320) == 320)

        // Unspecified (nil) or infinite proposal still caps at maxWidth while hugging short labels.
        #expect(ChatTitleCapsuleLayout.cappedProposedWidth(proposedWidth: nil, maxWidth: 320) == 320)
        #expect(ChatTitleCapsuleLayout.cappedProposedWidth(proposedWidth: .infinity, maxWidth: 320) == 320)
        #expect(ChatTitleCapsuleLayout.resolvedWidth(fittedWidth: 88, proposedWidth: nil, maxWidth: 320) == 88)
        #expect(ChatTitleCapsuleLayout.resolvedWidth(fittedWidth: 360, proposedWidth: nil, maxWidth: 320) == 320)

        // Narrow toolbar proposal (< maxWidth) clamps below maxWidth so the capsule never overflows.
        #expect(ChatTitleCapsuleLayout.cappedProposedWidth(proposedWidth: 190, maxWidth: 320) == 190)
        #expect(ChatTitleCapsuleLayout.resolvedWidth(fittedWidth: 240, proposedWidth: 190, maxWidth: 320) == 190)

        // Degenerate non-finite or negative inputs clamp safely to zero.
        #expect(ChatTitleCapsuleLayout.cappedProposedWidth(proposedWidth: .nan, maxWidth: 320) == 320)
        #expect(ChatTitleCapsuleLayout.cappedProposedWidth(proposedWidth: -20, maxWidth: 320) == 0)
        #expect(ChatTitleCapsuleLayout.resolvedWidth(fittedWidth: .nan, proposedWidth: 300, maxWidth: 320) == 0)
        #expect(ChatTitleCapsuleLayout.resolvedWidth(fittedWidth: 120, proposedWidth: 300, maxWidth: .nan) == 0)
    }

    @Test func composerCentersOnlyForEmptyIdleMacSession() {
        #expect(HCReadingColumnPolicy.centersComposer(isMac: true, hasMessages: false, isLoading: false, isStreaming: false))
        #expect(!HCReadingColumnPolicy.centersComposer(isMac: false, hasMessages: false, isLoading: false, isStreaming: false))
        #expect(!HCReadingColumnPolicy.centersComposer(isMac: true, hasMessages: true, isLoading: false, isStreaming: false))
        #expect(!HCReadingColumnPolicy.centersComposer(isMac: true, hasMessages: false, isLoading: true, isStreaming: false))
        #expect(!HCReadingColumnPolicy.centersComposer(isMac: true, hasMessages: false, isLoading: false, isStreaming: true))
    }

    @Test func centeredLiftIsNonNegative() {
        #expect(HCReadingColumnPolicy.centeredComposerLift(containerHeight: 800, composerHeight: 120) == 300)
        #expect(HCReadingColumnPolicy.centeredComposerLift(containerHeight: 100, composerHeight: 120) == 0)
        #expect(HCReadingColumnPolicy.centeredComposerLift(containerHeight: .nan, composerHeight: 120) == 0)
        #expect(HCReadingColumnPolicy.centeredComposerLift(containerHeight: 150, composerHeight: 120) == 0)
    }

    @Test func escapeStopsOnlyWithoutModal() {
        let none = HCEscapeStopPolicy.ModalState()
        #expect(HCEscapeStopPolicy.shouldStop(isRunning: true, isStopping: false, modal: none))
        #expect(!HCEscapeStopPolicy.shouldStop(isRunning: false, isStopping: false, modal: none))
        #expect(!HCEscapeStopPolicy.shouldStop(isRunning: true, isStopping: true, modal: none))
        for modal in [
            HCEscapeStopPolicy.ModalState(commandPalette: true),
            HCEscapeStopPolicy.ModalState(quickSwitcher: true),
            HCEscapeStopPolicy.ModalState(createWorkspace: true),
            HCEscapeStopPolicy.ModalState(newSession: true),
            HCEscapeStopPolicy.ModalState(workspaceFiles: true),
            HCEscapeStopPolicy.ModalState(imBinding: true),
            HCEscapeStopPolicy.ModalState(contextReset: true),
            HCEscapeStopPolicy.ModalState(inbox: true),
        ] {
            #expect(!HCEscapeStopPolicy.shouldStop(isRunning: true, isStopping: false, modal: modal))
        }
    }

    @Test func compactDesktopRowsHideInlineTag() {
        #expect(!HCSessionRowTagPolicy.showsInlineWorkspaceTag(isCompactDesktop: true))
        #expect(HCSessionRowTagPolicy.showsInlineWorkspaceTag(isCompactDesktop: false))
    }
}
