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
        #expect(ChatTitleCapsuleLayout.maxWidth(isRegularWidth: true, hasVerticalSystemToolbar: false) == 280)
        #expect(ChatTitleCapsuleLayout.maxWidth(isRegularWidth: false, hasVerticalSystemToolbar: true) < ChatTitleCapsuleLayout.maxWidth(isRegularWidth: false, hasVerticalSystemToolbar: false))
        let label = ChatTitleCapsuleLayout.accessibilityLabel(sessionName: "架构评审", workspaceName: "主工作区")
        #expect(label.contains("架构评审"))
        #expect(label.contains("主工作区"))
        let fallback = ChatTitleCapsuleLayout.accessibilityLabel(sessionName: nil, workspaceName: nil)
        #expect(fallback.contains("新对话"))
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
