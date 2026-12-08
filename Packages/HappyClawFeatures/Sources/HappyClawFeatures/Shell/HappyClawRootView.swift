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
        HappyClawThemeContainer(preferences: store.appearance) {
            RootContentContainer()
                .environment(store)
        }
    }
}

private struct RootContentContainer: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var sceneSession: SceneSession?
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

            if let toast = store.platformToast {
                HCToastCapsule(
                    message: toast,
                    style: toast.contains("失败") || toast.contains("错误") ? .error : .success,
                    onDismiss: { store.platformToast = nil }
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(100)
            }
        }
        .hcAppLockGate(coordinator: appLock)
        .onChange(of: appLock.isLocked, initial: true) { _, locked in
            if locked {
                store.dismissTransientOverlaysForAppLock()
            }
        }
        .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: store.platformToast)
        .confirmationDialog("清空当前会话上下文？", isPresented: Binding(
            get: { store.contextResetTarget != nil },
            set: { if !$0 { store.contextResetTarget = nil } }
        ), titleVisibility: .visible) {
            Button("删除当前会话消息并清空上下文", role: .destructive) {
                let target = store.contextResetTarget
                store.contextResetTarget = nil
                if let target { Task { await store.clearActiveHistory(sessionKey: target) } }
            }
            Button("取消", role: .cancel) { store.contextResetTarget = nil }
        } message: {
            Text("会删除当前会话消息并清空模型上下文。工作区文件和持久记忆会保留。")
        }
        .sheet(
            isPresented: Binding(get: { store.commandPalettePresented }, set: { store.commandPalettePresented = $0 }),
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
            get: { store.showCreateWorkspace ? true : nil },
            set: { store.showCreateWorkspace = $0 ?? false }
        )) { _ in .newWorkspace }
        .sheet(isPresented: Binding(get: { store.newSessionWorkspaceJid != nil }, set: { if !$0 { store.newSessionWorkspaceJid = nil } })) {
            if let jid = store.newSessionWorkspaceJid { SessionCreationSheet(workspaceJid: jid).id(jid) }
        }
        .openWebRoute(on: Binding(get: { store.profileBindingWorkspaceJid }, set: { store.profileBindingWorkspaceJid = $0 })) { jid in
            store.workspaces.first { $0.jid == jid }.map { HCWebRoute.workspaceSettings(folder: $0.folder) } ?? .home
        }
        .openWebRoute(on: Binding(get: { store.imBindingTarget }, set: { store.imBindingTarget = $0 })) { _ in .imBindings }
        .task(id: store.systemSnapshot) {
            let scope = store.taskScope
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard scope.isActive else { return }
            await sceneSession?.seedSelectionIfNeeded()
            guard scope.isActive else { return }
            store.publishSystemSnapshot()
        }
        .task(id: store.connectionState) {
            await sceneSession?.seedSelectionIfNeeded()
            await store.consumePendingSystemRoute()
        }
        .onChange(of: store.activeSessionKey, initial: true) { _, _ in
            sceneSession?.syncVisibleSelection(
                workspaceJid: store.selectedWorkspaceJid,
                sessionId: store.selectedSessionId
            )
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
            Button("连接") {
                HCHaptics.medium()
                Task { await store.redeemPairingLink(confirmation.link) }
            }
            Button("取消", role: .cancel) {
                store.pendingPairConfirmation = nil
            }
        } message: { confirmation in
            Text(confirmation.message)
        }
        .onChange(of: store.pendingInboxCount) { _, count in store.updateLocalBadge(count: count) }
    }
}

/// Native adaptive TabView shell.
/// Lets iOS 26 / iOS 27.1 natively render Liquid Glass bottom tabs on compact iPhone,
/// relocate to a vertical side bar on outer landscape displays (e.g. iPhone Duo 5.4"),
/// and adapt to top/sidebar navigation on unfolded regular-width displays (e.g. iPhone Duo 7.6" / iPad).
private struct MainShellView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    var body: some View {
        @Bindable var bindableStore = store

        TabView(selection: $bindableStore.selectedTab) {
            Tab(AppTab.chat.title, systemImage: AppTab.chat.systemImage, value: AppTab.chat) {
                ChatWorkbenchView()
            }
            Tab(AppTab.agents.title, systemImage: AppTab.agents.systemImage, value: AppTab.agents) {
                AgentsFeatureView()
            }
            Tab(AppTab.automations.title, systemImage: AppTab.automations.systemImage, value: AppTab.automations) {
                AutomationsFeatureView()
            }
            Tab(AppTab.platform.title, systemImage: AppTab.platform.systemImage, value: AppTab.platform) {
                PlatformHubView()
            }
        }
        .tabViewStyle(.sidebarAdaptable)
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
                        Text(store.wsConnected ? "实时在线" : "重连中")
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
                if let wsJid = store.selectedWorkspaceJid ?? store.workspaces.first?.jid {
                    store.newSessionWorkspaceJid = wsJid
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
        .tint(palette.accent)
        .onChange(of: store.selectedTab) { _, newTab in
            if newTab == .workspaces {
                store.selectedTab = .chat
            }
            HCHaptics.light()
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

    var body: some View {
        @Bindable var bindableStore = store

        Group {
            if isCompactPhone {
                NavigationStack(path: $compactPath) {
                    WorkspaceSessionSidebarView(
                        preferredCompactColumn: $preferredCompactColumn,
                        onOpenCompactSession: { wsJid, sid in
                            // Select before pushing: the chat's first frame (and the push transition)
                            // must already show this session, not the previous one or nothing.
                            store.beginSelectingSession(workspaceJid: wsJid, sessionId: sid)
                            let target = CompactChatRoute.session(.init(workspaceJid: wsJid, sessionId: sid))
                            if compactPath.last != target {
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
                                    if store.selectedWorkspaceJid != key.workspaceJid || store.selectedSessionId != key.sessionId {
                                        await store.selectSession(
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
                .sheet(isPresented: $bindableStore.inspectorPresented) {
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
                    .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
                } detail: {
                    ChatFeatureView()
                        .inspector(isPresented: $bindableStore.inspectorPresented) {
                            if store.inspectorPresented {
                                SessionInspectorView()
                                    .inspectorColumnWidth(min: 260, ideal: 300, max: 360)
                            }
                        }
                }
                .navigationSplitViewStyle(.balanced)
                .sheet(isPresented: $bindableStore.chatInboxPresented) {
                    NavigationStack {
                        PendingInboxView()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("完成") { store.chatInboxPresented = false }
                                        .accessibilityIdentifier("chat-inbox-close")
                                }
                            }
                    }
                }
            }
        }
        .onAppear {
            seedInitialCompactRouteIfNeeded()
            consumePendingOpenChatDetail()
            if isCompactPhone, store.chatInboxPresented {
                compactPath = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: true)
            }
        }
        .onChange(of: store.selectedSessionId) { _, _ in
            seedInitialCompactRouteIfNeeded()
        }
        .onChange(of: store.chatInboxPresented) { _, presented in
            guard isCompactPhone else { return }
            let next = HCAdaptiveNavigationPolicy.compactChatPath(compactPath, inboxPresented: presented)
            if next != compactPath { compactPath = next }
        }
        .onChange(of: compactPath) { _, path in
            // 用户从收件箱返回（系统返回按钮或侧滑）时同步收起状态。
            if isCompactPhone, store.chatInboxPresented, !path.contains(.inbox) {
                store.chatInboxPresented = false
            }
        }
        .onChange(of: store.openChatDetailTrigger) { _, _ in
            consumePendingOpenChatDetail()
        }
        .onChange(of: store.selectedTab) { _, newTab in
            if newTab == .chat {
                consumePendingOpenChatDetail()
            }
        }
        #if os(iOS)
        .onChange(of: horizontalSizeClass) { oldSizeClass, newSizeClass in
            // iPhone Duo fold/unfold continuity via unit-tested pure policy.
            if newSizeClass == .compact && store.inspectorPresented {
                store.inspectorPresented = false
            }
            let activeRoute: HCAdaptiveNavigationPolicy.ChatRouteKey? = {
                guard let ws = store.selectedWorkspaceJid, let sid = store.selectedSessionId else { return nil }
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
                inboxPresented: newSizeClass == .compact && store.chatInboxPresented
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
                store.inspectorPresented = true
            }
        }
    }

    private func seedInitialCompactRouteIfNeeded() {
        guard isCompactPhone, !didSeedInitialCompactRoute else { return }
        guard let wsJid = store.selectedWorkspaceJid, let sid = store.selectedSessionId else { return }
        didSeedInitialCompactRoute = true
        if compactPath.isEmpty {
            compactPath = [.session(.init(workspaceJid: wsJid, sessionId: sid))]
        }
    }

    private func pushActiveSessionInCompact() {
        guard isCompactPhone,
              let wsJid = store.selectedWorkspaceJid,
              let sid = store.selectedSessionId else { return }
        didSeedInitialCompactRoute = true
        let route = CompactChatRoute.session(.init(workspaceJid: wsJid, sessionId: sid))
        if compactPath.last != route {
            compactPath = [route]
        }
    }

    private func consumePendingOpenChatDetail() {
        guard store.pendingOpenChatDetail else { return }
        store.pendingOpenChatDetail = false
        preferredCompactColumn = .detail
        pushActiveSessionInCompact()
    }
}
