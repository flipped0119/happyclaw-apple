import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawDiagnostics
import HappyClawKit
import HappyClawFeatureSupport

/// Top-level root view of the HappyClaw iOS 26 Liquid Glass app.
public struct HappyClawRootView: View {
    private let store: AppStore
    private let chatUIHost: ChatUIHostBridge

    @MainActor
    public init(store: AppStore) {
        self.store = store
        self.chatUIHost = ChatUIHostBridge.bridge(for: store)
    }

    public var body: some View {
        HappyClawThemeContainer(preferences: store.sharedData.preferences.appearance) {
            RootContentContainer()
                .environment(store)
                .environment(\.chatUIHost, chatUIHost)
        }
    }
}

private struct SelectionSeedTrigger: Equatable {
    let sceneIdentity: ObjectIdentifier
    let connectionState: AppStore.ConnectionState
    let workspaceJids: [String]
    let sessionsRevision: UInt64
    let storeSelectedWorkspaceJid: String?
    let storeSelectedSessionId: String?
    let currentUserId: String?
    let needsLiveBootstrap: Bool
    let isLoadingSessions: Bool
    let isLocked: Bool
}

private struct SceneSelectionSeedObserver: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }

    private var selectionSeedTrigger: SelectionSeedTrigger {
        // `sharedData.sessionsRevision` is directly observable and increments only when
        // `workspaces`, `sessionsByWorkspace`, or `sessionPageStateByWorkspace` changes, avoiding
        // O(W) signature allocations while remaining invisible to 50 ms streaming token mutations.
        SelectionSeedTrigger(
            sceneIdentity: ObjectIdentifier(scene),
            connectionState: store.connectionState,
            workspaceJids: store.workspaces.map(\.jid),
            sessionsRevision: store.sharedData.sessionsRevision,
            storeSelectedWorkspaceJid: store.selectedWorkspaceJid,
            storeSelectedSessionId: store.selectedSessionId,
            currentUserId: store.currentUser?.id,
            needsLiveBootstrap: store.needsLiveBootstrapAfterCacheHydration,
            isLoadingSessions: store.isLoadingSessions,
            isLocked: appLock.isLocked
        )
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            // Single-pass convergence invariant: if `seedSelectionSynchronouslyIfPossible()` mutates
            // `scene.selectedWorkspaceJid/SessionId` (or cache bootstrap updates `store.selected*`),
            // any follow-up `onChange` hits `applySeedSelectionIfReady`'s fast-path guard
            // (`selectedWorkspaceJid != nil && !isProvisionalReconcile && !canUpgradeZeroSessionSelection`)
            // and returns immediately with zero state mutations.
            .onChange(of: selectionSeedTrigger, initial: true) { _, _ in
                scene.seedSelectionSynchronouslyIfPossible()
            }
    }
}

private struct RootContentContainer: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var toolbarVerticalEdge: HorizontalEdge? = nil

    var body: some View {
        let appLock = AppLockCoordinator.shared

        ZStack(alignment: .top) {
            palette.canvas.ignoresSafeArea()

            switch store.connectionState {
            case .signedOut:
                ServerLoginView()
            case .authenticating:
                VStack(spacing: 14) {
                    HCBrandMark(size: 56)
                    ProgressView().tint(palette.accent)
                    Button("取消") { store.cancelAuthentication() }.frame(minHeight: 44)
                    Text("正在连接 HappyClaw…").font(.subheadline.weight(.medium)).foregroundStyle(palette.textSecondary)
                }
                // Center the logo (not the stack) on the screen to match the 56pt `LaunchLogo`.
                .alignmentGuide(VerticalAlignment.center) { _ in 28 }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .vertical)
            case .connected:
                #if canImport(AppKit) && !targetEnvironment(macCatalyst)
                MacTelegramShellView()
                #else
                MainShellView()
                #endif
            }

            #if !canImport(UIKit)
            RootMacToastOverlay()
                .zIndex(100)
            #endif
        }
        .hcAppLockGate(coordinator: appLock)
        .background { RootModalPresentationDriver() }
        .background { RootSystemEffectsDriver() }
        .background { SceneSelectionSeedObserver() }
        .background { LaunchSafeModeAlertDriver() }
        // RFC-0003 P0-1: `systemSnapshot` / `pendingInboxCount` read every reducer, so they change at
        // the 20Hz streaming flush rate. Observe them in a zero-size leaf so only that leaf re-runs,
        // not this root body (and everything it rebuilds).
        .background { HCSystemSnapshotObserver() }
        .hcReadsVerticalToolbarEdge($toolbarVerticalEdge)
        .environment(\.hcToolbarVerticalEdge, toolbarVerticalEdge)
        .onOpenURL { url in
            store.handleIncomingURL(url)
        }
    }
}

/// Zero-size observer for values derived from every session reducer (RFC-0003 P0-1).
private struct HCSystemSnapshotObserver: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .task(id: SystemIntegrationCoordinator.systemSnapshotContent(for: store)) {
                let scope = store.taskScope
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard scope.isActive else { return }
                await scene.seedSelectionIfNeeded(respectPendingSystemRoute: true)
                guard scope.isActive else { return }
                store.publishSystemSnapshot()
            }
            .onChange(of: store.pendingInboxCount, initial: true) { _, count in
                // Republish as a stored value: badge readers (session list toolbar, mac shell)
                // then re-render only when the count changes, not on every reducer flush.
                if store.pendingInboxBadgeCount != count { store.pendingInboxBadgeCount = count }
                store.updateLocalBadge(count: count)
            }
    }
}

/// Zero-size leaf presenting a gentle one-time notice when `HCLaunchGuard` enters safe mode after
/// consecutive unsettled launches, keeping the user on the conversation list without blocking manual taps.
private struct LaunchSafeModeAlertDriver: View {
    @Environment(SceneSession.self) private var scene
    @State private var showSafeModeAlert = false

    private var launchGuard: HCLaunchGuard {
        scene.environment.launchGuard
    }

    private var shouldPresent: Bool {
        if case .connected = scene.store.connectionState {
            return launchGuard.isAlertPending
        }
        return false
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: shouldPresent, initial: true) { _, pending in
                if pending && !showSafeModeAlert {
                    showSafeModeAlert = true
                } else if !pending && showSafeModeAlert {
                    showSafeModeAlert = false
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: HCLaunchGuard.didChangeNotification, object: launchGuard)) { _ in
                let pending = shouldPresent
                if showSafeModeAlert != pending {
                    showSafeModeAlert = pending
                }
            }
            .alert("已进入安全模式", isPresented: $showSafeModeAlert) {
                Button("留在会话列表", role: .cancel) {
                    launchGuard.dismissAlert()
                }
                Button("恢复正常模式") {
                    launchGuard.openNormally()
                    scene.seedSelectionSynchronouslyIfPossible()
                }
            } message: {
                Text("检测到连续启动异常，本次已跳过自动恢复上次会话。你仍可在会话列表中直接点击进入任意会话。")
            }
    }
}

/// Window shell: the system TabView (Liquid Glass bottom tabs) in a compact-width window, and ONE
/// unified `NavigationSplitView` (`UnifiedRegularSplitShell`) in any regular-width window (iPad
/// full screen / portrait / landscape / split / Stage Manager + unfolded iPhone Duo).
private struct MainShellView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var layoutMetrics = ShellLayoutMetrics.initial(isiPadOnMac: HCiPadOnMacChromePolicy.isActive)
    @State private var lastCommittedRegularShell: Bool? = nil
    @State private var preserveActiveSessionOnFold = false
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var measuredWindowSize: CGSize = .zero
    @State private var postureTransition = HCShellPostureTransitionCoordinator()

    private func handleShellGeometryUpdate(nextSize: CGSize, isRegularWidth regular: Bool) {
        let isiPadOnMac = HCiPadOnMacChromePolicy.isActive
        let resolved = HCShellLayoutResolution.resolve(
            size: nextSize,
            isRegularWidthTrait: regular,
            isiPadOnMac: isiPadOnMac,
            previousMetrics: layoutMetrics
        )
        let effectiveRegular = resolved.usesSectionShell
        if let previousRegular = lastCommittedRegularShell, previousRegular != effectiveRegular {
            if let plan = HCShellPostureTransitionPolicy.transitionPlan(
                hasMeasuredPreviousShell: true,
                wasRegular: previousRegular,
                nowRegular: effectiveRegular,
                reduceMotion: reduceMotion,
                activeTab: scene.selectedTab,
                settingsSheetPresented: scene.settingsSheetPresented,
                chatInboxPresented: scene.chatInboxPresented,
                hasActiveSession: scene.selectedWorkspaceJid != nil && scene.selectedSessionId != nil,
                inspectorPresented: scene.inspectorPresented
            ) {
                preserveActiveSessionOnFold = plan.preservesActiveChat
                if plan.resetsInspector {
                    scene.inspectorPresented = false
                }
                if plan.animatesSnapshot {
                    postureTransition.beginTransition(direction: plan.direction, reduceMotion: reduceMotion)
                }
            }
            lastCommittedRegularShell = effectiveRegular
        } else if nextSize.width > 0 {
            lastCommittedRegularShell = effectiveRegular
            if effectiveRegular {
                preserveActiveSessionOnFold = false
            }
        }
        if layoutMetrics != resolved.layoutMetrics {
            layoutMetrics = resolved.layoutMetrics
        }
    }

    // Single quantized geometry observer (replaces 3 separate `.onGeometryChange` modifiers):
    // ignores the keyboard on the measuring layer so focusing the composer never shifts posture,
    // and recomputes when either window size or `horizontalSizeClass` changes across Duo fold/unfold.
    private var windowObserver: some View {
        let regular = horizontalSizeClass == .regular
        return Color.clear
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { nextSize in
                measuredWindowSize = nextSize
                handleShellGeometryUpdate(nextSize: nextSize, isRegularWidth: regular)
            }
            .onChange(of: regular) { _, nowRegular in
                handleShellGeometryUpdate(nextSize: measuredWindowSize, isRegularWidth: nowRegular)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
    #endif

    private var isRegularWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .regular
        #else
        true
        #endif
    }

    private var usesSectionShell: Bool {
        #if canImport(UIKit)
        HCShellChromePolicy.usesSectionShell(
            isRegularWidth: isRegularWidth,
            containerWidth: measuredWindowSize.width
        )
        #else
        HCShellChromePolicy.usesSectionShell(isRegularWidth: isRegularWidth)
        #endif
    }

    var body: some View {
        #if canImport(UIKit)
        let currentResolution = HCShellLayoutResolution.resolve(
            size: measuredWindowSize,
            isRegularWidthTrait: isRegularWidth,
            isiPadOnMac: HCiPadOnMacChromePolicy.isActive,
            previousMetrics: layoutMetrics
        )
        let currentUsesSectionShell = currentResolution.usesSectionShell
        let currentLayoutMetrics = currentResolution.layoutMetrics
        #else
        let currentUsesSectionShell = usesSectionShell
        let currentLayoutMetrics = layoutMetrics
        #endif

        let isFoldingChatFromRegular = lastCommittedRegularShell == true
            && !currentUsesSectionShell
            && HCCompactLaunchRoutePolicy.shouldPreserveActiveChatOnRegularToCompactFold(
                wasRegular: true,
                nowRegular: false,
                activeTab: scene.selectedTab,
                settingsSheetPresented: scene.settingsSheetPresented,
                chatInboxPresented: scene.chatInboxPresented,
                hasActiveSession: scene.selectedWorkspaceJid != nil && scene.selectedSessionId != nil
            )
        let initialCompactChatRoute: CompactChatRoute? = (preserveActiveSessionOnFold || isFoldingChatFromRegular)
            ? scene.selectedWorkspaceJid.flatMap { wsJid in
                scene.selectedSessionId.map { sid in
                    CompactChatRoute.session(.init(workspaceJid: wsJid, sessionId: sid))
                }
            }
            : nil

        Group {
            #if canImport(UIKit)
            if measuredWindowSize.width <= 0 {
                // FLP-499: wait one layout pass for `.onGeometryChange` so neither a premature
                // `NavigationSplitView` (crash risk at 466×678) nor a transient `TabView` mounts.
                palette.canvas.ignoresSafeArea()
            } else if currentUsesSectionShell {
                UnifiedRegularSplitShell(layoutMetrics: currentLayoutMetrics)
                    .transition(.opacity)
            } else {
                tabView(initialChatRoute: initialCompactChatRoute)
                    .transition(.opacity)
            }
            #else
            if currentUsesSectionShell {
                UnifiedRegularSplitShell(layoutMetrics: currentLayoutMetrics)
                    .transition(.opacity)
            } else {
                tabView(initialChatRoute: initialCompactChatRoute)
                    .transition(.opacity)
            }
            #endif
        }
        .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: currentUsesSectionShell)
        .tint(palette.accent)
        .environment(\.chatRowUIState, scene.rowUIState)
        .environment(\.hcSidebarTransientState, scene.sidebarTransientState)
        .environment(\.hcSidebarModalsHoisted, true)
        .background { MainShellHoistedModalsDriver() }
        #if canImport(UIKit)
        .background { windowObserver }
        .background { HCShellPostureTransitionAnchor(coordinator: postureTransition) }
        #endif
        .onAppear {
            scene.hostsSharedInChatSearch = true
        }
        .onDisappear {
            scene.hostsSharedInChatSearch = false
            #if canImport(UIKit)
            postureTransition.cancelActiveTransition()
            #endif
        }
        .onChange(of: usesSectionShell) { wasRegular, nowRegular in
            if scene.inspectorPresented {
                scene.inspectorPresented = false
            }
            // Preserve Agents deep navigation routes across compact ⇄ regular transitions.
            // Settings routes (`platformPath` / `selectedPlatformDestination`) are reconciled directly
            // by `PlatformHubView` once its actual container width (which may stay single-column in a
            // < 640pt regular sheet) is measured (FLP-499 / FLP-495).
            let nextAgent = HCAdaptiveNavigationPolicy.transitionAgentSelection(
                toRegular: nowRegular,
                compactPath: scene.agentsCompactPath,
                selectedProfileId: scene.agentsSelectedProfileId
            )
            scene.agentsCompactPath = nextAgent.compactPath
            scene.agentsSelectedProfileId = nextAgent.selectedProfileId

            let nextWorkItem = HCShellChromePolicy.transitionChatWorkItemRoute(
                toRegular: nowRegular,
                activeSection: scene.selectedTab,
                chatDetailPath: scene.chatDetailPath,
                presentedWorkItemDetailID: scene.presentedWorkItemDetailID
            )
            if scene.chatDetailPath != nextWorkItem.chatDetailPath {
                scene.chatDetailPath = nextWorkItem.chatDetailPath
            }
            if scene.presentedWorkItemDetailID != nextWorkItem.presentedWorkItemDetailID {
                scene.presentedWorkItemDetailID = nextWorkItem.presentedWorkItemDetailID
            }

            if wasRegular && !nowRegular {
                // Closing regular Settings Sheet when collapsing to compact switches cleanly to the Settings tab.
                if scene.settingsSheetPresented {
                    scene.settingsSheetPresented = false
                    scene.selectedTab = .platform
                } else if scene.chatInboxPresented {
                    // Converge open Inbox sheet into CompactChatWorkbenchView's navigation stack without ghost modals.
                    scene.selectedTab = .chat
                } else if !preserveActiveSessionOnFold,
                          HCCompactLaunchRoutePolicy.shouldPreserveActiveChatOnRegularToCompactFold(
                              wasRegular: wasRegular,
                              nowRegular: nowRegular,
                              activeTab: scene.selectedTab,
                              settingsSheetPresented: scene.settingsSheetPresented,
                              chatInboxPresented: scene.chatInboxPresented,
                              hasActiveSession: scene.selectedWorkspaceJid != nil && scene.selectedSessionId != nil
                          ) {
                    // Fallback if `CompactChatWorkbenchView` mounted before `preserveActiveSessionOnFold` seeded its initial path.
                    scene.openChatDetail()
                }
            } else if !wasRegular && nowRegular {
                preserveActiveSessionOnFold = false
                if HCShellChromePolicy.section(for: scene.selectedTab) == .platform {
                    scene.settingsSheetPresented = true
                    scene.applyRegularSettingsTabRedirect(.chat)
                }
            }
        }
        .onChange(of: scene.chatDetailPath) { _, newPath in
            // If a compact-width shell (including a 466pt Duo fold transient with a stale regular trait)
            // receives a work-item push onto `chatDetailPath`, translate it immediately to the root sheet
            // so tapping the work-item detail button never silently drops into an unmounted stack.
            guard !usesSectionShell, !newPath.isEmpty else { return }
            let nextWorkItem = HCShellChromePolicy.transitionChatWorkItemRoute(
                toRegular: false,
                activeSection: scene.selectedTab,
                chatDetailPath: newPath,
                presentedWorkItemDetailID: scene.presentedWorkItemDetailID
            )
            scene.chatDetailPath = nextWorkItem.chatDetailPath
            scene.presentedWorkItemDetailID = nextWorkItem.presentedWorkItemDetailID
        }
        .onChange(of: scene.selectedTab) { _, newTab in
            if newTab == .workspaces {
                scene.selectedTab = .chat
                return  // the redirect fires this handler again; buzz once
            }
            HCHaptics.light()
        }
        .task {
            await ChatFirstUsePrewarm.shared.runIfNeeded()
        }
    }

    private func compactTabContent(_ tab: AppTab, initialChatRoute: CompactChatRoute?) -> AnyView {
        // Erase the top-level section type at the tab stage boundary so unoptimized Debug builds
        // do not stack-allocate all four section view hierarchies on one main-thread frame.
        switch tab {
        case .chat, .workspaces:
            AnyView(CompactChatWorkbenchView(
                initialRoute: initialChatRoute,
                onConsumedInitialRoute: {
                    if preserveActiveSessionOnFold {
                        preserveActiveSessionOnFold = false
                    }
                }
            ))
        case .agents: AnyView(AgentsFeatureView())
        case .automations: AnyView(AutomationsFeatureView())
        case .platform: AnyView(PlatformHubView())
        }
    }

    private func tabView(initialChatRoute: CompactChatRoute?) -> some View {
        @Bindable var bindableScene = scene

        return TabView(selection: $bindableScene.selectedTab) {
            ForEach(HCShellChromePolicy.sectionTabs) { tab in
                Tab(tab.title, systemImage: tab.systemImage, value: tab) {
                    compactTabContent(tab, initialChatRoute: initialChatRoute)
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .hcTabBarMinimizesOnScrollDown()
    }
}

private typealias CompactChatRoute = HCAdaptiveNavigationPolicy.CompactChatStackRoute

/// Pure launch-routing rule for compact-width shells (iPhone / folded iPhone Duo, FLP-533):
/// - Cold launch always lands cleanly on the conversation list instead of force-pushing the last
///   session (`autoPushesLastSessionOnColdLaunch == false`).
/// - Explicit deep links / push notifications / App Intents (`pendingOpenChatDetail`), UI-test
///   `--open-chat` launch arguments, and warm folds from an open regular chat into compact width
///   route directly into the active conversation.
enum HCCompactLaunchRoutePolicy {
    static let autoPushesLastSessionOnColdLaunch = false

    static func shouldPushChatOnLaunch(
        hasPendingOpenChatDetail: Bool,
        launchArguments: [String]
    ) -> Bool {
        hasPendingOpenChatDetail || launchArguments.contains("--open-chat")
    }

    static func shouldPreserveActiveChatOnRegularToCompactFold(
        wasRegular: Bool,
        nowRegular: Bool,
        activeTab: AppTab,
        settingsSheetPresented: Bool,
        chatInboxPresented: Bool,
        hasActiveSession: Bool
    ) -> Bool {
        wasRegular
            && !nowRegular
            && HCShellChromePolicy.section(for: activeTab) == .chat
            && !settingsSheetPresented
            && !chatInboxPresented
            && hasActiveSession
    }
}

/// Compact-width Chat workbench (iPhone / folded Duo 5.4" / iPad Slide Over):
/// uses native `NavigationStack` + `.navigationDestination` with `.toolbar(.hidden, for: .tabBar)`
/// so pushing a conversation hides the bottom tab bar cleanly and popping back restores it reliably.
private struct CompactChatWorkbenchView: View {
    @Environment(SceneSession.self) private var scene
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .detail
    @State private var compactPath: [CompactChatRoute]
    @State private var didConsumeOpenChatLaunchArg = false
    @State private var pendingLaunchArgOpenChat = false
    private let onConsumedInitialRoute: (() -> Void)?
    /// Non-routing launch arguments apply once per process.
    @MainActor private static var didApplyLaunchArgs = false

    init(
        initialRoute: CompactChatRoute? = nil,
        onConsumedInitialRoute: (() -> Void)? = nil
    ) {
        self._compactPath = State(initialValue: initialRoute.map { [$0] } ?? [])
        self.onConsumedInitialRoute = onConsumedInitialRoute
    }
    var body: some View {
        @Bindable var bindableScene = scene

        NavigationStack(path: $compactPath) {
            WorkspaceSessionSidebarView(
                preferredCompactColumn: $preferredCompactColumn,
                onOpenCompactSession: { wsJid, sid in
                    // Select before pushing: the chat's first frame (and the push transition)
                    // must already show this session, not the previous one or nothing.
                    let target = CompactChatRoute.session(.init(workspaceJid: wsJid, sessionId: sid))
                    let willPushDetail = compactPath.last != target
                    if scene.inspectorPresented {
                        scene.inspectorPresented = false
                    }
                    scene.openCompactSessionFromUserAction(
                        workspaceJid: wsJid,
                        sessionId: sid,
                        willPushNavigationDetail: willPushDetail
                    )
                    if willPushDetail {
                        scene.isCompactConversationListRoot = false
                        compactPath = [target]
                    }
                }
            )
            .navigationDestination(for: CompactChatRoute.self) { route in
                switch route {
                case let .session(key):
                    ChatFeatureView()
                        #if canImport(UIKit)
                        .toolbar(.hidden, for: .tabBar)
                        #endif
                        .task(id: "\(key.workspaceJid)#\(key.sessionId)") {
                            if scene.selectedWorkspaceJid != key.workspaceJid || scene.selectedSessionId != key.sessionId {
                                await scene.selectSession(
                                    workspaceJid: key.workspaceJid,
                                    sessionId: key.sessionId,
                                    switchToChat: false
                                )
                            }
                        }
                case .inbox:
                    // 收件箱压在对话导航栈里：返回回到对话页，不切到「平台」标签页。
                    PendingInboxView()
                        #if canImport(UIKit)
                        .toolbar(.hidden, for: .tabBar)
                        #endif
                }
            }
        }
        .onChange(of: compactPath.isEmpty) { _, isEmpty in
            if isEmpty {
                HCInteractionTiming.cancel(.sessionOpen, scope: scene.timingScope)
                if scene.inspectorPresented {
                    scene.inspectorPresented = false
                }
            }
        }
        .sheet(isPresented: $bindableScene.inspectorPresented) {
            SessionInspectorView(presentedAsSheet: true)
        }
        .onAppear {
            onConsumedInitialRoute?()
            syncCompactConversationListVisibility()
            scene.seedSelectionSynchronouslyIfPossible()
            let args = ProcessInfo.processInfo.arguments
            if !didConsumeOpenChatLaunchArg,
               HCCompactLaunchRoutePolicy.shouldPushChatOnLaunch(
                   hasPendingOpenChatDetail: false,
                   launchArguments: args
               ) {
                didConsumeOpenChatLaunchArg = true
                pendingLaunchArgOpenChat = true
            }
            consumePendingOpenChatDetail()
            consumePendingLaunchArgOpenChatIfReady()
            if scene.chatInboxPresented {
                compactPath = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: true)
            }
            syncCompactConversationListVisibility()
        }
        .onChange(of: scene.selectedSessionId) { _, _ in
            consumePendingLaunchArgOpenChatIfReady()
        }
        .onChange(of: scene.chatInboxPresented) { _, presented in
            let next = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: presented)
            if next != compactPath { compactPath = next }
        }
        .onChange(of: compactPath) { _, path in
            syncCompactConversationListVisibility()
            // 用户从收件箱返回（系统返回按钮或侧滑）时同步收起状态。
            let presented = HCAdaptiveNavigationPolicy.inboxPresented(
                afterCompactPathChange: path,
                currentlyPresented: scene.chatInboxPresented
            )
            if presented != scene.chatInboxPresented { scene.chatInboxPresented = presented }
        }
        .onChange(of: scene.openChatDetailTrigger) { _, _ in
            consumePendingOpenChatDetail()
        }
        .onChange(of: scene.selectedTab) { _, newTab in
            if newTab == .chat {
                consumePendingOpenChatDetail()
            }
        }
        .task {
            guard !Self.didApplyLaunchArgs else { return }
            Self.didApplyLaunchArgs = true
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--open-inspector") {
                scene.inspectorPresented = true
            }
        }
    }

    private func consumePendingLaunchArgOpenChatIfReady() {
        guard pendingLaunchArgOpenChat,
              scene.selectedWorkspaceJid != nil,
              scene.selectedSessionId != nil else { return }
        pendingLaunchArgOpenChat = false
        preferredCompactColumn = .detail
        pushActiveSessionInCompact()
    }

    private func syncCompactConversationListVisibility() {
        let showsSessionDetail = compactPath.contains { route in
            if case .session = route { return true }
            return false
        }
        let isAtListRoot = !showsSessionDetail
        if scene.isCompactConversationListRoot != isAtListRoot {
            scene.isCompactConversationListRoot = isAtListRoot
        }
    }

    private func pushActiveSessionInCompact() {
        guard let wsJid = scene.selectedWorkspaceJid,
              let sid = scene.selectedSessionId else { return }
        scene.isCompactConversationListRoot = false
        let route = CompactChatRoute.session(.init(workspaceJid: wsJid, sessionId: sid))
        if compactPath.last != route {
            compactPath = [route]
        }
    }

    private func consumePendingOpenChatDetail() {
        guard scene.pendingOpenChatDetail else { return }
        scene.pendingOpenChatDetail = false
        preferredCompactColumn = .detail
        pushActiveSessionInCompact()
    }
}

/// Zero-size sibling modal host mounted above `MainShellView`'s compact ⇄ regular branch so
/// scene-level sheets (`QuickWorkspaceSwitcherSheet`, `WorkspaceFilesBrowserSheet`,
/// `BackgroundTasksSheetView`, `HCSafariView`, and `SessionsListModalsHost`) stay alive across
/// Duo fold/unfold and Book Posture transitions without dismissing drafts or spawning ghost modals (FLP-495).
private struct MainShellHoistedModalsDriver: View {
    @Environment(SceneSession.self) private var scene

    var body: some View {
        @Bindable var bindableSidebarState = scene.sidebarTransientState
        let store = scene.store
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background {
                ChatShellSheetsHost(store: store, scene: scene)
            }
            .background {
                SessionsListModalsHost(
                    store: store,
                    scene: scene,
                    workspacePendingDelete: $bindableSidebarState.workspacePendingDelete,
                    workspacePendingRename: $bindableSidebarState.workspacePendingRename,
                    workspaceRenameDraft: $bindableSidebarState.workspaceRenameDraft,
                    workspaceForIconPicker: $bindableSidebarState.workspaceForIconPicker,
                    workspaceForFiles: $bindableSidebarState.workspaceForFiles,
                    settingsWorkspace: $bindableSidebarState.settingsWorkspace,
                    sessionPendingDelete: $bindableSidebarState.sessionPendingDelete,
                    sessionProtectedFromDelete: $bindableSidebarState.sessionProtectedFromDelete,
                    sessionPendingCreateGroup: $bindableSidebarState.sessionPendingCreateGroup,
                    newCustomGroupNameDraft: $bindableSidebarState.newCustomGroupNameDraft,
                    sessionPendingRename: $bindableSidebarState.sessionPendingRename,
                    sessionRenameDraft: $bindableSidebarState.sessionRenameDraft
                )
            }
    }
}
