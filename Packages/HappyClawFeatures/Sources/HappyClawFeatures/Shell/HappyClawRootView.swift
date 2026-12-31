import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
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
                #if os(macOS)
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

/// Window shell: the system TabView (Liquid Glass bottom tabs) in a compact-width window, the
/// section shell (one `NavigationSplitView`, section switcher in the sidebar footer) in a
/// regular-width one. See `HCShellChromePolicy` for why the iPad does not use the
/// sidebar-adaptable tab bar on top of the split view.
private struct MainShellView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette

    @State private var posture: HCDuoWindowPosture = .compact
    @State private var wideWindowConflict = false
    @State private var sidebarWidth = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: HCiPadOnMacChromePolicy.isActive)
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    // Measure outside the tabs and ignore the keyboard only on the measuring layer.
    // Otherwise focusing the composer could change the apparent window orientation.
    private var windowObserver: some View {
        let regular = horizontalSizeClass == .regular
        let previous = posture
        let hadConflict = wideWindowConflict
        return Color.clear
            .onGeometryChange(for: HCDuoWindowPosture.self) { proxy in
                HCDuoAdaptiveLayoutPolicy.quantizedPosture(
                    size: proxy.size, isRegularWidth: regular, previous: previous
                )
            } action: { posture = $0 }
            .onGeometryChange(for: Bool.self) { proxy in
                regular && HCDuoAdaptiveLayoutPolicy.wideWindowConflict(
                    size: proxy.size, previous: hadConflict
                )
            } action: { wideWindowConflict = $0 }
            .onGeometryChange(for: HCShellChromePolicy.ColumnWidth.self) { proxy in
                HCShellChromePolicy.sidebarColumnWidth(
                    isiPadOnMac: HCiPadOnMacChromePolicy.isActive,
                    containerWidth: proxy.size.width
                )
            } action: { sidebarWidth = $0 }
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
    #endif

    var body: some View {
        HCSectionShell(content: tabContent, fallback: tabView)
            .tint(palette.accent)
            #if canImport(UIKit)
            .background { windowObserver }
            #endif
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

    private func tabContent(_ tab: AppTab) -> AnyView {
        // Erase the top-level section type at the tab stage boundary so unoptimized Debug builds
        // do not stack-allocate all four section view hierarchies on one main-thread frame.
        switch tab {
        case .chat, .workspaces:
            AnyView(ChatWorkbenchView(posture: posture, wideWindowConflict: wideWindowConflict, sidebarWidth: sidebarWidth))
        case .agents: AnyView(AgentsFeatureView())
        case .automations: AnyView(AutomationsFeatureView())
        case .platform: AnyView(PlatformHubView())
        }
    }

    private func tabView() -> some View {
        @Bindable var bindableScene = scene

        return TabView(selection: $bindableScene.selectedTab) {
            ForEach(HCShellChromePolicy.sectionTabs) { tab in
                Tab(tab.title, systemImage: tab.systemImage, value: tab) { tabContent(tab) }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .hcTabBarMinimizesOnScrollDown()
    }
}

private typealias CompactChatRoute = HCAdaptiveNavigationPolicy.CompactChatStackRoute

/// Adaptive Chat workbench:
/// - Compact width (iPhone / folded Duo 5.4"): uses native `NavigationStack` + `.navigationDestination`
///   with `.toolbar(.hidden, for: .tabBar)` so pushing a conversation hides the bottom tab bar cleanly
///   and popping back restores it reliably with zero `UISplitViewController` compact-mode instability.
/// - Regular width (iPad / unfolded Duo 7.6" / macOS): uses native `NavigationSplitView` + trailing Inspector.
private struct ChatWorkbenchView: View {
    let posture: HCDuoWindowPosture
    let wideWindowConflict: Bool
    let sidebarWidth: HCShellChromePolicy.ColumnWidth

    private var activeRoute: HCAdaptiveNavigationPolicy.ChatRouteKey? {
        guard let ws = scene.selectedWorkspaceJid, let sid = scene.selectedSessionId else { return nil }
        return .init(workspaceJid: ws, sessionId: sid)
    }

    private var splitContext: HCDuoAdaptiveLayoutPolicy.SplitContext {
        .init(posture: posture, selection: activeRoute)
    }

    private var hidesTabBar: Bool {
        HCDuoAdaptiveLayoutPolicy.hidesBottomTabBarInChat(
            posture: posture, hasActiveSession: activeRoute != nil, wideWindowConflict: wideWindowConflict
        )
    }

    @Environment(AppEnvironment.self) private var environment
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var preferredCompactColumn: NavigationSplitViewColumn = .detail
    @State private var compactPath: [CompactChatRoute] = []
    @State private var didSeedInitialCompactRoute = false
    @State private var liveDragSidebarWidth: CGFloat? = nil
    @State private var isCollapsedToIconRail = false
    /// Launch arguments apply once per process: the section shell remounts this view on every
    /// switch back to 对话.
    @MainActor private static var didApplyLaunchArgs = false

    private var isRegularWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .regular
        #else
        true
        #endif
    }

    private var trailingActionRailEdge: HorizontalEdge? {
        HCDuoAdaptiveLayoutPolicy.trailingActionRailEdge(
            enabledInPreferences: environment.preferences.appearance.duoTrailingActionRail,
            posture: posture,
            toolbarVerticalEdge: toolbarVerticalEdge,
            isMac: HCPlatform.isMac
        )
    }

    private var showsTrailingActionRail: Bool {
        trailingActionRailEdge != nil
    }

    private var persistedRegularSidebarWidth: Double? {
        environment.preferences.appearance.regularSidebarWidth
    }

    private var activeSidebarWidth: CGFloat {
        if let liveDragSidebarWidth {
            return liveDragSidebarWidth
        }
        return HCDuoAdaptiveLayoutPolicy.resolvedDraggableSidebarWidth(
            savedWidth: persistedRegularSidebarWidth,
            fallback: sidebarWidth.ideal
        )
    }

    private var effectiveSplitColumnWidth: HCShellChromePolicy.ColumnWidth {
        if let liveDragSidebarWidth {
            return .init(min: liveDragSidebarWidth, ideal: liveDragSidebarWidth, max: liveDragSidebarWidth)
        }
        if let saved = persistedRegularSidebarWidth {
            let clamped = HCDuoAdaptiveLayoutPolicy.clampedDraggableSidebarWidth(CGFloat(saved))
            return .init(min: clamped, ideal: clamped, max: clamped)
        }
        return sidebarWidth
    }

    private var isSidebarColumnCurrentlyVisible: Bool {
        isRegularWidth && !isCollapsedToIconRail && scene.chatSplitVisibility != .detailOnly
    }

    private var targetNewSessionWorkspaceJid: String? {
        HCDuoAdaptiveLayoutPolicy.resolvedRailNewSessionWorkspaceJid(
            feedTargetWorkspaceJid: scene.conversationFeedModel?.activeTargetWorkspace?.jid,
            sceneSelectedWorkspaceJid: scene.selectedWorkspace?.jid,
            storeSelectedWorkspaceJid: store.selectedWorkspace?.jid,
            firstWorkspaceJid: store.workspaces.first?.jid
        )
    }

    private var canCreateSessionFromRail: Bool {
        !store.isCreatingSession && targetNewSessionWorkspaceJid != nil
    }

    private func triggerNewSessionFromRail() {
        guard canCreateSessionFromRail, let jid = targetNewSessionWorkspaceJid else { return }
        scene.newSessionWorkspaceJid = jid
    }

    private func triggerSearchFromRail() {
        scene.commandPaletteSearchOnly = true
        scene.commandPalettePresented = true
    }

    /// Regular width: `HCSectionShell` replaces the TabView, so the chat sidebar footer carries
    /// the section switcher.
    private var usesSectionShell: Bool {
        HCShellChromePolicy.usesSectionShell(isRegularWidth: isRegularWidth)
    }

    var body: some View {
        @Bindable var bindableScene = scene

        Group {
            if !isRegularWidth {
                NavigationStack(path: $compactPath) {
                    WorkspaceSessionSidebarView(
                        preferredCompactColumn: $preferredCompactColumn,
                        onOpenCompactSession: { wsJid, sid in
                            // Select before pushing: the chat's first frame (and the push transition)
                            // must already show this session, not the previous one or nothing.
                            let target = CompactChatRoute.session(.init(workspaceJid: wsJid, sessionId: sid))
                            let willPushDetail = compactPath.last != target
                            scene.openCompactSessionFromUserAction(
                                workspaceJid: wsJid,
                                sessionId: sid,
                                willPushNavigationDetail: willPushDetail
                            )
                            if willPushDetail {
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
                    }
                }
                .sheet(isPresented: $bindableScene.inspectorPresented) {
                    SessionInspectorView()
                }
            } else {
                HStack(spacing: 0) {
                    if isCollapsedToIconRail {
                        DuoCollapsedIconRail(
                            showsTrailingActionRail: showsTrailingActionRail,
                            canCreateSession: canCreateSessionFromRail,
                            onExpandSidebar: {
                                withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                                    isCollapsedToIconRail = false
                                    scene.chatSplitVisibility = .all
                                }
                            },
                            onNewChat: triggerNewSessionFromRail,
                            onOpenSearch: triggerSearchFromRail
                        )
                    }

                    NavigationSplitView(
                        columnVisibility: $bindableScene.chatSplitVisibility,
                        preferredCompactColumn: $preferredCompactColumn
                    ) {
                        WorkspaceSessionSidebarView(
                            preferredCompactColumn: $preferredCompactColumn,
                            onOpenCompactSession: nil
                        )
                        .environment(\.hcIsSidebarVisible, isSidebarColumnCurrentlyVisible)
                        .environment(\.hcDuoTrailingActionRailShown, showsTrailingActionRail)
                        .hcSafeAreaBar(edge: .bottom, spacing: 0) {
                            if HCShellChromePolicy.showsSidebarSectionBar(
                                usesSectionShell: usesSectionShell,
                                hidesChatTabBar: hidesTabBar
                            ) {
                                HCSectionBar(
                                    omitsPlatform: HCDuoAdaptiveLayoutPolicy.omitsPlatformTabFromSidebarChrome(
                                        showsTrailingActionRail: showsTrailingActionRail
                                    )
                                )
                            }
                        }
                        .overlay(alignment: .trailing) {
                            DuoSplitDividerHandle(
                                currentWidth: activeSidebarWidth,
                                onDragChanged: { evaluation in
                                    liveDragSidebarWidth = evaluation.previewWidth
                                },
                                onCommitWidth: { width in
                                    liveDragSidebarWidth = nil
                                    environment.preferences.appearance.regularSidebarWidth = Double(width)
                                },
                                onCollapse: {
                                    liveDragSidebarWidth = nil
                                    withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                                        isCollapsedToIconRail = true
                                        scene.chatSplitVisibility = .detailOnly
                                    }
                                }
                            )
                        }
                        .navigationSplitViewColumnWidth(
                            min: effectiveSplitColumnWidth.min,
                            ideal: effectiveSplitColumnWidth.ideal,
                            max: effectiveSplitColumnWidth.max
                        )
                    } detail: {
                        ChatFeatureView()
                            .inspector(isPresented: $bindableScene.inspectorPresented) {
                                if scene.inspectorPresented {
                                    SessionInspectorView()
                                        .inspectorColumnWidth(min: 260, ideal: 300, max: 360)
                                }
                            }
                    }
                    .navigationSplitViewStyle(.balanced)
                }
                .coordinateSpace(.named(DuoSplitSpace.name))
                .overlay(alignment: trailingActionRailEdge == .leading ? .bottomLeading : .bottomTrailing) {
                    if showsTrailingActionRail {
                        DuoTrailingActionRail(
                            pendingInboxCount: store.pendingInboxBadgeCount,
                            canCreateSession: canCreateSessionFromRail,
                            onNewChat: triggerNewSessionFromRail,
                            onSearch: triggerSearchFromRail,
                            onSettings: { scene.selectedTab = .platform }
                        )
                        // Center the 48pt capsule inside the 84pt unfolded Duo landscape system side column
                        // right beneath the clock / battery / vertical toolbar so it never overlaps the composer.
                        .padding(.horizontal, 18)
                        .padding(.bottom, 16)
                        .ignoresSafeArea(.container, edges: trailingActionRailEdge == .leading ? .leading : .trailing)
                    }
                }
                #if canImport(UIKit)
                .toolbar(hidesTabBar ? .hidden : .automatic, for: .tabBar)
                #endif
                .onChange(of: scene.chatSplitVisibility) { _, visibility in
                    if visibility != .detailOnly && isCollapsedToIconRail {
                        isCollapsedToIconRail = false
                    }
                }
                .sheet(isPresented: $bindableScene.chatInboxPresented) {
                    NavigationStack {
                        PendingInboxView()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("完成") { scene.chatInboxPresented = false }
                                        .accessibilityIdentifier("chat-inbox-close")
                                }
                            }
                    }
                }
            }
        }
        .onAppear {
            scene.seedSelectionSynchronouslyIfPossible()
            seedInitialCompactRouteIfNeeded()
            consumePendingOpenChatDetail()
            // Rebuilt after a size-class change (e.g. the Mac window narrowed): the regular
            // inspector column has no compact counterpart, so don't reopen it as a sheet.
            if !isRegularWidth, scene.inspectorPresented { scene.inspectorPresented = false }
            if !isRegularWidth, scene.chatInboxPresented {
                compactPath = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: true)
            }
        }
        .onChange(of: scene.selectedSessionId) { _, _ in
            seedInitialCompactRouteIfNeeded()
        }
        .onChange(of: scene.chatInboxPresented) { _, presented in
            guard !isRegularWidth else { return }
            let next = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: presented)
            if next != compactPath { compactPath = next }
        }
        .onChange(of: compactPath) { _, path in
            // 用户从收件箱返回（系统返回按钮或侧滑）时同步收起状态。
            guard !isRegularWidth else { return }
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
        #if canImport(UIKit)
        // Observe outside the conditional so the previous context survives a fold.
        .onChange(of: splitContext, initial: true) { old, new in
            if isRegularWidth, let update = HCDuoAdaptiveLayoutPolicy.splitVisibilityUpdate(
                from: old, to: new, hasConfiguredVisibility: scene.hasConfiguredChatSplitVisibility
            ) {
                let firstSeed = !scene.hasConfiguredChatSplitVisibility
                scene.hasConfiguredChatSplitVisibility = true
                if firstSeed || scene.chatSplitVisibility != update {
                    scene.chatSplitVisibility = update
                }
            }
        }
        .onChange(of: isRegularWidth) { wasRegular, regular in
            if !regular {
                liveDragSidebarWidth = nil
                isCollapsedToIconRail = false
            }
            let next = HCAdaptiveNavigationPolicy.transitionChatPresentation(
                fromRegular: wasRegular,
                toRegular: regular,
                compactPath: compactPath,
                activeRoute: activeRoute,
                inboxPresented: scene.chatInboxPresented,
                inspectorPresented: scene.inspectorPresented
            )
            if scene.inspectorPresented != next.inspectorPresented {
                scene.inspectorPresented = next.inspectorPresented
            }
            compactPath = next.compactPath
            if !compactPath.isEmpty { didSeedInitialCompactRoute = true }
        }
        #endif
        .task {
            guard !Self.didApplyLaunchArgs else { return }
            Self.didApplyLaunchArgs = true
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--open-chat") {
                preferredCompactColumn = .detail
                pushActiveSessionInCompact()
            }
            if args.contains("--open-inspector") {
                scene.inspectorPresented = true
            }
        }
    }

    private func seedInitialCompactRouteIfNeeded() {
        guard !isRegularWidth, !didSeedInitialCompactRoute else { return }
        guard let wsJid = scene.selectedWorkspaceJid, let sid = scene.selectedSessionId else { return }
        didSeedInitialCompactRoute = true
        if compactPath.isEmpty {
            compactPath = [.session(.init(workspaceJid: wsJid, sessionId: sid))]
        }
    }

    private func pushActiveSessionInCompact() {
        guard !isRegularWidth,
              let wsJid = scene.selectedWorkspaceJid,
              let sid = scene.selectedSessionId else { return }
        didSeedInitialCompactRoute = true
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
