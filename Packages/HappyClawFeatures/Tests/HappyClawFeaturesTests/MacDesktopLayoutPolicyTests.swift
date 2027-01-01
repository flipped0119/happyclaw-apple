import Testing
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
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
            HCEscapeStopPolicy.ModalState(workItemDetail: true),
            HCEscapeStopPolicy.ModalState(settingsSheet: true),
            HCEscapeStopPolicy.ModalState(backgroundTasksSheet: true),
            HCEscapeStopPolicy.ModalState(presentedWebPage: true),
            HCEscapeStopPolicy.ModalState(composerModal: true),
            HCEscapeStopPolicy.ModalState(rowActionModal: true),
            HCEscapeStopPolicy.ModalState(sidebarModal: true),
            HCEscapeStopPolicy.ModalState(inChatSearch: true),
            HCEscapeStopPolicy.ModalState(systemPresentedModal: true),
        ] {
            #expect(!HCEscapeStopPolicy.shouldStop(isRunning: true, isStopping: false, modal: modal))
        }

        // Esc closes in-chat search instead of stopping the running agent.
        #expect(
            HCEscapeStopPolicy.resolveEscapeAction(
                isRunning: true,
                isStopping: false,
                modal: .init(inChatSearch: true)
            ) == .dismissInChatSearch
        )
        // A system sheet / composer modal presented over in-chat search owns Esc itself.
        #expect(
            HCEscapeStopPolicy.resolveEscapeAction(
                isRunning: true,
                isStopping: false,
                modal: .init(composerModal: true, inChatSearch: true)
            ) == .none
        )
        #expect(
            HCEscapeStopPolicy.resolveEscapeAction(
                isRunning: true,
                isStopping: false,
                modal: .init(systemPresentedModal: true)
            ) == .none
        )
        #expect(
            HCEscapeStopPolicy.resolveEscapeAction(
                isRunning: true,
                isStopping: false,
                modal: none
            ) == .stopRun
        )
    }

    @Test func windowCommandsFindFocusAndHardwareKeyboardReturnPolicy() {
        let clear = HCEscapeStopPolicy.ModalState()
        // ⌘F prefers in-chat search only when the active shell shares in-chat search state,
        // Chat has an active session, and no non-search modal is open.
        #expect(
            HCWindowCommandPolicy.resolveFindAction(
                selectedTab: .chat,
                hasActiveSession: true,
                supportsInChatSearchCommand: true,
                modal: clear
            ) == .inChatSearch
        )
        #expect(
            HCWindowCommandPolicy.resolveFindAction(
                selectedTab: .chat,
                hasActiveSession: true,
                supportsInChatSearchCommand: false,
                modal: clear
            ) == .globalSearch
        )
        #expect(
            HCWindowCommandPolicy.resolveFindAction(
                selectedTab: .chat,
                hasActiveSession: false,
                supportsInChatSearchCommand: true,
                modal: clear
            ) == .globalSearch
        )
        #expect(
            HCWindowCommandPolicy.resolveFindAction(
                selectedTab: .agents,
                hasActiveSession: true,
                supportsInChatSearchCommand: true,
                modal: clear
            ) == .globalSearch
        )
        #expect(
            HCWindowCommandPolicy.resolveFindAction(
                selectedTab: .chat,
                hasActiveSession: true,
                supportsInChatSearchCommand: true,
                modal: .init(settingsSheet: true)
            ) == .globalSearch
        )

        // Software keyboard visibility detects docked AND iPad floating keyboards (including when a
        // floating keyboard straddles or sits outside a Stage Manager app window) while ignoring the
        // short hardware-keyboard shortcut bar (< 120pt) and off-screen dismissed frames.
        let ipadScreen = CGRect(x: 0, y: 0, width: 1194, height: 834)
        let dockedKeyboard = CGRect(x: 0, y: 514, width: 1194, height: 320)
        let floatingKeyboard = CGRect(x: 640, y: 360, width: 320, height: 256)
        let stageManagerEdgeFloatingKeyboard = CGRect(x: 840, y: 420, width: 320, height: 256) // overlaps a 940pt window by only 100pt
        let shortcutBar = CGRect(x: 0, y: 779, width: 1194, height: 55)
        let dismissedKeyboard = CGRect(x: 0, y: 834, width: 1194, height: 320)
        #expect(HCWindowCommandPolicy.isAnySoftwareKeyboardVisible(endFrame: dockedKeyboard, screenBounds: ipadScreen))
        #expect(HCWindowCommandPolicy.isAnySoftwareKeyboardVisible(endFrame: floatingKeyboard, screenBounds: ipadScreen))
        #expect(HCWindowCommandPolicy.isAnySoftwareKeyboardVisible(endFrame: stageManagerEdgeFloatingKeyboard, screenBounds: ipadScreen))
        #expect(!HCWindowCommandPolicy.isAnySoftwareKeyboardVisible(endFrame: shortcutBar, screenBounds: ipadScreen))
        #expect(!HCWindowCommandPolicy.isAnySoftwareKeyboardVisible(endFrame: dismissedKeyboard, screenBounds: ipadScreen))

        // ⌘L focuses composer unless a non-search modal is presented.
        #expect(HCWindowCommandPolicy.canFocusComposer(modal: clear))
        #expect(HCWindowCommandPolicy.canFocusComposer(modal: .init(inChatSearch: true)))
        #expect(!HCWindowCommandPolicy.canFocusComposer(modal: .init(composerModal: true)))

        // ⌘[ / ⌘] keeps composer focus on Mac and iPad hardware keyboards.
        #expect(HCWindowCommandPolicy.shouldRestoreComposerFocusAfterSessionCycle(isMac: true, hardwareKeyboardAttached: false, modal: clear))
        #expect(HCWindowCommandPolicy.shouldRestoreComposerFocusAfterSessionCycle(isMac: false, hardwareKeyboardAttached: true, modal: clear))
        #expect(!HCWindowCommandPolicy.shouldRestoreComposerFocusAfterSessionCycle(isMac: false, hardwareKeyboardAttached: false, modal: clear))
        #expect(!HCWindowCommandPolicy.shouldRestoreComposerFocusAfterSessionCycle(isMac: false, hardwareKeyboardAttached: true, modal: .init(backgroundTasksSheet: true)))

        // UIKit Return sends only when a hardware keyboard is attached, software keyboard is NOT visible,
        // no paste operation is in flight, AND the user enabled returnKeySendsMessage.
        #expect(HCWindowCommandPolicy.shouldReturnKeySendOnUIKit(hardwareKeyboardAttached: true, isSoftwareKeyboardVisible: false, isHandlingPaste: false, returnKeySendsMessage: true))
        #expect(!HCWindowCommandPolicy.shouldReturnKeySendOnUIKit(hardwareKeyboardAttached: true, isSoftwareKeyboardVisible: true, isHandlingPaste: false, returnKeySendsMessage: true))
        #expect(!HCWindowCommandPolicy.shouldReturnKeySendOnUIKit(hardwareKeyboardAttached: true, isSoftwareKeyboardVisible: false, isHandlingPaste: true, returnKeySendsMessage: true))
        #expect(!HCWindowCommandPolicy.shouldReturnKeySendOnUIKit(hardwareKeyboardAttached: true, isSoftwareKeyboardVisible: false, isHandlingPaste: false, returnKeySendsMessage: false))
        #expect(!HCWindowCommandPolicy.shouldReturnKeySendOnUIKit(hardwareKeyboardAttached: false, isSoftwareKeyboardVisible: false, isHandlingPaste: false, returnKeySendsMessage: true))
        #expect(!HCWindowCommandPolicy.shouldReturnKeySendOnUIKit(hardwareKeyboardAttached: false, isSoftwareKeyboardVisible: true, isHandlingPaste: false, returnKeySendsMessage: false))

        // Compact shells must mount their local sidebar modals host even when hcSidebarTransientState is shared.
        #expect(HCSidebarModalsHostPolicy.shouldMountLocalModalsHost(modalsHoistedByShell: false))
        #expect(!HCSidebarModalsHostPolicy.shouldMountLocalModalsHost(modalsHoistedByShell: true))

        // Hardware keyboard detection covers Mac Catalyst, iOS Apps on Mac, and GCKeyboard.
        #expect(HCComposerFocusPolicy.isHardwareKeyboardAttached(isMacCatalyst: true, isiOSAppOnMac: false, hasCoalescedGameControllerKeyboard: false))
        #expect(HCComposerFocusPolicy.isHardwareKeyboardAttached(isMacCatalyst: false, isiOSAppOnMac: true, hasCoalescedGameControllerKeyboard: false))
        #expect(HCComposerFocusPolicy.isHardwareKeyboardAttached(isMacCatalyst: false, isiOSAppOnMac: false, hasCoalescedGameControllerKeyboard: true))
        #expect(!HCComposerFocusPolicy.isHardwareKeyboardAttached(isMacCatalyst: false, isiOSAppOnMac: false, hasCoalescedGameControllerKeyboard: false))

        // Composer swipe-down keyboard dismiss yields while scrolling a multi-line draft back toward the top.
        #expect(HCComposerSwipeDismissGate.canDismissKeyboard(isTextScrollable: false, contentOffsetY: 40, topAdjustedInset: 0, isTextViewDecelerating: false))
        #expect(HCComposerSwipeDismissGate.canDismissKeyboard(isTextScrollable: true, contentOffsetY: 0, topAdjustedInset: 0, isTextViewDecelerating: false))
        #expect(!HCComposerSwipeDismissGate.canDismissKeyboard(isTextScrollable: true, contentOffsetY: 24, topAdjustedInset: 0, isTextViewDecelerating: false))
        #expect(!HCComposerSwipeDismissGate.canDismissKeyboard(isTextScrollable: true, contentOffsetY: 0, topAdjustedInset: 0, isTextViewDecelerating: true))

        // Cancelled swipe drags must not leak stale startedAtTop state into subsequent gestures.
        var tracker = HCComposerSwipeDismissTracker()
        tracker.recordChange(gestureWasActive: false, isAtTop: false) // drag 1 starts scrolled down, then cancels
        tracker.recordChange(gestureWasActive: false, isAtTop: true)  // drag 2 starts fresh at top
        let dismissedAfterCancel = tracker.consumeOnEnd(isAtTop: true)
        #expect(dismissedAfterCancel)

        tracker.recordChange(gestureWasActive: false, isAtTop: true)  // drag 3 starts at top, then cancels
        tracker.recordChange(gestureWasActive: false, isAtTop: false) // drag 4 starts scrolled down
        tracker.recordChange(gestureWasActive: true, isAtTop: true)   // reaches top mid-drag
        let dismissedFromScrolledStart = tracker.consumeOnEnd(isAtTop: true)
        #expect(!dismissedFromScrolledStart)

        // Focused composer Esc command yields to any non-search modal and stays active for in-chat search / streaming.
        #expect(HCWindowCommandPolicy.isComposerEscapeCommandActive(
            showsAutocompleteOverlay: false, hasReplyQuote: false, isRunning: false, isStopping: false,
            modal: .init(inChatSearch: true)
        ))
        #expect(HCWindowCommandPolicy.isComposerEscapeCommandActive(
            showsAutocompleteOverlay: false, hasReplyQuote: false, isRunning: true, isStopping: false,
            modal: clear
        ))
        #expect(!HCWindowCommandPolicy.isComposerEscapeCommandActive(
            showsAutocompleteOverlay: true, hasReplyQuote: true, isRunning: true, isStopping: false,
            modal: .init(composerModal: true, inChatSearch: true)
        ))
        #expect(!HCWindowCommandPolicy.isComposerEscapeCommandActive(
            showsAutocompleteOverlay: false, hasReplyQuote: false, isRunning: false, isStopping: false,
            modal: clear
        ))
    }

    @MainActor
    @Test func rebindClearsLiftedSidebarTransientStateAndModalFlags() throws {
        let suiteName = "hc.test.rebind.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: cacheRoot)
        }
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheRoot,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession(isMainWindow: true)
        let workspace = WorkspaceGroup(jid: "web:old", name: "Old Workspace", folder: "old")
        scene.sidebarTransientState.workspacePendingRename = workspace
        scene.sidebarTransientState.workspaceRenameDraft = "Draft Rename"
        scene.sidebarTransientState.workspaceForFiles = workspace
        scene.hostsSharedInChatSearch = true
        scene.sidebarTransientState.inChatSearchVisible = true
        scene.sidebarTransientState.inChatSearchQuery = "secret query"
        scene.sidebarTransientState.inChatSearchMatchIndex = 3
        scene.sidebarTransientState.inChatSearchFocusTrigger = 2
        scene.sidebarTransientState.queuedFollowUpEditingId = "msg-1"
        scene.sidebarTransientState.queuedFollowUpEditingDraft = "old follow-up"
        scene.composerModalPresented = true
        scene.sidebarModalPresented = true
        scene.rowActionModalPresented = true
        scene.pendingComposerFocusRequest = true
        scene.presentedWebPage = URL(string: "https://example.com").map { HCWebPage(url: $0) }

        // Window-scoped focus requests stay isolated to the issuing scene.
        let siblingScene = env.makeSceneSession(isMainWindow: false)
        #expect(!siblingScene.pendingComposerFocusRequest)
        #expect(siblingScene.sidebarTransientState.inChatSearchFocusTrigger == 0)

        #expect(scene.sidebarTransientState.hasActiveModal)
        #expect(scene.escapeModalState.inChatSearch)
        #expect(scene.escapeModalState.anyPresented)

        // When leaving the regular shell (hostsSharedInChatSearch = false), stale regular-shell search must not leak into escapeModalState.
        scene.hostsSharedInChatSearch = false
        #expect(!scene.escapeModalState.inChatSearch)
        scene.hostsSharedInChatSearch = true

        scene.rebind(to: nil)

        #expect(scene.sidebarTransientState.workspacePendingRename == nil)
        #expect(scene.sidebarTransientState.workspaceRenameDraft.isEmpty)
        #expect(scene.sidebarTransientState.workspaceForFiles == nil)
        #expect(!scene.sidebarTransientState.inChatSearchVisible)
        #expect(scene.sidebarTransientState.inChatSearchQuery.isEmpty)
        #expect(scene.sidebarTransientState.inChatSearchMatchIndex == 0)
        #expect(scene.sidebarTransientState.inChatSearchFocusTrigger == 0)
        #expect(scene.sidebarTransientState.queuedFollowUpEditingId == nil)
        #expect(scene.sidebarTransientState.queuedFollowUpEditingDraft.isEmpty)
        #expect(!scene.sidebarTransientState.hasActiveModal)
        #expect(!scene.composerModalPresented)
        #expect(!scene.sidebarModalPresented)
        #expect(!scene.rowActionModalPresented)
        #expect(!scene.pendingComposerFocusRequest)
        #expect(scene.presentedWebPage == nil)
    }

    @Test func compactDesktopRowsHideInlineTag() {
        #expect(!HCSessionRowTagPolicy.showsInlineWorkspaceTag(isCompactDesktop: true))
        #expect(HCSessionRowTagPolicy.showsInlineWorkspaceTag(isCompactDesktop: false))
    }
}
