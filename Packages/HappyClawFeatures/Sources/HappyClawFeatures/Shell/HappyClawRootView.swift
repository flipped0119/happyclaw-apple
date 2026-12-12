import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Top-level root view of the HappyClaw iOS 26 Liquid Glass app.
public struct HappyClawRootView: View {
    private let store: AppStore

    @MainActor
    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        HappyClawThemeContainer(preferences: store.sharedData.preferences.appearance) {
            RootContentContainer()
                .environment(store)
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
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var toolbarVerticalEdge: HorizontalEdge? = nil
    @State private var pendingPaletteAction: (@MainActor () -> Void)? = nil
    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }

    var body: some View {
        ZStack(alignment: .top) {
            palette.canvas.ignoresSafeArea()

            Group {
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
                    .ignoresSafeArea(.container)
                case .connected:
                    #if os(macOS)
                    MacTelegramShellView()
                    #else
                    MainShellView()
                    #endif
                }
            }

            #if !canImport(UIKit)
            if let toast = store.platformToast {
                HCToastCapsule(
                    message: toast,
                    style: toast.contains("失败") || toast.contains("错误") ? .error : .success,
                    onDismiss: { store.platformToast = nil }
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                .zIndex(100)
            }
            #endif
        }
        .hcAppLockGate(coordinator: appLock)
        .onChange(of: appLock.isLocked, initial: true) { _, locked in
            if locked {
                scene.dismissTransientOverlaysForAppLock()
                store.dismissTransientOverlaysForAppLock()
            }
        }
        #if canImport(UIKit)
        // RFC-0003 P1-5: the toast lives in its own pass-through window above sheets.
        .background(HCToastWindowAnchor(toast: store.platformToast, palette: palette) { store.platformToast = nil })
        #else
        .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: store.platformToast)
        #endif
        .confirmationDialog("清空当前会话上下文？", isPresented: Binding(
            get: { scene.contextResetTarget != nil },
            set: { if !$0 { scene.contextResetTarget = nil } }
        ), titleVisibility: .visible) {
            Button("删除当前会话消息并清空上下文", role: .destructive) {
                let target = scene.contextResetTarget
                scene.contextResetTarget = nil
                if let target { Task { await scene.clearActiveHistory(sessionKey: target) } }
            }
            Button("取消", role: .cancel) { scene.contextResetTarget = nil }
        } message: {
            Text("会删除当前会话消息并清空模型上下文。工作区文件和持久记忆会保留。")
        }
        .sheet(
            isPresented: Binding(get: { scene.commandPalettePresented }, set: { scene.commandPalettePresented = $0 }),
            onDismiss: {
                let action = pendingPaletteAction
                pendingPaletteAction = nil
                guard !appLock.isLocked else { return }
                action?()
            }
        ) {
            CommandPaletteView { deferred in
                pendingPaletteAction = deferred
            }
        }
        .openWebRoute(on: Binding(
            get: { scene.showCreateWorkspace ? true : nil },
            set: { scene.showCreateWorkspace = $0 ?? false }
        )) { _ in .newWorkspace }
        .sheet(isPresented: Binding(get: { scene.newSessionWorkspaceJid != nil }, set: { if !$0 { scene.newSessionWorkspaceJid = nil } })) {
            if let jid = scene.newSessionWorkspaceJid { SessionCreationSheet(workspaceJid: jid).id(jid) }
        }
        .openWebRoute(on: Binding(get: { scene.profileBindingWorkspaceJid }, set: { scene.profileBindingWorkspaceJid = $0 })) { jid in
            store.workspaces.first { $0.jid == jid }.map { HCWebRoute.workspaceSettings(folder: $0.folder) } ?? .home
        }
        .openWebRoute(on: Binding(get: { scene.imBindingTarget }, set: { scene.imBindingTarget = $0 })) { _ in .imBindings }
        .background { SceneSelectionSeedObserver() }
        // RFC-0003 P0-1: `systemSnapshot` / `pendingInboxCount` read every reducer, so they change at
        // the 20Hz streaming flush rate. Observe them in a zero-size leaf so only that leaf re-runs,
        // not this root body (and everything it rebuilds).
        .background { HCSystemSnapshotObserver() }
        .task(id: store.connectionState) {
            await store.consumePendingSystemRoute()
            await scene.seedSelectionIfNeeded(respectPendingSystemRoute: true)
        }
        .hcReadsVerticalToolbarEdge($toolbarVerticalEdge)
        .environment(\.hcToolbarVerticalEdge, toolbarVerticalEdge)
        .onOpenURL { url in
            store.handleIncomingURL(url)
        }
        .alert(
            store.pendingPairConfirmation?.title ?? "确认配对？",
            isPresented: Binding(
                get: { store.pendingPairConfirmation != nil },
                set: { if !$0 { store.pendingPairConfirmation = nil } }
            ),
            presenting: store.pendingPairConfirmation
        ) { confirmation in
            if confirmation.canConnect {
                Button(confirmation.confirmTitle, role: confirmation.isDestructive ? .destructive : nil) {
                    HCHaptics.medium()
                    Task { await store.redeemPairingLink(confirmation.link) }
                }
            }
            Button("取消", role: .cancel) {
                store.pendingPairConfirmation = nil
            }
        } message: { confirmation in
            Text(confirmation.message)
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
            .task(id: store.systemSnapshot) {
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

/// Native adaptive TabView shell.
/// Lets iOS 26 / iOS 27.1 natively render Liquid Glass bottom tabs on compact iPhone,
/// relocate to a vertical side bar on outer landscape displays (e.g. iPhone Duo 5.4"),
/// and adapt to top/sidebar navigation on unfolded regular-width displays (e.g. iPhone Duo 7.6" / iPad).
private struct MainShellView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette

    var body: some View {
        IPadOnMacSectionShell(content: tabContent, fallback: tabView)
            .tint(palette.accent)
            .onChange(of: scene.selectedTab) { _, newTab in
                if newTab == .workspaces {
                    scene.selectedTab = .chat
                    return  // the redirect fires this handler again; buzz once
                }
                HCHaptics.light()
            }
    }

    @ViewBuilder private func tabContent(_ tab: AppTab) -> some View {
        switch tab {
        case .chat, .workspaces: ChatWorkbenchView()
        case .agents: AgentsFeatureView()
        case .automations: AutomationsFeatureView()
        case .platform: PlatformHubView()
        }
    }

    private func tabView() -> some View {
        @Bindable var bindableScene = scene

        return TabView(selection: $bindableScene.selectedTab) {
            ForEach(HCiPadOnMacChromePolicy.sectionTabs) { tab in
                Tab(tab.title, systemImage: tab.systemImage, value: tab) { tabContent(tab) }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .hcTabBarMinimizesOnScrollDown()
        .tabViewSidebarHeader {
            HStack(spacing: 10) {
                HCBrandMark(size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("HappyClaw")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(palette.textPrimary)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(store.wsConnected ? palette.success : palette.warning)
                            .frame(width: 6, height: 6)
                        Text(store.wsConnected ? "已连接" : "重连中")
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                    }
                }
                Spacer(minLength: 4)
            }
            .padding(.vertical, 4)
        }
        .tabViewSidebarFooter {
            Button {
                HCHaptics.light()
                if let wsJid = scene.selectedWorkspaceJid ?? store.workspaces.first?.jid {
                    scene.newSessionWorkspaceJid = wsJid
                }
            } label: {
                Label("新建对话", systemImage: "square.and.pencil")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .tint(palette.accent)
            .disabled(store.isCreatingSession || store.workspaces.isEmpty)
        }
    }
}

private typealias CompactChatRoute = HCAdaptiveNavigationPolicy.CompactChatStackRoute

/// Adaptive Chat workbench:
/// - Compact width (iPhone / folded Duo 5.4"): uses native `NavigationStack` + `.navigationDestination`
///   with `.toolbar(.hidden, for: .tabBar)` so pushing a conversation hides the bottom tab bar cleanly
///   and popping back restores it reliably with zero `UISplitViewController` compact-mode instability.
/// - Regular width (iPad / unfolded Duo 7.6" / macOS): uses native `NavigationSplitView` + trailing Inspector.
private struct ChatWorkbenchView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var splitVisibility: NavigationSplitViewVisibility = .automatic
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .detail
    @State private var compactPath: [CompactChatRoute] = []
    @State private var didSeedInitialCompactRoute = false
    @State private var didApplyLaunchArgs = false

    private var isCompactPhone: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    /// iPad build on a Mac: `IPadOnMacSectionShell` replaces the TabView, so the chat sidebar
    /// footer carries the section switcher.
    private var usesSectionShell: Bool {
        HCiPadOnMacChromePolicy.usesSectionShell(
            isActive: HCiPadOnMacChromePolicy.isActive,
            isRegularWidth: !isCompactPhone
        )
    }

    private var sidebarWidth: HCiPadOnMacChromePolicy.ColumnWidth {
        HCiPadOnMacChromePolicy.sidebarColumnWidth(isActive: HCiPadOnMacChromePolicy.isActive)
    }

    var body: some View {
        @Bindable var bindableScene = scene

        Group {
            if isCompactPhone {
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
                                #if os(iOS)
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
                                #if os(iOS)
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
                NavigationSplitView(
                    columnVisibility: $splitVisibility,
                    preferredCompactColumn: $preferredCompactColumn
                ) {
                    WorkspaceSessionSidebarView(
                        preferredCompactColumn: $preferredCompactColumn,
                        onOpenCompactSession: nil
                    )
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if usesSectionShell { IPadOnMacSectionBar() }
                    }
                    .navigationSplitViewColumnWidth(
                        min: sidebarWidth.min, ideal: sidebarWidth.ideal, max: sidebarWidth.max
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
            if isCompactPhone, scene.inspectorPresented { scene.inspectorPresented = false }
            if isCompactPhone, scene.chatInboxPresented {
                compactPath = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: true)
            }
        }
        .onChange(of: scene.selectedSessionId) { _, _ in
            seedInitialCompactRouteIfNeeded()
        }
        .onChange(of: scene.chatInboxPresented) { _, presented in
            guard isCompactPhone else { return }
            let next = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: presented)
            if next != compactPath { compactPath = next }
        }
        .onChange(of: compactPath) { _, path in
            // 用户从收件箱返回（系统返回按钮或侧滑）时同步收起状态。
            guard isCompactPhone else { return }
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
        #if os(iOS)
        .onChange(of: horizontalSizeClass) { oldSizeClass, newSizeClass in
            // iPhone Duo fold/unfold continuity via unit-tested pure policy.
            if newSizeClass == .compact && scene.inspectorPresented {
                scene.inspectorPresented = false
            }
            let activeRoute: HCAdaptiveNavigationPolicy.ChatRouteKey? = {
                guard let ws = scene.selectedWorkspaceJid, let sid = scene.selectedSessionId else { return nil }
                return .init(workspaceJid: ws, sessionId: sid)
            }()
            let currentKeys = HCAdaptiveNavigationPolicy.sessionRoutes(in: compactPath)
            let nextKeys = HCAdaptiveNavigationPolicy.transitionCompactChatPath(
                fromRegular: oldSizeClass == .regular,
                toRegular: newSizeClass == .regular,
                currentPath: currentKeys,
                activeRoute: activeRoute
            )
            // 宽屏的收件箱是 sheet；切回窄屏时把它改成栈内页面，保持打开状态。
            compactPath = HCAdaptiveNavigationPolicy.compactChatPath(
                nextKeys.map { CompactChatRoute.session($0) },
                inboxPresented: newSizeClass == .compact && scene.chatInboxPresented
            )
            if !compactPath.isEmpty {
                didSeedInitialCompactRoute = true
            }
        }
        #endif
        .task {
            guard !didApplyLaunchArgs else { return }
            didApplyLaunchArgs = true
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
        guard isCompactPhone, !didSeedInitialCompactRoute else { return }
        guard let wsJid = scene.selectedWorkspaceJid, let sid = scene.selectedSessionId else { return }
        didSeedInitialCompactRoute = true
        if compactPath.isEmpty {
            compactPath = [.session(.init(workspaceJid: wsJid, sessionId: sid))]
        }
    }

    private func pushActiveSessionInCompact() {
        guard isCompactPhone,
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
