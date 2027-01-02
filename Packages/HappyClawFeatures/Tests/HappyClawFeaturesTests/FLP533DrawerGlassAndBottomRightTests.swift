import CoreGraphics
import Foundation
import SwiftUI
import Testing
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
@testable import HappyClawFeatures

private final class FLP533StubCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("FLP-533 · Floating Drawer Liquid Glass, Monochrome Badges, Bottom-Right Dock & Duo Landscape Centering")
struct FLP533DrawerGlassAndBottomRightTests {
    @Test("BackgroundWorkDockView aligns trailing at bottom-right and pairs with jump-to-bottom button")
    @MainActor
    func backgroundWorkDockTrailingAlignmentAndJumpPairing() {
        #expect(BackgroundWorkDockView.dockHorizontalAlignment == .trailing)
        #expect(HCChatBottomAccessoryLayoutPolicy.backgroundDockAlignment == .trailing)
        #expect(HCChatBottomAccessoryLayoutPolicy.usesLeadingSpacer == true)
        #expect(HCChatBottomAccessoryLayoutPolicy.placesJumpButtonTrailingOfBackgroundDock == true)
    }

    @Test("Duo unfolded landscape centers reading column and composer symmetrically without double-applying compact bar compensation")
    func duoUnfoldedLandscapeCenteringAndCompactGuard() {
        // Regular unfolded Duo does not stack compact vertical-bar compensation on top of safe areas.
        #expect(
            HCDuoOuterLayoutPolicy.composerVerticalBarCompensation(
                isCompactWidth: false,
                verticalToolbarEdge: .trailing
            ) == EdgeInsets()
        )
        #expect(
            HCDuoOuterLayoutPolicy.composerVerticalBarCompensation(
                isCompactWidth: false,
                verticalToolbarEdge: .leading
            ) == EdgeInsets()
        )

        // Folded compact Duo outer screen retains bezel breathing room opposite the vertical system bar.
        #expect(
            HCDuoOuterLayoutPolicy.composerVerticalBarCompensation(
                isCompactWidth: true,
                verticalToolbarEdge: .trailing
            ) == EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 0)
        )

        // Duo unfolded landscape (951x669): trailing vertical toolbar reserves ~84pt safe area (safeWidth = 867).
        let trailingBarInsets = HCDuoOuterLayoutPolicy.regularColumnHorizontalPadding(
            safeWidth: 867,
            leadingSafeArea: 0,
            trailingSafeArea: 84,
            isRegularWidth: true,
            verticalToolbarEdge: .trailing,
            columnMaxWidth: 760,
            basePadding: 24
        )
        #expect(trailingBarInsets.trailing == 16)
        #expect(trailingBarInsets.leading == 91)
        let columnMinX = (867 - (760 + trailingBarInsets.leading + trailingBarInsets.trailing)) / 2 + trailingBarInsets.leading
        let columnMaxX = columnMinX + 760
        let columnMidX = (columnMinX + columnMaxX) / 2
        // Visually centered near physical screen center (475.5pt) while preserving 16pt inside the right safe area.
        #expect(abs(columnMidX - 475.5) <= 5)
        #expect(columnMaxX <= 867 - 16)

        // Mirrored orientation (vertical toolbar on leading edge): symmetric mirror.
        let leadingBarInsets = HCDuoOuterLayoutPolicy.regularColumnHorizontalPadding(
            safeWidth: 867,
            leadingSafeArea: 84,
            trailingSafeArea: 0,
            isRegularWidth: true,
            verticalToolbarEdge: .leading,
            columnMaxWidth: 760,
            basePadding: 24
        )
        #expect(leadingBarInsets.leading == 16)
        #expect(leadingBarInsets.trailing == 91)

        // Wide window with ample slack achieves exact physical screen center.
        let wideInsets = HCDuoOuterLayoutPolicy.regularColumnHorizontalPadding(
            safeWidth: 1116,
            leadingSafeArea: 0,
            trailingSafeArea: 84,
            isRegularWidth: true,
            verticalToolbarEdge: .trailing,
            columnMaxWidth: 760,
            basePadding: 24
        )
        let wideShift = HCDuoOuterLayoutPolicy.regularColumnHorizontalShift(
            safeWidth: 1116,
            leadingSafeArea: 0,
            trailingSafeArea: 84,
            isRegularWidth: true,
            verticalToolbarEdge: .trailing,
            columnMaxWidth: 760,
            basePadding: 24
        )
        #expect(wideShift == 42)
        #expect(wideInsets.leading - wideInsets.trailing == 84)

        // Symmetric regular window (iPad / Duo portrait) or compact width keeps symmetric base padding.
        let symmetricPad = HCDuoOuterLayoutPolicy.regularColumnHorizontalPadding(
            safeWidth: 834,
            leadingSafeArea: 0,
            trailingSafeArea: 0,
            isRegularWidth: true,
            verticalToolbarEdge: nil,
            columnMaxWidth: 760,
            basePadding: 24
        )
        #expect(symmetricPad == EdgeInsets(top: 0, leading: 24, bottom: 0, trailing: 24))

        let compactOuter = HCDuoOuterLayoutPolicy.regularColumnHorizontalPadding(
            safeWidth: 384,
            leadingSafeArea: 0,
            trailingSafeArea: 82,
            isRegularWidth: false,
            verticalToolbarEdge: .trailing,
            columnMaxWidth: 760,
            basePadding: 6
        )
        #expect(compactOuter == EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))

        // Safe-area metrics quantize fractional values and global safe-vs-full frame deltas cleanly.
        let metrics = ChatHorizontalSafeAreaMetrics(fullWidth: 951.2, leadingSafeArea: 0, trailingSafeArea: 83.8)
        #expect(metrics == ChatHorizontalSafeAreaMetrics(safeWidth: 867, leading: 0, trailing: 84))
        let globalMetrics = ChatHorizontalSafeAreaMetrics(
            safeFrame: CGRect(x: 0, y: 0, width: 867, height: 669),
            fullFrame: CGRect(x: 0, y: 0, width: 951, height: 669)
        )
        #expect(globalMetrics == ChatHorizontalSafeAreaMetrics(safeWidth: 867, leading: 0, trailing: 84))
    }

    @Test("Floating drawer Liquid Glass uses zero opaque tint, balanced scrim alphas, and clean Reduce Transparency fallback")
    func drawerLiquidGlassPolicyAndScrimAlphas() {
        #expect(HCDuoHomeLayoutPolicy.drawerNativeGlassTintAlpha == 0)
        #expect(HCDuoHomeLayoutPolicy.drawerLightScrimAlpha >= 0.12 && HCDuoHomeLayoutPolicy.drawerLightScrimAlpha <= 0.16)
        #expect(HCDuoHomeLayoutPolicy.drawerDarkScrimAlpha == 0.32)
        #expect(HCDuoHomeLayoutPolicy.drawerScrimAlpha(isDark: false) == HCDuoHomeLayoutPolicy.drawerLightScrimAlpha)
        #expect(HCDuoHomeLayoutPolicy.drawerScrimAlpha(isDark: true) == HCDuoHomeLayoutPolicy.drawerDarkScrimAlpha)

        #expect(
            HCDuoHomeLayoutPolicy.drawerUsesNativeGlassChrome(
                reduceTransparency: false,
                reduceGlassEffects: false,
                supportsNativeGlass: true
            ) == true
        )
        #expect(
            HCDuoHomeLayoutPolicy.drawerUsesNativeGlassChrome(
                reduceTransparency: true,
                reduceGlassEffects: false,
                supportsNativeGlass: true
            ) == false
        )
        #expect(
            HCDuoHomeLayoutPolicy.drawerUsesNativeGlassChrome(
                reduceTransparency: false,
                reduceGlassEffects: true,
                supportsNativeGlass: true
            ) == false
        )
        #expect(
            HCDuoHomeLayoutPolicy.drawerUsesNativeGlassChrome(
                reduceTransparency: false,
                reduceGlassEffects: false,
                supportsNativeGlass: false
            ) == false
        )
    }

    @Test("Sidebar footer uses restrained clear glass and monochrome badge policy reserves semantic color for waiting/failed")
    func sidebarFooterAndMonochromeBadgePolicies() {
        #expect(HCSidebarFooterCapsuleStylePolicy.newSessionUsesProminentGlass == false)
        #expect(HCSidebarFooterCapsuleStylePolicy.newSessionUsesAccentTint == false)
        #expect(HCSidebarHeaderMetrics.controlTargetSize >= 36 && HCSidebarHeaderMetrics.controlTargetSize <= 44)
        #expect(SessionsSidebarStylePolicy(isSidebarColumn: true).bottomScrollMargin >= 24)

        // Monochrome work-item count capsule: dot appears only when waiting on the user.
        #expect(HCSidebarBadgeStylePolicy.showsWorkItemBadgeDot(for: .needsYou) == true)
        #expect(HCSidebarBadgeStylePolicy.showsWorkItemBadgeDot(for: .running) == false)
        #expect(HCSidebarBadgeStylePolicy.showsWorkItemBadgeDot(for: .quiet) == false)
        #expect(HCSidebarBadgeStylePolicy.workItemBadgeDotTint(for: .needsYou) == .semanticWarning)
        #expect(HCSidebarBadgeStylePolicy.workItemBadgeDotTint(for: .running) == .monochromeMuted)
        #expect(HCSidebarBadgeStylePolicy.workItemBadgeDotTint(for: .quiet) == .monochromeMuted)

        // Trailing status labels stay quiet monochrome except waiting / failed.
        #expect(HCSidebarBadgeStylePolicy.trailingStatusTint(for: .waitingAnswer) == .semanticWarning)
        #expect(HCSidebarBadgeStylePolicy.trailingStatusTint(for: .failed) == .semanticDanger)
        #expect(HCSidebarBadgeStylePolicy.trailingStatusTint(for: .running) == .monochromeMuted)
        #expect(HCSidebarBadgeStylePolicy.trailingStatusTint(for: .stopping) == .monochromeMuted)
        #expect(HCSidebarBadgeStylePolicy.trailingStatusTint(for: .usageLimitWait) == .monochromeMuted)
    }

    @Test("Collapsed sidebar expand button aligns with nav bar midline across landscape and portrait Duo")
    func collapsedSidebarExpandButtonVerticalAlignmentPolicy() {
        #expect(HCDuoHomeLayoutPolicy.collapsedSidebarButtonTopPadding(hasVerticalToolbar: true) == 20)
        #expect(HCDuoHomeLayoutPolicy.collapsedSidebarButtonTopPadding(hasVerticalToolbar: false) == 5)
        #expect(HCDuoHomeLayoutPolicy.collapsedSidebarButtonLeadingPadding == 16)
        #expect(HCDuoHomeLayoutPolicy.usesChatToolbarExpandButton(hasVerticalToolbar: false, isChatSection: true) == true)
        #expect(HCDuoHomeLayoutPolicy.usesChatToolbarExpandButton(hasVerticalToolbar: true, isChatSection: true) == false)
        #expect(HCDuoHomeLayoutPolicy.usesChatToolbarExpandButton(hasVerticalToolbar: false, isChatSection: false) == false)
    }

    @Test("Compact cold launch lands on conversation list (including demo seeding) while deep links, --open-chat, and warm regular->compact folds open chat")
    @MainActor
    func compactColdLaunchRoutePolicy() throws {
        #expect(HCCompactLaunchRoutePolicy.autoPushesLastSessionOnColdLaunch == false)
        #expect(HCCompactLaunchRoutePolicy.shouldPushChatOnLaunch(hasPendingOpenChatDetail: false, launchArguments: ["--demo"]) == false)
        #expect(HCCompactLaunchRoutePolicy.shouldPushChatOnLaunch(hasPendingOpenChatDetail: true, launchArguments: []) == true)
        #expect(HCCompactLaunchRoutePolicy.shouldPushChatOnLaunch(hasPendingOpenChatDetail: false, launchArguments: ["--demo", "--open-chat"]) == true)

        // Warm regular -> compact fold preserves an open chat, but does not hijack cold launch,
        // non-chat tabs, or active Settings/Inbox sheets.
        #expect(HCCompactLaunchRoutePolicy.shouldPreserveActiveChatOnRegularToCompactFold(
            wasRegular: true,
            nowRegular: false,
            activeTab: .chat,
            settingsSheetPresented: false,
            chatInboxPresented: false,
            hasActiveSession: true
        ) == true)
        #expect(HCCompactLaunchRoutePolicy.shouldPreserveActiveChatOnRegularToCompactFold(
            wasRegular: false,
            nowRegular: false,
            activeTab: .chat,
            settingsSheetPresented: false,
            chatInboxPresented: false,
            hasActiveSession: true
        ) == false)
        #expect(HCCompactLaunchRoutePolicy.shouldPreserveActiveChatOnRegularToCompactFold(
            wasRegular: true,
            nowRegular: false,
            activeTab: .agents,
            settingsSheetPresented: false,
            chatInboxPresented: false,
            hasActiveSession: true
        ) == false)
        #expect(HCCompactLaunchRoutePolicy.shouldPreserveActiveChatOnRegularToCompactFold(
            wasRegular: true,
            nowRegular: false,
            activeTab: .chat,
            settingsSheetPresented: true,
            chatInboxPresented: false,
            hasActiveSession: true
        ) == false)
        #expect(HCCompactLaunchRoutePolicy.shouldPreserveActiveChatOnRegularToCompactFold(
            wasRegular: true,
            nowRegular: false,
            activeTab: .chat,
            settingsSheetPresented: false,
            chatInboxPresented: true,
            hasActiveSession: true
        ) == false)

        // End-to-end demo seeding must not set `pendingOpenChatDetail = true` so compact `--demo`
        // cold launches genuinely stay on the conversation list.
        let suiteName = "io.happyclaw.flp533.demo.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let environment = AppEnvironment(
            keychain: FLP533StubCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let session = environment.enterDemoSession()
        let scene = environment.makeSceneSession(isMainWindow: true)
        defer { scene.disconnect() }
        scene.isCompactConversationListRoot = true
        scene.seedSelectionSynchronouslyIfPossible()
        #expect(session.store.pendingOpenChatDetail == false)
        #expect(scene.pendingOpenChatDetail == false)
        #expect(scene.selectedWorkspaceJid != nil)
        #expect(scene.selectedSessionId != nil)
        #expect(scene.effectiveVisibleSessionKey == nil)
        #expect(environment.sceneRegistry.visibleSessionKeys.isEmpty)

        // While compact cold launch stays on the conversation list — including after switching to
        // another compact tab — a run finishing in the restored default session must STILL record
        // an unread completion instead of registering the hidden session as visible.
        let restoredWs = try #require(scene.selectedWorkspaceJid)
        let restoredSid = try #require(scene.selectedSessionId)
        let restoredKey = try #require(scene.activeSessionKey)
        scene.selectedTab = .agents
        #expect(scene.isCompactConversationListRoot == true)
        #expect(scene.effectiveVisibleSessionKey == nil)
        #expect(environment.sceneRegistry.visibleSessionKeys.isEmpty)
        session.store.sharedData.systemUnreadCompletedAt.removeValue(forKey: restoredKey)
        session.store.handleSocketEvent(.runFinished(chatJid: restoredKey, runId: "run-compact-list-1"))
        #expect(session.store.sharedData.systemUnreadCompletedAt[restoredKey] != nil)
        scene.selectedTab = .chat
        #expect(session.store.sharedData.systemUnreadCompletedAt[restoredKey] != nil)

        // Opening the already-selected cached conversation from the compact list (where
        // `beginSelectingSession` takes its same-session fast path) must register visibility AND
        // clear unread completion & acknowledge failure markers once detail becomes visible.
        if session.store.messagesBySessionKey[restoredKey] == nil {
            session.store.messagesBySessionKey[restoredKey] = []
        }
        session.store.sharedData.systemRunFailures[restoredKey] = true
        session.store.sharedData.systemAcknowledgedFailureAt.removeValue(forKey: restoredKey)
        scene.openCompactSessionFromUserAction(
            workspaceJid: restoredWs,
            sessionId: restoredSid,
            willPushNavigationDetail: true
        )
        scene.isCompactConversationListRoot = false
        #expect(scene.effectiveVisibleSessionKey == restoredKey)
        #expect(environment.sceneRegistry.visibleSessionKeys.contains(restoredKey))
        #expect(session.store.sharedData.systemUnreadCompletedAt[restoredKey] == nil)
        #expect(session.store.sharedData.systemAcknowledgedFailureAt[restoredKey] != nil)

        // Returning to the compact list and tapping a DIFFERENT session must acknowledge only the
        // target session and leave the previously restored session's unread marker untouched.
        scene.isCompactConversationListRoot = true
        let other = try #require(
            session.store.sessionsByWorkspace.lazy
                .flatMap { ws, list in list.map { (ws: ws, sid: $0.id) } }
                .first { SessionAddress.runtimeJid(workspaceJid: $0.ws, sessionId: $0.sid) != restoredKey }
        )
        let otherKey = SessionAddress.runtimeJid(workspaceJid: other.ws, sessionId: other.sid)
        let now = environment.now()
        session.store.sharedData.systemUnreadCompletedAt[restoredKey] = now
        session.store.sharedData.systemUnreadCompletedAt[otherKey] = now
        scene.openCompactSessionFromUserAction(
            workspaceJid: other.ws,
            sessionId: other.sid,
            willPushNavigationDetail: true
        )
        scene.isCompactConversationListRoot = false
        #expect(scene.effectiveVisibleSessionKey == otherKey)
        #expect(session.store.sharedData.systemUnreadCompletedAt[otherKey] == nil)
        #expect(session.store.sharedData.systemUnreadCompletedAt[restoredKey] != nil)

        // Deep-link selection (`applySessionSelection(..., switchToChat: true)`) while parked on
        // the compact list defers acknowledgment until detail actually becomes visible, then
        // clears unread & acknowledges failure for the target session.
        scene.isCompactConversationListRoot = true
        session.store.sharedData.systemUnreadCompletedAt[restoredKey] = environment.now()
        session.store.sharedData.systemRunFailures[restoredKey] = true
        session.store.sharedData.systemAcknowledgedFailureAt.removeValue(forKey: restoredKey)
        scene.applySessionSelection(workspaceJid: restoredWs, sessionId: restoredSid, switchToChat: true)
        #expect(scene.pendingOpenChatDetail == true)
        #expect(session.store.sharedData.systemUnreadCompletedAt[restoredKey] != nil)
        #expect(session.store.sharedData.systemAcknowledgedFailureAt[restoredKey] == nil)
        scene.pendingOpenChatDetail = false
        scene.isCompactConversationListRoot = false
        #expect(scene.effectiveVisibleSessionKey == restoredKey)
        #expect(environment.sceneRegistry.visibleSessionKeys.contains(restoredKey))
        #expect(session.store.sharedData.systemUnreadCompletedAt[restoredKey] == nil)
        #expect(session.store.sharedData.systemAcknowledgedFailureAt[restoredKey] != nil)

        // Foregrounding an already-open chat session clears unread completions recorded while backgrounded.
        environment.handleScenePhaseChange(scene: scene, phase: .background)
        session.store.sharedData.systemUnreadCompletedAt[restoredKey] = environment.now()
        environment.handleScenePhaseChange(scene: scene, phase: .active)
        #expect(session.store.sharedData.systemUnreadCompletedAt[restoredKey] == nil)

        // Scene reactivation while parked on compact list root keeps transport visibility isolated
        // and preserves unread completions recorded while away.
        scene.isCompactConversationListRoot = true
        session.store.sharedData.systemUnreadCompletedAt[restoredKey] = environment.now()
        environment.handleScenePhaseChange(scene: scene, phase: .active)
        #expect(environment.sceneRegistry.visibleSessionKeys.isEmpty)
        #expect(session.transportChatJid == nil)
        #expect(session.store.sharedData.systemUnreadCompletedAt[restoredKey] != nil)

        // SWR provisional reconcile must never auto-push into chat when parked on compact list root.
        let provisionalReconcileInputs = SceneSession.SeedSelectionInputs(
            isConnected: true,
            workspaceJids: ["web:ws1"],
            sessionIdsByWorkspace: ["web:ws1": ["s1", "s2"]],
            hasBlockingPendingSystemRoute: false,
            needsLiveBootstrapAfterCacheHydration: false,
            hasAuthenticatedUser: true,
            isLoadingSessions: false,
            hasPendingLiveBootstrapTask: false,
            storeSelectedWorkspaceJid: "web:ws1",
            storeSelectedSessionId: "s2",
            pendingOpenChatDetail: false,
            populatedMessageSessionKeys: [],
            nonEmptyPlaceholderSessionKeys: [],
            persistsSessionState: true,
            savedWorkspaceJid: "web:ws1",
            savedSessionId: "s2",
            sceneSelectedWorkspaceJid: "web:ws1",
            sceneSelectedSessionId: "s1",
            sceneExpandedWorkspaces: ["web:ws1"],
            hasProvisionalCacheSeed: true,
            hasActiveNewSessionSheet: false,
            hasActiveWorkspaceFilesSheet: false,
            hasComposerDraftText: false,
            hasComposerAttachments: false,
            selectedTab: .chat,
            chatInboxPresented: false,
            isCompactConversationListRoot: true
        )
        if case let .selectSession(_, sessionId, _, switchToChat, _, _, _) = SceneSession.resolveSeedSelection(provisionalReconcileInputs) {
            #expect(sessionId == "s2")
            #expect(switchToChat == false)
        } else {
            Issue.record("Expected .selectSession for provisional reconcile")
        }
    }

    @Test("Split View scene deactivation clears keyboard coverage and focus; half-screen sheets default to medium/large; tree guide uses 1pt rail and 44pt targets")
    func splitViewKeyboardResetHalfSheetAndTreeGuidePolicies() {
        #expect(HCSplitViewKeyboardResetPolicy.shouldClearKeyboardState(scenePhase: .active) == false)
        #expect(HCSplitViewKeyboardResetPolicy.shouldClearKeyboardState(scenePhase: .inactive) == true)
        #expect(HCSplitViewKeyboardResetPolicy.shouldClearKeyboardState(scenePhase: .background) == true)

        #expect(HCDuoOuterLayoutPolicy.usesFullHeightSheet(hasVerticalToolbar: true, isCompactHeight: false) == false)
        #expect(HCDuoOuterLayoutPolicy.usesFullHeightSheet(hasVerticalToolbar: false, isCompactHeight: false) == false)
        #expect(HCDuoOuterLayoutPolicy.usesFullHeightSheet(hasVerticalToolbar: false, isCompactHeight: true) == true)

        // FLP-533 / FLP-544: UIKit regular floating sidebar pushes the single-layer translucent
        // workspace switcher directly inside the drawer's NavigationStack (zero stacked Menu glass),
        // while compact top bar and macOS standalone sidebar retain native Menu + sheet manager.
        #expect(
            HCWorkspaceScopeMenuPolicy.managerPresentation(
                isSidebarColumn: true,
                supportsSidebarNavigationPush: true
            ) == .navigationPush
        )
        #expect(
            HCWorkspaceScopeMenuPolicy.triggerInteraction(
                isSidebarColumn: true,
                supportsSidebarNavigationPush: true
            ) == .directNavigationPush
        )
        #expect(
            HCWorkspaceScopeMenuPolicy.managerPresentation(
                isSidebarColumn: false,
                supportsSidebarNavigationPush: true
            ) == .sheet
        )
        #expect(
            HCWorkspaceScopeMenuPolicy.triggerInteraction(
                isSidebarColumn: false,
                supportsSidebarNavigationPush: true
            ) == .menu
        )
        #expect(
            HCWorkspaceScopeMenuPolicy.managerPresentation(
                isSidebarColumn: true,
                supportsSidebarNavigationPush: false
            ) == .sheet
        )
        #expect(
            HCWorkspaceScopeMenuPolicy.triggerInteraction(
                isSidebarColumn: true,
                supportsSidebarNavigationPush: false
            ) == .menu
        )
        let activeWs = WorkspaceGroup(jid: "web:active", name: "Active", folder: "active", isHome: true)
        let archivedWs = WorkspaceGroup(jid: "web:archived", name: "Archived", folder: "archived")
        let candidates: [String: HCWorkspaceAttentionCandidate] = [
            activeWs.jid: HCWorkspaceAttentionCandidate(workspace: activeWs, waitingCount: 1, isArchived: false),
            archivedWs.jid: HCWorkspaceAttentionCandidate(workspace: archivedWs, isArchived: true),
        ]
        #expect(
            HCWorkspaceScopeMenuPolicy.visibleActiveWorkspaces(
                orderedWorkspaces: [activeWs, archivedWs],
                candidates: candidates,
                selectedWorkspaceJid: nil
            ).map(\.jid) == ["web:active"]
        )
        #expect(
            HCWorkspaceScopeMenuPolicy.visibleActiveWorkspaces(
                orderedWorkspaces: [activeWs, archivedWs],
                candidates: candidates,
                selectedWorkspaceJid: archivedWs.jid
            ).map(\.jid) == ["web:active", "web:archived"]
        )
        #expect(HCWorkspaceScopeMenuPolicy.menuSubtitle(count: 3, signal: nil) == "3 个对话")
        #expect(HCWorkspaceScopeMenuPolicy.menuSubtitle(count: 2, signal: .waiting) == "2 个对话 · 待处理")
        #expect(
            HCWorkspaceScopeMenuPolicy.menuSymbolName(workspace: activeWs, selected: true, signal: .waiting) == "checkmark"
        )
        #expect(
            HCWorkspaceScopeMenuPolicy.menuSymbolName(workspace: activeWs, selected: false, signal: .waiting) == "exclamationmark.circle"
        )
        #expect(
            HCWorkspaceScopeMenuPolicy.menuSymbolName(workspace: activeWs, selected: false, signal: nil) == "sparkles"
        )
        #expect(HCAdaptivePresentationLock.effectivePrefersPopover(prefersPopover: true, isCompactHeight: false, hasVerticalToolbar: true) == true)
        #expect(HCAdaptivePresentationLock.effectivePrefersPopover(prefersPopover: true, isCompactHeight: true, hasVerticalToolbar: false) == false)

        // Sidebar section header Gestalt proximity & semantic differentiation (FLP-533).
        #expect(HCSidebarSectionHeaderStylePolicy.topSpacing(isFirst: true) == 6)
        #expect(HCSidebarSectionHeaderStylePolicy.topSpacing(isFirst: false) == 14)
        #expect(HCSidebarSectionHeaderStylePolicy.bottomSpacing == 4)
        #expect(HCSidebarSectionHeaderStylePolicy.showsTopHairline(isFirst: true) == false)
        #expect(HCSidebarSectionHeaderStylePolicy.showsTopHairline(isFirst: false) == true)
        #expect(HCSidebarSectionHeaderStylePolicy.showsWaitingDot(for: .needsYou) == true)
        #expect(HCSidebarSectionHeaderStylePolicy.showsWaitingDot(for: .today) == false)
        #expect(HCSidebarSectionHeaderStylePolicy.showsPinGlyph(for: .pinned) == true)
        #expect(HCSidebarSectionHeaderStylePolicy.showsPinGlyph(for: .earlier) == false)
        #expect(HCSidebarSectionHeaderStylePolicy.showsTrailingCount(for: .needsYou) == true)
        #expect(HCSidebarSectionHeaderStylePolicy.showsTrailingCount(for: .pinned) == false)

        #expect(HCSidebarTreeGuideMetrics.railWidth >= 22 && HCSidebarTreeGuideMetrics.railWidth <= 26)
        #expect(HCSidebarTreeGuideMetrics.lineWidth == 1)
        #expect(HCSidebarTreeGuideMetrics.minInteractiveRowHeight >= 44)

        // Disclosure rows keep 2pt vertical spacing while child/ended tree rows use 0pt so vertical trunks join seamlessly.
        let disclosure = WorkItemFoldEntryViewState.disclosure(
            .init(
                parentRowId: "p",
                rollup: WorkItemSessionFolding.Rollup([]),
                isExpanded: false,
                isLastInGroup: true
            )
        )
        #expect(SessionFeedListRowStyle.insets(
            for: .workItem(disclosure),
            isCompactDesktop: false,
            cardVerticalInset: 6,
            isSidebarColumn: true
        ) == EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        #expect(SessionFeedListRowStyle.insets(
            for: .workItem(.endedToggle(.init(parentRowId: "p", count: 2, isExpanded: false, isLastInGroup: true))),
            isCompactDesktop: false,
            cardVerticalInset: 6,
            isSidebarColumn: true
        ) == EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
    }
}
