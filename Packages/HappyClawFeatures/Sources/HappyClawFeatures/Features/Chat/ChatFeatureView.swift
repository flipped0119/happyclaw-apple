import SwiftUI
#if os(iOS)
import UIKit
#endif
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct ChatFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private struct ScrollBottomBucket: Equatable {
        let isWithinReArm: Bool
        let isFarFromBottom: Bool
        let isStranded: Bool
    }

    /// The visible slice of the viewport in content coordinates, rounded to whole points so the
    /// scroll-geometry action only fires when it actually moves.
    private struct VisibleBand: Equatable {
        let top: Int
        let bottom: Int
        let contentHeight: Int
    }

    /// Holds the live `ScrollViewProxy` keyed by scroll-surface identity (`"\(sessionKey)#\(generation)"`).
    /// Kept in a plain reference box (like `scrollActivity` and `visibleRowTracker`) and updated
    /// strictly from `.onAppear`/`.onDisappear` lifecycle hooks — never from view-body evaluation.
    @MainActor
    private final class ScrollProxyBox {
        private var binding = HCScrollSurfaceProxyBinding<ScrollViewProxy>()

        func bind(_ proxy: ScrollViewProxy, forSurface surfaceID: String) {
            binding.bind(proxy, forSurface: surfaceID)
        }

        func unbind(surface surfaceID: String) {
            binding.unbind(surface: surfaceID)
        }

        func invalidateIfStale(currentSurface surfaceID: String) {
            binding.invalidateIfStale(currentSurface: surfaceID)
        }

        func proxy(forSurface surfaceID: String) -> ScrollViewProxy? {
            binding.proxy(forSurface: surfaceID)
        }
    }

    private enum PendingSurfaceMountPlacement {
        case bottom
        case initialPlacement
    }

    @Namespace private var floatingGlassNS
    @State private var todosExpanded = false
    @State private var isNearBottom = true
    /// Scroll phase is only consulted from callbacks, never rendered. Keeping it in a plain
    /// reference box stops every drag start/end from re-evaluating the whole chat body.
    @State private var scrollActivity = HCScrollActivity()
    @State private var scrollProxyBox = ScrollProxyBox()
    @State private var pendingSurfaceMountPlacement: PendingSurfaceMountPlacement?
    @State private var repinTask: Task<Void, Never>?
    @State private var scrollFollowLatch = HCChatScrollPolicy.FollowLatch()
    @State private var isFarFromBottom = false
    /// Whether the viewport sits within the re-arm distance of the bottom (last geometry bucket).
    @State private var isWithinReArmOfBottom = true
    /// The placement still landing (newest message or a remembered reading position) and the
    /// session the scroll state was set up for. See `HCChatPlacementRuns`.
    @State private var placement = HCChatPlacementRuns()
    /// A programmatic jump into the history (in-chat search) is in flight; re-pinning to the
    /// bottom must not undo it while its animated geometry settles.
    @State private var isProgrammaticJump = false
    @State private var programmaticJumpTask: Task<Void, Never>?
    @State private var hasUnseenBottomContent = false
    @State private var unseenBottomMessageCount = 0
    @State private var lastSeenTailMessageId: String?
    @State private var lastAutoPaginatedOldestId: String?
    @State private var scrollActionCount = 0
    @State private var isSearchBarVisible = false
    @State private var inChatSearchQuery = ""
    @State private var cachedSearchMatchIds: [String] = []
    @State private var activeSearchMatchIndex = 0
    @State private var isHardwareOrSoftwareKeyboardShown = false
    @State private var pendingFollowScrollTask: Task<Void, Never>?
    @State private var hasSettledInitialSessionScroll = false
    /// Set while a remembered reading position is being restored. The list starts at its
    /// bottom (`defaultScrollAnchor`) before `scrollTo` lands, and that transient bottom
    /// geometry must not re-arm following, or the restore is undone by the next re-pin.
    private var isRestoringAnchor: Bool { placement.isRestoringAnchor }
    @State private var foregroundRecoveryState = HCChatForegroundRecoveryState()
    /// Arbitrates foreground verification vs. stranded-viewport recovery and enforces a shared
    /// consecutive rebuild cap so only one recovery path owns the scroll surface at a time.
    @State private var surfaceRecovery = HCChatSurfaceRecoveryArbitrator()
    /// Bumped after a real background→foreground / App Lock recovery so the message `ScrollView`
    /// is rebuilt instead of resuming a stale `contentOffset`.
    @State private var scrollSurfaceGeneration = 0
    /// Verifies that a non-following reader's viewport still has visible rows after returning
    /// from background / App Lock; rebuilds and re-anchors only if the viewport came back blank.
    @State private var foregroundVerificationTask: Task<Void, Never>?
    @State private var visibleRowTracker = ChatVisibleRowTracker()
    @FocusState private var isComposerFocused: Bool
    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }
    @FocusState private var isSearchFieldFocused: Bool

    private func recomputeSearchMatches() -> [String] {
        let q = inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            cachedSearchMatchIds = []
            return []
        }
        let ids = store.activeMessages.compactMap { msg in
            msg.content.lowercased().contains(q) ? msg.id : nil
        }
        cachedSearchMatchIds = ids
        return ids
    }

    private let bottomAnchorID = "chat-bottom-anchor"
    /// Coordinate space of the scroll content, shared by the row extents and the visible band.
    nonisolated private static let contentSpace = "chat-scroll-content"

    private func toggleInspector() {
        HCHaptics.light()
        if !store.inspectorPresented { HCInteractionTiming.begin(.inspectorOpen) }
        store.inspectorPresented.toggle()
    }

    private var isKeyboardActive: Bool {
        isComposerFocused || isHardwareOrSoftwareKeyboardShown
    }

    private var composerHorizontalPadding: CGFloat {
        #if os(iOS)
        return HCComposerLayoutPolicy.composerHorizontalPadding(
            isRegularWidth: horizontalSizeClass == .regular,
            hasVerticalSideToolbar: toolbarVerticalEdge != nil
        )
        #else
        return HCComposerLayoutPolicy.composerHorizontalPadding(
            isRegularWidth: true,
            hasVerticalSideToolbar: false
        )
        #endif
    }

    private var horizontalPadding: CGFloat {
        #if os(iOS)
        if horizontalSizeClass == .regular { return 24 }
        // On iPhone Duo's 5.4" outer display with a vertical side toolbar, tighten side margins slightly.
        return toolbarVerticalEdge != nil ? 10 : 14
        #else
        return 24
        #endif
    }

    private var shouldShowJumpToBottomButton: Bool {
        HCChatScrollPolicy.showsJumpToBottomButton(
            hasContent: !store.activeMessages.isEmpty || store.activeReducer.shouldDisplayLiveTurn,
            isFarFromBottom: isFarFromBottom,
            isFollowingBottom: scrollFollowLatch.isFollowing,
            isSettlingBottom: placement.isSettlingBottom || pendingSurfaceMountPlacement == .bottom
        )
    }

    private var chatLayoutContent: some View {
        VStack(spacing: 0) {
            if !store.wsConnected && !store.isDemoMode {
                Button { Task { await store.reconnectChat() } } label: {
                    Label("正在重新连接… 点此立即重连", systemImage: "wifi.exclamationmark")
                        .font(.caption).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain).foregroundStyle(palette.warning)
            }
            if let key = store.activeSessionKey, let wait = store.usageLimitWaits[key], let at = wait.resumeAt {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Label(HCUsageWaitText.message(resumeAt: at, now: context.date), systemImage: "hourglass")
                        .font(.caption).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.warning.opacity(0.12))
                }
            }
            if let key = store.activeSessionKey, store.runnerStates[key] == "running", !store.activeReducer.shouldDisplayLiveTurn {
                HStack(spacing: 10) {
                    Label(store.isActiveSessionStopping ? "正在停止当前会话…" : "智能体正在执行…", systemImage: store.isActiveSessionStopping ? "stop.circle" : "play.circle")
                        .font(.caption)
                        .foregroundStyle(store.isActiveSessionStopping ? palette.warning : palette.textSecondary)
                    Spacer(minLength: 4)
                    Button {
                        HCHaptics.medium()
                        Task { await store.stopActiveSession() }
                    } label: {
                        Label(store.isActiveSessionStopping ? "停止中…" : "中断", systemImage: "stop.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(palette.danger)
                    .controlSize(.small)
                    .disabled(store.isActiveSessionStopping)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            if !store.activeTodos.isEmpty {
                DisclosureGroup(isExpanded: $todosExpanded) {
                    ForEach(store.activeTodos) { todo in
                        Label(todo.content, systemImage: todo.status == "completed" ? "checkmark.circle.fill" : (todo.status == "in_progress" ? "clock" : "circle"))
                            .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    }
                } label: {
                    HStack {
                        Text("任务进度 \(store.activeTodos.filter { $0.status == "completed" }.count)/\(store.activeTodos.count)")
                        ProgressView(value: Double(store.activeTodos.filter { $0.status == "completed" }.count), total: Double(store.activeTodos.count)).frame(width: 80)
                    }.font(.caption)
                }.padding(12)
            }
            if isSearchBarVisible {
                inChatSearchBar()
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            chatScrollSurface

            // Multi-task delegated background work items strip above composer
            if !store.activeSessionDelegations.isEmpty || (store.selectedWorkspaceJid.flatMap { store.workItemsErrorByJid[$0] } != nil) {
                DelegatedTasksStripView()
                    .frame(maxWidth: 860)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Composer docked directly in VStack so it tracks UIKit's keyboard safe area
            // frame-by-frame with zero nested GlassEffectContainer offscreen pass overhead.
            GlassChatComposer(
                isComposerFocused: $isComposerFocused,
                isKeyboardActive: isKeyboardActive
            )
            .frame(maxWidth: HCComposerLayoutPolicy.composerMaxWidth)
            .padding(.horizontal, composerHorizontalPadding)
            .padding(.top, 4)
            .padding(.bottom, isKeyboardActive ? 4 : 0)
            .frame(maxWidth: .infinity)
            .background(palette.canvas.ignoresSafeArea(edges: .bottom))
            .animation(.easeOut(duration: 0.2), value: store.activeFollowUps.count)
        }
        .background(palette.canvas.ignoresSafeArea())
        .sensoryFeedback(.impact(weight: .light), trigger: scrollActionCount)
        .onAppear {
            // A view that comes back (navigation pop/push, tab switch) keeps its tracker:
            // drop stale rows/geometry when the scroll surface has not mounted yet.
            if liveScrollProxy == nil {
                visibleRowTracker.reset()
            }
            surfaceRecovery.resetForSessionOrBackground()
            resetScrollStateForSessionSwitch()
            if !store.activeMessages.isEmpty {
                scheduleInitialPlacementWhenMounted()
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .background:
                // Capture the reading position before iOS may reclaim rows or the process:
                // a later cold start reads it back.
                rememberCurrentReadAnchor()
                foregroundVerificationTask?.cancel()
                foregroundVerificationTask = nil
                surfaceRecovery.resetForSessionOrBackground()
                foregroundRecoveryState.didEnterBackground()
            case .inactive:
                foregroundRecoveryState.didBecomeInactive()
            case .active:
                // Only recovers once the scene is both active and unlocked (closes the Face ID
                // race where `isLocked` clears while the scene is still `.inactive` behind the
                // privacy shield window).
                let recovery = foregroundRecoveryState.didBecomeActive(
                    hasMessages: !store.activeMessages.isEmpty,
                    isFollowingBottom: scrollFollowLatch.isFollowing
                )
                applyForegroundRecovery(recovery)
            @unknown default:
                break
            }
        }
        .onChange(of: appLock.isLocked, initial: true) { _, locked in
            let recovery = foregroundRecoveryState.setLocked(
                locked,
                hasMessages: !store.activeMessages.isEmpty,
                isFollowingBottom: scrollFollowLatch.isFollowing
            )
            applyForegroundRecovery(recovery)
        }
        .onChange(of: store.scrollToBottomTrigger) { _, _ in
            // An explicit "take me to the newest message": a restore still landing on the
            // remembered row must not pull the list back up afterwards.
            cancelPendingPlacement()
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
            isNearBottom = true
            isFarFromBottom = false
            hasUnseenBottomContent = false
            unseenBottomMessageCount = 0
            let tailId = store.activeMessages.last?.id
            let behavior = HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: !store.activeMessages.isEmpty,
                hasSettledInitialScroll: hasSettledInitialSessionScroll,
                previousTailId: lastSeenTailMessageId,
                newTailId: tailId
            )
            lastSeenTailMessageId = tailId
            switch behavior {
            case .ignore:
                break
            case .settleWithoutAnimation:
                scheduleBottomSettleWhenMounted()
            case .animateToBottom:
                scrollToBottomWithSettle(animated: true)
            }
        }
        .onChange(of: store.contentPlacementTrigger) { _, _ in
            // The session-change handler owns the first placement of a newly selected
            // session; SwiftUI may call this handler before it in the same update.
            guard placement.acceptsEvents(forActiveSession: store.activeSessionKey) else { return }
            // Messages arrived (cache, network page) or the session was selected. This is not
            // a request to leave the reading position: land the session once, then only keep
            // following the bottom if that is where the user already is.
            switch HCChatScrollPolicy.resolvePlacementRequest(
                hasMessages: !store.activeMessages.isEmpty,
                hasSettledInitialScroll: hasSettledInitialSessionScroll,
                isFollowingBottom: scrollFollowLatch.isFollowing
            ) {
            case .ignore:
                break
            case .applyInitialPlacement:
                lastSeenTailMessageId = store.activeMessages.last?.id
                scheduleInitialPlacementWhenMounted()
            case .followBottom:
                let tailId = store.activeMessages.last?.id
                if tailId != lastSeenTailMessageId {
                    lastSeenTailMessageId = tailId
                    scrollToBottomWithSettle(animated: true)
                }
            }
        }
        .onChange(of: store.activeMessages.last?.id) { oldTailId, newTailId in
            // The session-change handler owns the first placement of a newly selected
            // session; SwiftUI may call this handler before it in the same update.
            guard placement.acceptsEvents(forActiveSession: store.activeSessionKey) else { return }
            guard let newTailId else {
                lastSeenTailMessageId = nil
                return
            }
            let behavior = HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: !store.activeMessages.isEmpty,
                hasSettledInitialScroll: hasSettledInitialSessionScroll,
                previousTailId: oldTailId,
                newTailId: newTailId
            )
            let appended = HCUnseenMessageCounter.appendedCount(
                previousTailId: lastSeenTailMessageId,
                messages: store.activeMessages
            )
            lastSeenTailMessageId = newTailId
            switch behavior {
            case .ignore:
                break
            case .settleWithoutAnimation:
                // Already landed and following the newest message: stay there. Re-applying a
                // remembered anchor here would pull a reader at the bottom back into history.
                let wasSettled = hasSettledInitialSessionScroll
                let wasFollowing = scrollFollowLatch.isFollowing
                scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
                isNearBottom = true
                isFarFromBottom = false
                hasUnseenBottomContent = false
                unseenBottomMessageCount = 0
                switch HCChatScrollPolicy.resolveContentArrivalLanding(
                    hasSettledInitialScroll: wasSettled,
                    isFollowingBottom: wasFollowing
                ) {
                case .stayAtBottom:
                    scheduleBottomSettleWhenMounted()
                case .applyInitialPlacement:
                    scheduleInitialPlacementWhenMounted()
                }
            case .animateToBottom:
                if scrollFollowLatch.isFollowing {
                    scrollToBottomWithSettle(animated: true)
                } else if appended > 0 {
                    hasUnseenBottomContent = true
                    unseenBottomMessageCount += appended
                }
            }
        }
        .onChange(of: store.activeSessionKey) { oldKey, _ in
            // Save against the session being left, before its scroll state is reset:
            // `store.activeMessages` already points at the new one by the time this fires.
            rememberReadAnchor(sessionKey: oldKey, messages: oldKey.map { store.messagesBySessionKey[$0] ?? [] } ?? [])
            foregroundVerificationTask?.cancel()
            foregroundVerificationTask = nil
            surfaceRecovery.resetForSessionOrBackground()
            resetScrollSurfaceIdentity(incrementGeneration: false)
            resetScrollStateForSessionSwitch()
            if !store.activeMessages.isEmpty {
                scheduleInitialPlacementWhenMounted()
            }
            lastAutoPaginatedOldestId = nil
            isSearchBarVisible = false
            inChatSearchQuery = ""
            cachedSearchMatchIds = []
        }
        .onChange(of: store.activeReducer.isStreaming) { _, streaming in
            if streaming && scrollFollowLatch.isFollowing && !scrollActivity.isUserScrolling {
                scrollToBottom(animated: false)
            }
        }
        .onChange(of: store.activeReducer.partialText.count) { _, _ in
            guard store.activeReducer.isStreaming else { return }
            // Native `.defaultScrollAnchor(.bottom, for: .sizeChanges)` keeps the bottom pinned at 120Hz;
            // never fire fighting scroll calls on every token delta. Only mark unread when scrolled up.
            if !scrollFollowLatch.isFollowing {
                hasUnseenBottomContent = true
            }
        }
        .onChange(of: store.activeReducer.steps.count) { _, _ in
            guard store.activeReducer.isStreaming else { return }
            if !scrollFollowLatch.isFollowing {
                hasUnseenBottomContent = true
            }
        }
        .onChange(of: isKeyboardActive) { _, active in
            store.isChatKeyboardActive = active
            guard active && isNearBottom else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                scrollToBottom(animated: true)
            }
        }
        .onChange(of: store.focusComposerTrigger) { _, _ in
            isComposerFocused = true
        }
        .task(id: store.activeSessionKey) {
            if let wsJid = store.selectedWorkspaceJid {
                await store.loadWorkspaceWorkItems(workspaceJid: wsJid, force: true)
            }
        }
        .onChange(of: store.activeMessages.count) { _, _ in
            if let wsJid = store.selectedWorkspaceJid, store.selectedWorkspace?.workMode == "multi" {
                Task { await store.loadWorkspaceWorkItems(workspaceJid: wsJid, force: false) }
            }
        }
        .onDisappear {
            // Leaving the conversation (back to the list, switching tabs) — keep the spot.
            rememberCurrentReadAnchor()
            cancelPendingPlacement()
            store.isChatKeyboardActive = false
        }
    }

    var body: some View {
        chatLayoutContent
        .navigationTitle(store.selectedSession?.name ?? "HappyClaw")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(horizontalSizeClass == .compact ? .hidden : .automatic, for: .tabBar)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            isHardwareOrSoftwareKeyboardShown = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isHardwareOrSoftwareKeyboardShown = false
        }
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    store.showQuickSwitcher = true
                } label: {
                    VStack(spacing: 1) {
                        HStack(spacing: 4) {
                            Text(store.selectedSession?.name ?? "新对话")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.textMuted)
                        }
                        HStack(spacing: 4) {
                            Text(store.selectedWorkspace?.name ?? "HappyClaw")
                                .font(.caption2)
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(1)
                            if !store.wsConnected && !store.isDemoMode {
                                Circle()
                                    .fill(palette.warning)
                                    .frame(width: 5, height: 5)
                                    .accessibilityLabel("重连中")
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换工作区与会话")
                .accessibilityValue(store.wsConnected ? "已连接" : "重连中")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if store.selectedWorkspace != nil {
                    Button {
                        HCHaptics.light()
                        store.showWorkspaceFilesSheet = true
                    } label: {
                        Image(systemName: "folder")
                            .foregroundStyle(palette.textPrimary)
                    }
                    .accessibilityLabel("工作区文件与 Git 变更")
                }

                // 检查器的一键入口：原来只能从「更多」菜单里点，菜单收起动画结束后才开始呈现，
                // 体感就是「点了没反应」。菜单里的入口保留。
                if store.activeSessionKey != nil {
                    ChatInspectorToolbarButton(action: toggleInspector)
                }

                Menu {
                    if let wsJid = store.selectedWorkspaceJid, let session = store.selectedSession {
                        Button {
                            HCHaptics.selection()
                            Task { await store.togglePinSession(workspaceJid: wsJid, session: session) }
                        } label: {
                            Label(
                                session.isPinned ? "取消置顶当前会话" : "置顶当前会话",
                                systemImage: session.isPinned ? "pin.slash" : "pin"
                            )
                        }
                    }

                    Button {
                        HCHaptics.light()
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            isSearchBarVisible.toggle()
                            if isSearchBarVisible {
                                isSearchFieldFocused = true
                            } else {
                                inChatSearchQuery = ""
                            }
                        }
                    } label: {
                        Label("搜索本会话消息", systemImage: "magnifyingglass")
                    }

                    Divider()

                    Button {
                        toggleInspector()
                    } label: {
                        if let usage = store.activeContextUsage, let pct = usage.percentage {
                            Label("会话详情（上下文 \(Int(pct.rounded()))%）", systemImage: "info.circle")
                        } else {
                            Label("会话详情与导出", systemImage: "info.circle")
                        }
                    }

                    Button(role: .destructive) {
                        HCHaptics.medium()
                        Task { await store.clearActiveHistory() }
                    } label: {
                        Label("清空会话上下文", systemImage: "arrow.counterclockwise")
                    }

                    if let ws = store.selectedWorkspace, ws.executionMode != "container", ws.readOnly != true {
                        Button {
                            HCHaptics.light()
                            Task {
                                await store.openWorkspaceDirectoryOnHost(
                                    workspaceJid: ws.jid,
                                    sessionId: store.selectedSessionId
                                )
                            }
                        } label: {
                            Label("在宿主机打开工作目录", systemImage: "arrow.up.forward.app")
                        }
                    }

                    if let wsJid = store.selectedWorkspaceJid {
                        Divider()
                        Button {
                            HCHaptics.light()
                            store.newSessionWorkspaceJid = wsJid
                        } label: {
                            Label("在此工作区新建会话", systemImage: "square.and.pencil")
                        }
                        .disabled(store.isCreatingSession)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(palette.textPrimary)
                }
                .accessibilityLabel("更多会话操作")
            }
        }
        .task { await store.loadChatSkillsIfNeeded() }
        .sheet(item: Binding<WorkspaceGroup?>(
            get: { store.showWorkspaceFilesSheet ? store.selectedWorkspace : nil },
            set: {
                if $0 == nil {
                    store.showWorkspaceFilesSheet = false
                    store.pendingFilesBrowserSubpath = ""
                }
            }
        )) { ws in
            WorkspaceFilesBrowserSheet(
                workspace: ws,
                sessionId: store.selectedSessionId,
                initialSubpath: store.pendingFilesBrowserSubpath
            )
        }
        .sheet(isPresented: Binding(
            get: { store.showQuickSwitcher },
            set: { store.showQuickSwitcher = $0 }
        ), onDismiss: {
            if let jid = store.deferredSessionCreationWorkspaceJid {
                store.deferredSessionCreationWorkspaceJid = nil
                store.newSessionWorkspaceJid = jid
            }
        }) {
            QuickWorkspaceSwitcherSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 440, idealHeight: 560)
        }
    }

    private var currentScrollSurfaceID: String {
        "\(store.activeSessionKey ?? "no-session")#\(scrollSurfaceGeneration)"
    }

    private var liveScrollProxy: ScrollViewProxy? {
        scrollProxyBox.proxy(forSurface: currentScrollSurfaceID)
    }

    private var chatScrollSurface: some View {
        let surfaceID = currentScrollSurfaceID
        return ScrollViewReader { liveProxy in
            scrollSurfaceContent
                .onAppear {
                    scrollProxyBox.bind(liveProxy, forSurface: surfaceID)
                    if let pending = pendingSurfaceMountPlacement, surfaceID == currentScrollSurfaceID {
                        pendingSurfaceMountPlacement = nil
                        switch pending {
                        case .bottom:
                            settleInitialScrollToBottom()
                        case .initialPlacement:
                            if !store.activeMessages.isEmpty {
                                applyInitialPlacement()
                            }
                        }
                    }
                }
                .onDisappear {
                    scrollProxyBox.unbind(surface: surfaceID)
                    if surfaceID == currentScrollSurfaceID {
                        visibleRowTracker.reset()
                    }
                }
        }
        // One scroll surface and fresh `ScrollViewReader` per session and per foreground
        // recovery: a new session or rebuilt surface never inherits a stale `contentOffset`
        // or detached `ScrollViewProxy`.
        .id(surfaceID)
    }

    private var scrollSurfaceContent: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                if let key = store.activeSessionKey, store.loadingMessageKeys.contains(key), store.activeMessages.isEmpty {
                    ProgressView("正在加载会话消息…").frame(minHeight: 120)
                } else if store.activeMessages.isEmpty && !store.activeReducer.shouldDisplayLiveTurn {
                    emptyConversationHero
                } else {
                    if store.activeHasMoreMessages {
                        Button {
                            Task { await store.loadOlderMessages() }
                        } label: {
                            HStack(spacing: 6) {
                                if store.isLoadingOlderMessages {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.caption)
                                }
                                Text(store.isLoadingOlderMessages ? "正在加载更早消息…" : "加载更早消息")
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .hcPaperCard(cornerRadius: 16)
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isLoadingOlderMessages)
                        .onAppear {
                            // Automatic cursor-based pagination ONLY after the user actually scrolled up away from bottom,
                            // deduplicated by oldest message ID so short conversations never enter a reload loop.
                            guard !store.isLoadingOlderMessages,
                                  (scrollActivity.isUserScrolling || isFarFromBottom),
                                  let oldestId = store.activeMessages.first?.id,
                                  oldestId != lastAutoPaginatedOldestId else {
                                return
                            }
                            lastAutoPaginatedOldestId = oldestId
                            Task { await store.loadOlderMessages() }
                        }
                    }
                    ForEach(store.activeMessages) { message in
                        ChatMessageRow(message: message)
                            // One container per message so UI tests can address a row by id.
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("chat-message-\(message.id)")
                            .id(message.id)
                            .onScrollVisibilityChange(threshold: 0.01) { visible in
                                visibleRowTracker.setVisible(message.id, visible)
                            }
                            // Content-space extents only change with layout, not while scrolling.
                            .onGeometryChange(for: CGRect.self) { geo in
                                geo.frame(in: .named(Self.contentSpace))
                            } action: { frame in
                                visibleRowTracker.setExtent(message.id, minY: frame.minY, maxY: frame.maxY)
                            }
                    }
                    if store.activeReducer.shouldDisplayLiveTurn {
                        if !store.wsConnected && !store.isDemoMode && store.activeReducer.isActivelyRunning {
                            Label("实时输出已中断，重连后将同步", systemImage: "wifi.slash")
                                .font(.caption).foregroundStyle(palette.warning)
                        }
                        StreamingTurnRow(reducer: store.activeReducer, isStopping: store.isActiveSessionStopping)
                            .id("streaming-turn")
                    }
                }

                if let error = store.chatError {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.circle.fill")
                            Text(error)
                                .font(.caption)
                        }
                        if store.hasUnrecoverableOutboxError {
                            Button("丢弃无法恢复的待发消息", role: .destructive) {
                                store.discardUnrecoverableOutbox()
                            }
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 36)
                        }
                    }
                    .foregroundStyle(palette.danger)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12).fill(palette.danger.opacity(0.10)))
                }

                // Stable bottom clearance below the last message / live turn / error banner.
                Color.clear
                    .frame(height: 28)
                    .id(bottomAnchorID)
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.top, 10)
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity)
            .coordinateSpace(.named(Self.contentSpace))
        }
        .hcSoftScrollEdge()
        .accessibilityIdentifier("chat-message-scroll")
        // Persona ChatPanel / Apple iOS 18+ fine-grained scroll anchors:
        // - `.top` for alignment so short threads sit naturally at the top
        // - `.bottom` for initialOffset so opening a session lands at the newest message
        // - `.bottom` for sizeChanges so live streaming stays pinned at 120Hz natively
        //   WITHOUT manual `proxy.scrollTo` loops fighting ScrollView's contentOffset!
        .defaultScrollAnchor(.top, for: .alignment)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        .onScrollPhaseChange { oldPhase, newPhase in
            handleScrollPhaseChange(from: oldPhase, to: newPhase)
        }
        .onScrollGeometryChange(for: VisibleBand.self) { geo in
            VisibleBand(
                top: Int((geo.contentOffset.y + geo.contentInsets.top).rounded()),
                bottom: Int((geo.contentOffset.y + geo.containerSize.height - geo.contentInsets.bottom).rounded()),
                contentHeight: Int(geo.contentSize.height.rounded())
            )
        } action: { _, band in
            visibleRowTracker.setViewport(
                top: CGFloat(band.top),
                bottom: CGFloat(band.bottom),
                contentHeight: CGFloat(band.contentHeight)
            )
        }
        .onScrollGeometryChange(for: ScrollBottomBucket.self) { geo in
            let maxY = geo.contentSize.height + geo.contentInsets.bottom
            let visibleBottom = geo.contentOffset.y + geo.containerSize.height
            let dist = max(0, maxY - visibleBottom)
            let isStranded = HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: geo.contentOffset.y,
                contentHeight: geo.contentSize.height,
                containerHeight: geo.containerSize.height,
                topInset: geo.contentInsets.top,
                bottomInset: geo.contentInsets.bottom
            )
            return ScrollBottomBucket(
                // A viewport stranded past the end of content has `dist == 0`, which must
                // never be mistaken for resting at the bottom.
                isWithinReArm: !isStranded && dist <= HCChatScrollPolicy.followReArmThreshold,
                isFarFromBottom: dist > HCChatScrollPolicy.bottomDetectionThreshold,
                isStranded: isStranded
            )
        } action: { _, bucket in
            handleScrollBucketChange(bucket)
            // Following the bottom but no longer there without the user scrolling: rows
            // below were measured taller than `LazyVStack` estimated. Pin it again, or
            // the view sits in the history while still behaving as if at the bottom.
            if HCChatScrollPolicy.shouldRepinToBottom(
                isWithinReArm: bucket.isWithinReArm,
                isStranded: bucket.isStranded,
                isFollowingBottom: scrollFollowLatch.isFollowing,
                isUserScrolling: scrollActivity.isUserScrolling,
                hasSettledInitialScroll: hasSettledInitialSessionScroll,
                isProgrammaticJump: isProgrammaticJump || isRestoringAnchor
            ) {
                repinToBottom()
            }
            // Safety net for the blank chat: content exists but the viewport sits entirely
            // outside it. Re-anchor at the newest message unless a finger is on the list
            // or a remembered-anchor restore is actively landing (which owns its own fallback).
            if bucket.isStranded, !scrollActivity.isUserScrolling, !store.activeMessages.isEmpty, !isRestoringAnchor {
                recoverStrandedViewport()
            }
        }
        .overlay(alignment: .bottom) {
            // Only float RunStatusBar when the user scrolled away from the live turn at the bottom,
            // preventing overlap with `StreamingTurnRow`'s own inline status indicator.
            let showFloatingStatus = store.activeReducer.shouldDisplayLiveTurn && !isNearBottom
            if showFloatingStatus || shouldShowJumpToBottomButton {
                HCGlassEffectGroup(spacing: 8) {
                    HStack(alignment: .center, spacing: 8) {
                        if showFloatingStatus {
                            Button {
                                jumpToBottomAndSettle()
                            } label: {
                                RunStatusBar(reducer: store.activeReducer, isStopping: store.isActiveSessionStopping)
                            }
                            .buttonStyle(HCTactileButtonStyle(.capsule))
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        Spacer(minLength: 4)

                        if shouldShowJumpToBottomButton {
                            Button {
                                jumpToBottomAndSettle()
                            } label: {
                                ZStack(alignment: .topTrailing) {
                                    Image(systemName: "arrow.down")
                                        .hcScaledFont(size: 14, weight: .bold)
                                        .foregroundStyle(palette.textPrimary)
                                        .frame(width: 40, height: 40)
                                        .contentShape(Circle())

                                    if unseenBottomMessageCount > 0 {
                                        Text(unseenBottomMessageCount > 99 ? "99+" : "\(unseenBottomMessageCount)")
                                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                                            .contentTransition(.numericText())
                                            .foregroundStyle(palette.onAccent)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(Capsule().fill(palette.accent))
                                            .offset(x: 4, y: -4)
                                    } else if hasUnseenBottomContent {
                                        Circle()
                                            .fill(palette.accent)
                                            .frame(width: 9, height: 9)
                                            .offset(x: -4, y: 4)
                                    }
                                }
                            }
                            .buttonStyle(HCTactileButtonStyle(.icon))
                            .hcLiquidGlass(in: Circle(), interactive: true, tinted: hasUnseenBottomContent || unseenBottomMessageCount > 0)
                            .transition(.scale(scale: 0.85).combined(with: .opacity))
                            .accessibilityLabel(unseenBottomMessageCount > 0 ? "有 \(unseenBottomMessageCount) 条新消息，点击回到底部" : "快速回到底部最新消息")
                        }
                    }
                    .frame(maxWidth: 860)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.bottom, 8)
                    .frame(maxWidth: .infinity)
                }
                .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: showFloatingStatus)
            }
        }
    }

    private func inChatSearchBar() -> some View {
        let matches = cachedSearchMatchIds
        let total = matches.count
        let clampedIndex = total > 0 ? min(max(activeSearchMatchIndex, 0), total - 1) : 0

        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
                TextField("在当前会话中搜索消息…", text: $inChatSearchQuery)
                    .font(.subheadline)
                    .textFieldStyle(.plain)
                    .focused($isSearchFieldFocused)
                    .onChange(of: inChatSearchQuery) { _, _ in
                        let updated = recomputeSearchMatches()
                        activeSearchMatchIndex = max(0, updated.count - 1)
                        if let targetId = updated.last {
                            jumpToSearchMatch(targetId)
                        }
                    }
                    .onChange(of: store.activeMessages.count) { _, _ in
                        if isSearchBarVisible && !inChatSearchQuery.isEmpty {
                            _ = recomputeSearchMatches()
                        }
                    }
                if !inChatSearchQuery.isEmpty {
                    Button {
                        inChatSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.7)
                    )
            )

            if !inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(total > 0 ? "\(clampedIndex + 1)/\(total)" : "0/0")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textSecondary)

                Button {
                    guard total > 0 else { return }
                    HCHaptics.selection()
                    let next = (clampedIndex - 1 + total) % total
                    activeSearchMatchIndex = next
                    jumpToSearchMatch(matches[next])
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                }
                .disabled(total == 0)
                .accessibilityLabel("上一条匹配消息")

                Button {
                    guard total > 0 else { return }
                    HCHaptics.selection()
                    let next = (clampedIndex + 1) % total
                    activeSearchMatchIndex = next
                    jumpToSearchMatch(matches[next])
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                }
                .disabled(total == 0)
                .accessibilityLabel("下一条匹配消息")
            }

            Button("完成") {
                HCHaptics.light()
                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                    isSearchBarVisible = false
                    inChatSearchQuery = ""
                    isSearchFieldFocused = false
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(palette.accent)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 8)
        .background(palette.canvas)
        .overlay(alignment: .bottom) {
            Divider().overlay(palette.border.opacity(0.5))
        }
    }

    /// A finger on the list ends following the bottom; letting go there (or coasting back to
    /// it) starts following again. Geometry buckets alone cannot tell: a drag that starts and
    /// ends far from the bottom never changes the bucket, and would leave a view parked in the
    /// history still marked as following.
    private func handleScrollPhaseChange(from oldPhase: ScrollPhase, to newPhase: ScrollPhase) {
        let wasUser = Self.isUserScrollPhase(oldPhase)
        let isUser = Self.isUserScrollPhase(newPhase)
        scrollActivity.isUserScrolling = isUser
        if isUser, !wasUser {
            cancelPendingPlacement()
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .userScrollBegin)
        } else if wasUser, !isUser {
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(
                current: scrollFollowLatch,
                event: .userScrollEnd(isAtBottom: isWithinReArmOfBottom)
            )
            let near = scrollFollowLatch.isFollowing
            if isNearBottom != near {
                isNearBottom = near
                if near { hasUnseenBottomContent = false }
            }
        }
    }

    private static func isUserScrollPhase(_ phase: ScrollPhase) -> Bool {
        switch phase {
        case .tracking, .interacting, .decelerating:
            return true
        case .idle, .animating:
            return false
        @unknown default:
            return false
        }
    }

    private func repinToBottom() {
        guard !placement.isSettlingBottom else { return }
        repinTask?.cancel()
        repinTask = Task { @MainActor in
            defer {
                if !Task.isCancelled { repinTask = nil }
            }
            await Task.yield()
            guard !Task.isCancelled,
                  scrollFollowLatch.isFollowing,
                  !scrollActivity.isUserScrolling,
                  !placement.isSettlingBottom else { return }
            // Only escalate to a full multi-step settle when no rows are visibly on screen;
            // normal streaming or row-height adjustments snap directly to the bottom edge and
            // re-sync bottom state after layout settles.
            if !visibleRowTracker.hasVisibleRows {
                settleInitialScrollToBottom()
                return
            }
            for attempt in 0..<HCChatScrollPolicy.repinMaxAttempts {
                scrollToBottom(animated: false)
                try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.repinSyncDelayMs))
                guard !Task.isCancelled,
                      scrollFollowLatch.isFollowing,
                      !scrollActivity.isUserScrolling,
                      !placement.isSettlingBottom else { return }
                if let distance = visibleRowTracker.distanceFromBottom {
                    syncBottomState(distanceFromBottom: distance)
                    if distance <= HCChatScrollPolicy.followReArmThreshold {
                        return
                    }
                } else if attempt == HCChatScrollPolicy.repinMaxAttempts - 1 {
                    return
                }
            }
        }
    }

    private func handleScrollBucketChange(_ bucket: ScrollBottomBucket) {
        if !bucket.isStranded, visibleRowTracker.hasVisibleRows {
            surfaceRecovery.markViewportVisible()
        }
        isWithinReArmOfBottom = bucket.isWithinReArm
        if isFarFromBottom != bucket.isFarFromBottom {
            isFarFromBottom = bucket.isFarFromBottom
        }
        let streaming = store.activeReducer.isStreaming
        let representativeDistance: CGFloat = bucket.isWithinReArm
            ? 0
            : (bucket.isFarFromBottom ? HCChatScrollPolicy.streamingBottomDetectionThreshold + 1 : HCChatScrollPolicy.followReArmThreshold + 1)

        if scrollActivity.isUserScrolling {
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(
                current: scrollFollowLatch,
                event: .geometryChanged(
                    distanceFromBottom: representativeDistance,
                    isStreaming: streaming,
                    isUserInteracting: true
                )
            )
        } else if bucket.isWithinReArm, !isRestoringAnchor {
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(
                current: scrollFollowLatch,
                event: .reset
            )
        }

        let near = scrollFollowLatch.isFollowing
        if isNearBottom != near {
            isNearBottom = near
            if near {
                hasUnseenBottomContent = false
            }
        }
    }

    /// Resets per-surface identity state whenever the `ScrollView` / `ScrollViewReader` subtree
    /// is replaced (session switch or foreground recovery rebuild). Only invalidates stale proxy
    /// bindings so a replacement surface that mounted before `onChange(of: activeSessionKey)`
    /// keeps its freshly bound live proxy intact.
    private func resetScrollSurfaceIdentity(incrementGeneration: Bool) {
        if incrementGeneration {
            scrollSurfaceGeneration &+= 1
        }
        scrollProxyBox.invalidateIfStale(currentSurface: currentScrollSurfaceID)
        visibleRowTracker.reset()
    }

    private func scrollToBottom(animated: Bool) {
        guard let proxy = liveScrollProxy else { return }
        let performScroll = {
            proxy.scrollTo(bottomAnchorID, anchor: .bottom)
        }
        if animated && !reduceMotion {
            withAnimation(.easeOut(duration: 0.20), performScroll)
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx, performScroll)
        }
    }

    /// Single clean scroll without a 70ms hard second yank (eliminates double-jump viewport jitter).
    private func scrollToBottomWithSettle(animated: Bool) {
        scrollToBottom(animated: animated)
    }

    /// After returning to the chat (foreground, or unlocking App Lock):
    /// - Followers rebuild the scroll surface and settle at the newest message.
    /// - Scrolled-up readers keep their exact offset when rows are visibly on screen (zero drift),
    ///   and rebuild + re-place via their remembered anchor if `LazyVStack` left a blank viewport.
    private func applyForegroundRecovery(_ recovery: HCChatScrollPolicy.ForegroundScrollRecovery) {
        switch recovery {
        case .none:
            break
        case .rebuildAtBottom:
            foregroundVerificationTask?.cancel()
            foregroundVerificationTask = nil
            if surfaceRecovery.beginForegroundBottomRebuild() {
                rebuildScrollSurfaceForBottom()
            } else {
                settleToBottomWithoutRebuild()
            }
        case .verifyVisibleOrRebuild:
            verifyForegroundViewport()
        }
    }

    private func rebuildScrollSurfaceForBottom() {
        foregroundVerificationTask?.cancel()
        foregroundVerificationTask = nil
        resetScrollSurfaceIdentity(incrementGeneration: true)
        resetScrollStateForSessionSwitch()
        // Wait for the replacement `ScrollViewReader` to mount and bind its fresh proxy before
        // starting the bottom-settle loop so none of its retry budget is burned pre-mount.
        pendingSurfaceMountPlacement = .bottom
    }

    private func verifyForegroundViewport() {
        foregroundVerificationTask?.cancel()
        surfaceRecovery.beginForegroundVerification()
        foregroundVerificationTask = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    foregroundVerificationTask = nil
                    surfaceRecovery.endForegroundVerification()
                }
            }
            await Task.yield()
            let maxAttempts = HCChatScrollPolicy.foregroundVerifyMaxAttempts
            for attempt in 0...maxAttempts {
                guard !Task.isCancelled,
                      !scrollActivity.isUserScrolling,
                      !store.activeMessages.isEmpty,
                      foregroundRecoveryState.isSceneActive,
                      !foregroundRecoveryState.isLocked else {
                    return
                }
                switch HCChatScrollPolicy.checkForegroundViewport(
                    hasVisibleRows: visibleRowTracker.hasVisibleRows,
                    viewportOverlapsContent: visibleRowTracker.viewportOverlapsContent,
                    canWait: attempt < maxAttempts
                ) {
                case .visible:
                    surfaceRecovery.markViewportVisible()
                    return
                case .wait:
                    try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.foregroundVerifyIntervalMs))
                case .rebuild:
                    switch surfaceRecovery.consumeVerificationRebuild() {
                    case .rebuildAndReanchor:
                        resetScrollSurfaceIdentity(incrementGeneration: true)
                        // Do not cancel `foregroundVerificationTask` from within itself; the
                        // `defer` block clears the task handle cleanly as we return below.
                        resetScrollStateForSessionSwitch(cancelForegroundVerification: false)
                        pendingSurfaceMountPlacement = .initialPlacement
                    case .settleAtBottomWithoutRebuild:
                        settleToBottomWithoutRebuild()
                    }
                    return
                }
            }
        }
    }

    /// Jumps to an in-chat search match. Leaving the bottom on purpose: stop following new
    /// output (the counted jump button takes over) so neither the follow task nor the re-pin
    /// guard pulls the list back to the newest message mid-animation.
    private func jumpToSearchMatch(_ messageId: String) {
        guard let proxy = liveScrollProxy else { return }
        cancelPendingPlacement()
        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .userScrollBegin)
        isNearBottom = false
        isProgrammaticJump = true
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(messageId, anchor: .center)
        }
        programmaticJumpTask?.cancel()
        programmaticJumpTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.programmaticJumpGuardMs))
            guard !Task.isCancelled else { return }
            isProgrammaticJump = false
        }
    }

    /// Stops whatever placement is still landing (an initial settle or a remembered-anchor
    /// restore). Every explicit scroll intent calls it first: the restore's retries otherwise
    /// see the anchor off screen and pull the list back to it. A superseded run's `defer` only
    /// clears state it still owns (`HCChatPlacementRuns.finish`), so cancelling is done here.
    private func cancelPendingPlacement() {
        pendingSurfaceMountPlacement = nil
        repinTask?.cancel()
        repinTask = nil
        foregroundVerificationTask?.cancel()
        foregroundVerificationTask = nil
        surfaceRecovery.endForegroundVerification()
        pendingFollowScrollTask?.cancel()
        pendingFollowScrollTask = nil
        placement.cancel()
    }

    /// Runs initial placement immediately when the current scroll surface has bound its live
    /// `ScrollViewProxy`, or defers it until `chatScrollSurface.onAppear` binds the proxy.
    private func scheduleInitialPlacementWhenMounted() {
        if liveScrollProxy != nil {
            pendingSurfaceMountPlacement = nil
            applyInitialPlacement()
        } else {
            pendingSurfaceMountPlacement = .initialPlacement
        }
    }

    /// Runs a bottom settle immediately when the current scroll surface has bound its live
    /// `ScrollViewProxy`, or defers it until `chatScrollSurface.onAppear` binds the proxy.
    private func scheduleBottomSettleWhenMounted() {
        if liveScrollProxy != nil {
            pendingSurfaceMountPlacement = nil
            settleInitialScrollToBottom()
        } else {
            pendingSurfaceMountPlacement = .bottom
        }
    }

    /// Lands a session on the row the user was last reading, or on the newest message when
    /// there is nothing remembered (or they were already at the bottom).
    private func applyInitialPlacement() {
        let placement = store.activeSessionKey.map { store.initialScrollPlacement(for: $0) } ?? .bottom
        switch placement {
        case .bottom:
            settleInitialScrollToBottom()
        case let .anchor(messageId):
            settleToRememberedAnchor(messageId)
        }
    }

    private func scrollToAnchorWithoutAnimation(_ messageId: String, anchor: UnitPoint = .top) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            liveScrollProxy?.scrollTo(messageId, anchor: anchor)
        }
    }

    /// Debug builds only: `--demo-slow-anchor-restore` stretches the restore's retry window twenty
    /// times, so a UI test can act while a restore is still landing instead of racing it.
    private static let anchorRestoreDelayScale: Int = {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--demo-slow-anchor-restore") ? 20 : 1
        #else
        return 1
        #endif
    }()

    /// Restores a remembered reading position without animation, retrying until
    /// `AnchorRestoreTracker` observes `anchorRestoreRequiredStableTicks` consecutive stable
    /// ticks with the anchor aligned at the top and content height unchanged (bounded by
    /// `anchorRestoreMaxRetries`, and immediately cancelled on user scroll or explicit jump).
    private func settleToRememberedAnchor(_ messageId: String) {
        repinTask?.cancel()
        repinTask = nil
        hasSettledInitialSessionScroll = true
        let run = placement.begin(.anchor)
        // The user was NOT at the bottom, so do not follow new output here; the counted
        // jump-to-bottom button takes over from this point.
        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .userScrollBegin)
        isNearBottom = false
        scrollToAnchorWithoutAnimation(messageId, anchor: .top)

        pendingFollowScrollTask?.cancel()
        pendingFollowScrollTask = Task { @MainActor in
            defer {
                if placement.isCurrent(run) { pendingFollowScrollTask = nil }
                placement.finish(run)
            }
            await Task.yield()
            guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling else { return }
            scrollToAnchorWithoutAnimation(messageId, anchor: .top)
            // Rows above the anchor are measured as they appear and can shift it; land once
            // more after layout, then verify stability across consecutive ticks.
            try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.anchorRestoreInitialDelayMs * Self.anchorRestoreDelayScale))
            guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling else { return }
            scrollToAnchorWithoutAnimation(messageId, anchor: .top)
            // Verify against geometry instead of trusting the jumps: `LazyVStack` estimates
            // the height of rows it has not measured, so a jump far from the current offset can
            // overshoot, undershoot, or drift as rows above materialize. Re-aim until the anchor
            // is aligned at the top and content height holds steady; if it never shows up and the
            // viewport is blank, land on the newest message instead.
            var tracker = HCChatScrollPolicy.AnchorRestoreTracker()
            let maxRetries = HCChatScrollPolicy.anchorRestoreMaxRetries
            for attempt in 0...maxRetries {
                let delayMs = attempt == 0
                    ? HCChatScrollPolicy.anchorRestoreFirstVerifyDelayMs
                    : HCChatScrollPolicy.anchorRestoreRetryVerifyDelayMs
                try? await Task.sleep(for: .milliseconds(delayMs * Self.anchorRestoreDelayScale))
                guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling else { return }
                let isOnScreen = visibleRowTracker.isOnScreen(messageId)
                switch tracker.record(
                    isAnchorOnScreen: isOnScreen,
                    isAnchorAligned: visibleRowTracker.isAlignedAtTop(messageId),
                    measuredContentHeight: visibleRowTracker.measuredContentHeight,
                    hasVisibleRows: visibleRowTracker.hasVisibleRows,
                    viewportOverlapsContent: visibleRowTracker.viewportOverlapsContent,
                    canRetry: attempt < maxRetries
                ) {
                case .landed, .keepPosition:
                    surfaceRecovery.markViewportVisible()
                    return
                case .waitForStability:
                    continue
                case .retry:
                    // `.center` keeps rows on both sides materialized when missing; finish on `.top`.
                    scrollToAnchorWithoutAnimation(messageId, anchor: (!isOnScreen && attempt == 1) ? .center : .top)
                case .fallBackToBottom:
                    recoverStrandedViewport()
                    return
                }
            }
        }
    }

    /// Stores where the user is parked in `sessionKey` so the next visit returns there.
    /// Following the bottom is stored as *no* anchor, so that case lands on the newest message.
    private func rememberReadAnchor(sessionKey: String?, messages: [ChatMessage]) {
        guard let sessionKey, !messages.isEmpty else { return }
        let update = HCChatScrollPolicy.anchorToRemember(
            // Following means "keep me on the newest message", even while a late layout pass
            // still has the viewport short of it: remember no anchor so the next visit lands there.
            isFollowingBottom: scrollFollowLatch.isFollowing,
            topVisibleMessageId: visibleRowTracker.topVisibleId(in: messages),
            isRestoringAnchor: isRestoringAnchor
        )
        switch update {
        case .keep:
            break
        case .clear:
            store.rememberReadAnchor(nil, for: sessionKey)
        case let .set(messageId):
            store.rememberReadAnchor(messageId, for: sessionKey)
        }
    }

    private func rememberCurrentReadAnchor() {
        rememberReadAnchor(sessionKey: store.activeSessionKey, messages: store.activeMessages)
    }

    private func resetScrollStateForSessionSwitch(cancelForegroundVerification: Bool = true) {
        pendingSurfaceMountPlacement = nil
        repinTask?.cancel()
        repinTask = nil
        if cancelForegroundVerification {
            foregroundVerificationTask?.cancel()
            foregroundVerificationTask = nil
            surfaceRecovery.endForegroundVerification()
        }
        pendingFollowScrollTask?.cancel()
        pendingFollowScrollTask = nil
        placement.adoptSession(store.activeSessionKey)
        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
        isNearBottom = true
        isFarFromBottom = false
        isWithinReArmOfBottom = true
        programmaticJumpTask?.cancel()
        programmaticJumpTask = nil
        isProgrammaticJump = false
        scrollActivity.isUserScrolling = false
        hasUnseenBottomContent = false
        unseenBottomMessageCount = 0
        hasSettledInitialSessionScroll = false
        lastSeenTailMessageId = store.activeMessages.last?.id
    }

    /// Lands on the newest message of a freshly built list. `LazyVStack` only knows estimated
    /// heights for rows it has not measured, so the first jump can stop short or overshoot;
    /// repeat it until `BottomSettleTracker` observes `bottomSettleRequiredStableTicks` consecutive
    /// stable ticks at an unchanged content height (bounded by `bottomSettleMaxAttempts`, and
    /// immediately cancelled on user scroll or session switch).
    private func settleInitialScrollToBottom() {
        repinTask?.cancel()
        repinTask = nil
        hasSettledInitialSessionScroll = true
        let run = placement.begin(.bottom)
        scrollToBottom(animated: false)
        pendingFollowScrollTask?.cancel()
        pendingFollowScrollTask = Task { @MainActor in
            defer {
                if placement.isCurrent(run) { pendingFollowScrollTask = nil }
                placement.finish(run)
            }
            await Task.yield()
            guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling, scrollFollowLatch.isFollowing else { return }
            scrollToBottomNudgingTailIfNeeded()
            var tracker = HCChatScrollPolicy.BottomSettleTracker()
            // Each jump measures more rows near the end and can change the content height, so
            // repeat until the geometry says the bottom is reached, rows are actually visible,
            // and content height holds steady across consecutive ticks.
            for _ in 0..<HCChatScrollPolicy.bottomSettleMaxAttempts {
                try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.bottomSettleIntervalMs))
                guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling, scrollFollowLatch.isFollowing else { return }
                switch recordBottomSettleSample(&tracker) {
                case .settled:
                    surfaceRecovery.markViewportVisible()
                    if let distance = visibleRowTracker.distanceFromBottom {
                        syncBottomState(distanceFromBottom: distance)
                    }
                    return
                case .waitForStability:
                    continue
                case .scrollAgain:
                    scrollToBottomNudgingTailIfNeeded()
                }
            }
            try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.bottomSettleIntervalMs))
            guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling, scrollFollowLatch.isFollowing else { return }
            if let distance = visibleRowTracker.distanceFromBottom {
                syncBottomState(distanceFromBottom: distance)
            }
        }
    }

    /// User-initiated jump to the newest message (jump button or floating live-turn bar).
    /// Cancels any in-flight placement/anchor-restore, resets bottom-follow state, animates to the
    /// bottom, and runs a bounded settle pass so jumping across an unmeasured `LazyVStack` cannot
    /// undershoot and leave the newest message below the viewport.
    private func jumpToBottomAndSettle() {
        HCHaptics.soft()
        cancelPendingPlacement()
        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
        isNearBottom = true
        isFarFromBottom = false
        hasUnseenBottomContent = false
        unseenBottomMessageCount = 0
        scrollActionCount += 1
        hasSettledInitialSessionScroll = true
        let run = placement.begin(.bottom)
        scrollToBottom(animated: true)
        pendingFollowScrollTask?.cancel()
        pendingFollowScrollTask = Task { @MainActor in
            defer {
                if placement.isCurrent(run) { pendingFollowScrollTask = nil }
                placement.finish(run)
            }
            if reduceMotion {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.jumpToBottomAnimationDelayMs))
            }
            var tracker = HCChatScrollPolicy.BottomSettleTracker()
            let maxAttempts = HCChatScrollPolicy.jumpToBottomSettleMaxAttempts
            for attempt in 0..<maxAttempts {
                guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling, scrollFollowLatch.isFollowing else { return }
                switch recordBottomSettleSample(&tracker) {
                case .settled:
                    surfaceRecovery.markViewportVisible()
                    if let distance = visibleRowTracker.distanceFromBottom {
                        syncBottomState(distanceFromBottom: distance)
                    }
                    return
                case .waitForStability:
                    break
                case .scrollAgain:
                    scrollToBottomNudgingTailIfNeeded()
                }
                if attempt < maxAttempts - 1 {
                    try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.bottomSettleIntervalMs))
                }
            }
            try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.bottomSettleIntervalMs))
            guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling, scrollFollowLatch.isFollowing else { return }
            if let distance = visibleRowTracker.distanceFromBottom {
                syncBottomState(distanceFromBottom: distance)
            }
        }
    }

    private func recordBottomSettleSample(
        _ tracker: inout HCChatScrollPolicy.BottomSettleTracker
    ) -> HCChatScrollPolicy.BottomSettleAction {
        let hasTrailingNonMessage = store.activeReducer.shouldDisplayLiveTurn || store.chatError != nil
        let isLastMessageOnScreen = store.activeMessages.last.map { visibleRowTracker.isOnScreen($0.id) } ?? true
        return tracker.record(
            distanceFromBottom: visibleRowTracker.distanceFromBottom,
            measuredContentHeight: visibleRowTracker.measuredContentHeight,
            hasVisibleRows: visibleRowTracker.hasVisibleRows,
            viewportOverlapsContent: visibleRowTracker.viewportOverlapsContent,
            hasTrailingNonMessageContent: hasTrailingNonMessage,
            isLastMessageOnScreen: isLastMessageOnScreen
        )
    }

    private func scrollToBottomNudgingTailIfNeeded() {
        // When the viewport is blank or a non-streaming jump undershot the newest message row
        // (and no trailing live turn or error banner sits below it), target the last actual
        // message row first so SwiftUI materializes real content before snapping to the bottom edge.
        let hasTrailingNonMessage = store.activeReducer.shouldDisplayLiveTurn || store.chatError != nil
        let needsTailNudge = !visibleRowTracker.hasVisibleRows
            || (!hasTrailingNonMessage
                && store.activeMessages.last.map { !visibleRowTracker.isOnScreen($0.id) } == true)
        if needsTailNudge, let tailId = store.activeMessages.last?.id {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                liveScrollProxy?.scrollTo(tailId, anchor: .bottom)
            }
        }
        scrollToBottom(animated: false)
    }

    /// Brings the bottom-related state in line with measured geometry after a programmatic
    /// landing, in case the bucket callback did not fire for the final position.
    private func syncBottomState(distanceFromBottom distance: CGFloat) {
        isWithinReArmOfBottom = distance <= HCChatScrollPolicy.followReArmThreshold
        let far = distance > HCChatScrollPolicy.bottomDetectionThreshold
        if isFarFromBottom != far { isFarFromBottom = far }
        if scrollFollowLatch.isFollowing, !isNearBottom {
            isNearBottom = true
            hasUnseenBottomContent = false
        }
    }

    /// Lightweight fallback that re-settles at the newest message without tearing down the
    /// `ScrollView` (used for normal-session stranding and once the foreground rebuild cap is hit).
    private func settleToBottomWithoutRebuild() {
        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
        isNearBottom = true
        isFarFromBottom = false
        scheduleBottomSettleWhenMounted()
    }

    /// The viewport shows none of the content (see `HCChatScrollPolicy.isViewportStranded`):
    /// - While foreground verification is running, defer so it stays the single owner and restores
    ///   the reader's remembered anchor instead of racing into a bottom jump or double rebuild.
    /// - Inside a recent foreground recovery window (with budget remaining), rebuild the scroll
    ///   surface because UIKit can leave a resumed `UIScrollView` stuck on a stale offset.
    /// - In normal session scrolling (or once the rebuild budget is spent), settle lightly without
    ///   tearing down `LazyVStack`.
    private func recoverStrandedViewport() {
        switch surfaceRecovery.resolveStrandedViewport() {
        case .deferToForegroundVerification:
            return
        case .rebuildAtBottom:
            rebuildScrollSurfaceForBottom()
        case .settleAtBottomWithoutRebuild:
            settleToBottomWithoutRebuild()
        }
    }

    private var isWideCanvas: Bool {
        #if os(iOS)
        return horizontalSizeClass == .regular
        #else
        return true
        #endif
    }

    private var emptyConversationHero: some View {
        VStack(spacing: 16) {
            HCBrandMark(size: isWideCanvas ? 52 : 44)
                .padding(.top, isWideCanvas ? 48 : 34)
            Text("有什么可以帮你的？")
                .font((isWideCanvas ? Font.title : Font.title2).weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            if let ws = store.selectedWorkspace {
                Button {
                    HCHaptics.light()
                    store.showWorkspaceFilesSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: ws.executionMode == "container" ? "shippingbox" : "folder")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                        Text(ws.customCwd.map { ($0 as NSString).lastPathComponent } ?? ws.folder)
                            .font(.caption.monospaced())
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.textMuted)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(palette.surface)
                            .overlay(Capsule().strokeBorder(palette.border.opacity(0.6), lineWidth: 0.6))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("浏览当前工作区文件与目录")
            }

            if store.workspaces.isEmpty {
                HStack {
                    Button("创建工作区") { store.showCreateWorkspace = true }.buttonStyle(.borderedProminent)
                    Button("刷新") { Task { await store.refreshWorkspaces() } }.buttonStyle(.bordered)
                }.frame(minHeight: 44)
            }
            if isWideCanvas {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(quickPrompts, id: \.self) { prompt in
                        quickPromptCard(prompt)
                    }
                }
                .frame(maxWidth: 640)
                .padding(.top, 10)
            } else {
                VStack(spacing: 8) {
                    ForEach(quickPrompts, id: \.self) { prompt in
                        quickPromptCard(prompt)
                    }
                }
                .padding(.top, 8)
            }
        }
    }

    private func quickPromptCard(_ prompt: String) -> some View {
        Button {
            HCHaptics.light()
            Task { await store.sendCurrentDraft(overrideText: prompt) }
        } label: {
            HStack(alignment: .center, spacing: 8) {
                Text(prompt)
                    .font(.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textMuted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: isWideCanvas ? 56 : nil, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.55), lineWidth: 0.6)
                    )
            )
        }
        .buttonStyle(HCTactileButtonStyle(.card))
    }

    private var quickPrompts: [String] {
        [
            "总结这个工作区的当前进展和待办事项",
            "检查所有定时自动化任务和 IM 渠道健康状态",
            "帮我检索工作区记忆里的关键架构决策",
            "审查最近的变更并给出架构与测试改进建议",
        ]
    }
}

private struct QuickWorkspaceSwitcherSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var workspacePendingDelete: WorkspaceGroup?

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filteredWorkspaces) { ws in
                    workspaceSection(ws)
                }
            }
            .hcGroupedListStyle()
            .searchable(text: $searchText, prompt: "搜索工作区或会话")
            .task(id: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                // Search must cover sessions on server pages that are not loaded yet.
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    await store.loadAllSessionPages()
                }
            }
            .navigationTitle("切换工作区与会话")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose { dismiss() }
            }
            .confirmationDialog(
                "删除工作区「\(workspacePendingDelete?.name ?? "")」？",
                isPresented: Binding(
                    get: { workspacePendingDelete != nil },
                    set: { if !$0 { workspacePendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除工作区", role: .destructive) {
                    if let target = workspacePendingDelete {
                        workspacePendingDelete = nil
                        Task { await store.deleteWorkspace(jid: target.jid) }
                    }
                }
                Button("取消", role: .cancel) { workspacePendingDelete = nil }
            } message: {
                Text("将永久删除该工作区及其下的会话记录，此操作不可撤销。")
            }
        }
    }

    private var filteredWorkspaces: [WorkspaceGroup] {
        guard !trimmedQuery.isEmpty else { return store.workspaces }
        return store.workspaces.filter { ws in
            if ws.name.lowercased().contains(trimmedQuery) || ws.folder.lowercased().contains(trimmedQuery) {
                return true
            }
            let sessions = store.sessionsByWorkspace[ws.jid] ?? []
            return sessions.contains {
                $0.name.lowercased().contains(trimmedQuery)
                    || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
            }
        }
    }

    private func workspaceSection(_ ws: WorkspaceGroup) -> some View {
        let isProtectedHome = (ws.isHome == true) || (ws.isMyHome == true)
        let allSessions = matchedSessions(in: ws)
        let isSearching = !trimmedQuery.isEmpty
        let isExpanded = isSearching || store.isWorkspaceExpanded(ws.jid)
        let limit = isSearching ? allSessions.count : store.visibleSessionLimit(for: ws.jid)
        let visibleSessions = Array(allSessions.prefix(limit))
        let remaining = max(0, allSessions.count - visibleSessions.count) + (isSearching ? 0 : store.unloadedSessionCount(in: ws.jid))

        return Section {
            if isExpanded {
                if visibleSessions.isEmpty {
                    Button {
                        store.deferredSessionCreationWorkspaceJid = ws.jid
                        dismiss()
                    } label: {
                        Label("新建首个会话", systemImage: "plus.bubble")
                            .font(.subheadline)
                            .foregroundStyle(palette.accent)
                    }
                } else {
                    ForEach(visibleSessions) { sess in
                        switcherSessionRow(workspace: ws, session: sess)
                    }
                    if remaining > 0 {
                        Button {
                            withAnimation(.snappy) {
                                store.showMoreSessions(in: ws.jid)
                            }
                        } label: {
                            Label("展开更多会话（剩余 \(remaining) 条）", systemImage: "chevron.down.circle")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.accent)
                        }
                    } else if !isSearching && allSessions.count > AppStore.initialSessionsPerWorkspace {
                        Button {
                            withAnimation(.snappy) {
                                store.collapseSessionsPage(in: ws.jid)
                            }
                        } label: {
                            Label("收起至前 \(AppStore.initialSessionsPerWorkspace) 条", systemImage: "chevron.up.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            switcherSectionHeader(workspace: ws, isProtectedHome: isProtectedHome, sessionCount: allSessions.count, isExpanded: isExpanded)
        }
    }

    private func matchedSessions(in ws: WorkspaceGroup) -> [SessionInfo] {
        let sessions = store.sessionsByWorkspace[ws.jid] ?? []
        guard !trimmedQuery.isEmpty else { return sessions }
        if ws.name.lowercased().contains(trimmedQuery) {
            return sessions
        }
        return sessions.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    private func switcherSectionHeader(workspace ws: WorkspaceGroup, isProtectedHome: Bool, sessionCount: Int, isExpanded: Bool) -> some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    store.toggleWorkspaceExpanded(ws.jid)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let emoji = ws.agentProfileAvatarEmoji, !emoji.isEmpty {
                        Text(emoji)
                    } else {
                        HCBrandMark(size: 16)
                    }
                    Text(ws.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if ws.isPinned {
                        Image(systemName: "pin.fill")
                            .hcScaledFont(size: 9, weight: .semibold)
                            .foregroundStyle(.orange)
                    }
                    Text("\(sessionCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .hcNumericTransition()
                }
            }
            .buttonStyle(.plain)

            Spacer()

            if !isProtectedHome {
                Button {
                    Task { await store.togglePinWorkspace(ws) }
                } label: {
                    Image(systemName: ws.isPinned ? "pin.slash" : "pin")
                        .font(.caption)
                        .foregroundStyle(ws.isPinned ? .orange : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ws.isPinned ? "取消置顶工作区" : "置顶工作区")
            }

            Button {
                store.deferredSessionCreationWorkspaceJid = ws.jid
                dismiss()
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
            }
            .buttonStyle(.plain)

            if !isProtectedHome {
                Button(role: .destructive) {
                    workspacePendingDelete = ws
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(palette.danger)
                }
                .buttonStyle(.plain)
            }
        }
        .textCase(nil)
    }

    private func switcherSessionRow(workspace ws: WorkspaceGroup, session sess: SessionInfo) -> some View {
        let isSelected = store.selectedWorkspaceJid == ws.jid && store.selectedSessionId == sess.id
        let draft = store.draftText(for: ws.jid, sessionId: sess.id)
        return Button {
            dismiss()
            Task {
                await store.selectSession(workspaceJid: ws.jid, sessionId: sess.id, switchToChat: true)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: sess.isPinned ? "pin.fill" : "bubble.left")
                    .font(.caption)
                    .foregroundStyle(sess.isPinned ? .orange : (isSelected ? palette.accent : .secondary))
                    .hcSymbolReplace()
                    .hcSymbolBounce(value: sess.isPinned)
                VStack(alignment: .leading, spacing: 2) {
                    Text(sess.name)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let draft {
                        Text("[草稿] \(draft)")
                            .font(.caption2)
                            .foregroundStyle(palette.accent)
                            .lineLimit(1)
                    } else if let preview = sess.lastMessagePreview, !preview.isEmpty {
                        Text(preview)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if sess.isRunning {
                    Circle()
                        .fill(palette.success)
                        .frame(width: 7, height: 7)
                    .accessibilityLabel("运行中")
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task { await store.togglePinSession(workspaceJid: ws.jid, session: sess) }
            } label: {
                Label(
                    sess.isPinned ? "取消置顶" : "置顶",
                    systemImage: sess.isPinned ? "pin.slash.fill" : "pin.fill"
                )
            }
            .tint(.orange)
        }
    }
}

/// 检查器工具栏按钮。图标和朗读文案跟随 `inspectorPresented`，放在独立视图里，
/// 切换检查器时只重算这个按钮，不连带重算整个对话页（长会话的消息列表）。
private struct ChatInspectorToolbarButton: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: store.inspectorPresented ? "info.circle.fill" : "info.circle")
                .foregroundStyle(palette.textPrimary)
        }
        .accessibilityLabel(store.inspectorPresented ? "收起会话详情" : "会话详情")
        .accessibilityIdentifier("chat-inspector-button")
    }
}

/// Non-observed holder for scroll interaction state read only by event handlers.
final class HCScrollActivity {
    var isUserScrolling = false
}
