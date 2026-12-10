import SwiftUI
#if os(iOS)
import UIKit
#endif
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct ChatFeatureView: View {
    @Environment(AppStore.self) var store
    @Environment(SceneSession.self) var scene
    @Environment(\.hcPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    @Environment(\.hcScenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    #endif

    private typealias ScrollBottomBucket = HCChatScrollPolicy.BottomBucket

    private struct SearchJumpRequest: Equatable {
        let messageId: String
        let nonce: Int
    }

    /// Visible viewport slice (content coords), quantized by HCChatScrollPolicy.visibleBandQuantum (RFC-0003 P0-4).
    private struct VisibleBand: Equatable {
        let top: Int
        let bottom: Int
        let contentHeight: Int
    }

    @Namespace private var floatingGlassNS
    @State private var todosExpanded = false
    @State private var isContentUnderTopBar = false
    @State private var chatColumnHeight: CGFloat = 0
    @State private var composerHeight: CGFloat = 0
    /// Owns every programmatic movement of the list; the view only forwards events to it.
    @State var scroll = ChatScrollController()
    @State var viewport = SwiftUIChatViewportAdapter()
    @State private var lastAutoPaginatedOldestId: String?
    @State private var renderWindow = ChatRenderWindow()
    /// 窗口变化后要执行的滚动：新行进入视图树之后 `scrollTo` 才找得到它们。
    @State private var afterWindowChange: (() -> Void)?
    /// 打开会话时记住的阅读位置；窗口始终包含它，恢复位置时目标行已渲染。
    @State private var renderTargetId: String?
    @State var isSearchBarVisible = false
    @State var inChatSearchQuery = ""
    @State var cachedSearchMatchIds: [String] = []
    @State var activeSearchMatchIndex = 0
    @State private var isHardwareOrSoftwareKeyboardShown = false
    @State var isComposerFocused: Bool = false
    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }
    @FocusState var isSearchFieldFocused: Bool

    /// Coordinate space of the scroll content, shared by the row extents and the visible band.
    nonisolated private static let contentSpace = "chat-scroll-content"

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

    /// macOS: an empty, idle session lifts the composer to the middle of the column (#189).
    private var centersComposer: Bool {
        let loading = scene.activeSessionKey.map { store.loadingMessageKeys.contains($0) } ?? false
        return HCReadingColumnPolicy.centersComposer(
            isMac: HCReadingColumnPolicy.isMacPlatform,
            hasMessages: !scene.activeMessages.isEmpty,
            isLoading: loading,
            isStreaming: scene.activeReducer.shouldDisplayLiveTurn
        )
    }

    private var centeredComposerLift: CGFloat {
        guard centersComposer else { return 0 }
        return HCReadingColumnPolicy.centeredComposerLift(containerHeight: chatColumnHeight, composerHeight: composerHeight)
    }

    var horizontalPadding: CGFloat {
        #if os(iOS)
        if horizontalSizeClass == .regular { return 24 }
        // On iPhone Duo's 5.4" outer display with a vertical side toolbar, tighten side margins slightly.
        return toolbarVerticalEdge != nil ? 10 : 14
        #else
        return 24
        #endif
    }

    func requestSearchJump(to messageId: String) {
        updateRenderWindow({ $0.include(messageId, in: scene.activeMessages, sessionKey: scene.activeSessionKey) }) {
            scroll.perform(.searchJump(messageId: messageId))
        }
    }

    private var chatContentVStack: some View {
        VStack(spacing: 0) {
                if let key = scene.activeSessionKey, let wait = store.usageLimitWaits[key], let at = wait.resumeAt {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Label(HCUsageWaitText.message(resumeAt: at, now: context.date), systemImage: "hourglass")
                            .font(.caption).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.warning.opacity(0.12))
                    }
                }
                if let key = scene.activeSessionKey, store.runnerStates[key] == "running", !scene.activeReducer.shouldDisplayLiveTurn {
                    HStack(spacing: 10) {
                        Label(scene.isActiveSessionStopping ? "正在停止当前会话…" : "智能体正在执行…", systemImage: scene.isActiveSessionStopping ? "stop.circle" : "play.circle")
                            .font(.caption)
                            .foregroundStyle(scene.isActiveSessionStopping ? palette.warning : palette.textSecondary)
                        Spacer(minLength: 4)
                        Button {
                            HCHaptics.medium()
                            Task { await scene.stopActiveSession() }
                        } label: {
                            Label(scene.isActiveSessionStopping ? "停止中…" : "中断", systemImage: "stop.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(palette.danger)
                        .controlSize(.small)
                        .disabled(scene.isActiveSessionStopping)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                if !scene.activeTodos.isEmpty {
                    DisclosureGroup(isExpanded: $todosExpanded) {
                        ForEach(scene.activeTodos) { todo in
                            Label(todo.content, systemImage: todo.status == "completed" ? "checkmark.circle.fill" : (todo.status == "in_progress" ? "clock" : "circle"))
                                .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } label: {
                        HStack {
                            Text("任务进度 \(scene.activeTodos.filter { $0.status == "completed" }.count)/\(scene.activeTodos.count)")
                            ProgressView(value: Double(scene.activeTodos.filter { $0.status == "completed" }.count), total: Double(scene.activeTodos.count)).frame(width: 80)
                        }.font(.caption)
                    }.padding(12)
                }
                if isSearchBarVisible {
                    inChatSearchBar()
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                // Scope `ScrollViewReader` to the scroll surface and tag it with the session key so a
                // session switch hands the adapter a proxy bound to the live `ScrollView`. Recovery
                // remounts the surface through the adapter's `surfaceToken`; the controller keeps
                // its rebuild budget across that `.mount` (same session key).
                ScrollViewReader { proxy in
                    ScrollView {
                    LazyVStack(spacing: 16) {
                        if let key = scene.activeSessionKey, store.loadingMessageKeys.contains(key), scene.activeMessages.isEmpty {
                            ProgressView("正在加载会话消息…").frame(minHeight: 120)
                        } else if scene.activeMessages.isEmpty && !scene.activeReducer.shouldDisplayLiveTurn {
                            emptyConversationHero
                        } else {
                            let rendered = renderWindow.visible(scene.activeMessages, sessionKey: scene.activeSessionKey, including: renderTargetId)
                            if scene.activeHasMoreMessages || rendered.startIndex > 0 {
                                Button {
                                    loadOlderMessagesKeepingPosition()
                                } label: {
                                    HStack(spacing: 6) {
                                        if scene.isLoadingOlderMessages {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "clock.arrow.circlepath")
                                                .font(.caption)
                                        }
                                        Text(scene.isLoadingOlderMessages ? "正在加载更早消息…" : "加载更早消息")
                                            .font(.caption.weight(.medium))
                                    }
                                    .foregroundStyle(palette.textSecondary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .hcPaperCard(cornerRadius: 16)
                                }
                                .buttonStyle(.plain)
                                .disabled(scene.isLoadingOlderMessages)
                                .onAppear {
                                    // Automatic cursor-based pagination ONLY after the user actually scrolled up away from bottom,
                                    // deduplicated by oldest message ID so short conversations never enter a reload loop.
                                    // 本地放出只跟手指走：初始定位期间远离底部不算，否则打开时会一页页放满。
                                    guard !scene.isLoadingOlderMessages,
                                          scroll.isUserScrolling || (scroll.isFarFromBottom && (rendered.startIndex == 0 || (scroll.hasSettledInitialScroll && !scroll.isRestoringAnchor))),
                                          let oldestId = rendered.first?.id,
                                          oldestId != lastAutoPaginatedOldestId else {
                                        return
                                    }
                                    lastAutoPaginatedOldestId = oldestId
                                    loadOlderMessagesKeepingPosition()
                                }
                            }
                            ForEach(rendered) { message in
                                ChatMessageRow(message: message, state: ChatMessageRowState(message: message, store: store, scene: scene)).equatable()
                                    // One container per message so UI tests can address a row by id.
                                    .accessibilityElement(children: .contain)
                                    .accessibilityIdentifier("chat-message-\(message.id)")
                                    .id(message.id)
                                    .onScrollVisibilityChange(threshold: 0.01) { visible in
                                        viewport.tracker.setVisible(message.id, visible)
                                    }
                                    // Content-space extents only change with layout, not while scrolling.
                                    .onGeometryChange(for: CGRect.self) { geo in
                                        geo.frame(in: .named(Self.contentSpace))
                                    } action: { frame in
                                        viewport.tracker.setExtent(message.id, minY: frame.minY, maxY: frame.maxY)
                                    }
                            }
                            if scene.activeReducer.shouldDisplayLiveTurn {
                                if !store.wsConnected && scene.activeReducer.isActivelyRunning {
                                    Label("实时输出已中断，重连后将同步", systemImage: "wifi.slash")
                                        .font(.caption).foregroundStyle(palette.warning)
                                }
                                StreamingTurnRow(reducer: scene.activeReducer, isStopping: scene.isActiveSessionStopping)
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

                        // Keep bottom clearance inside the anchor itself instead of outer `.padding(.bottom, 16)`:
                        // `16pt LazyVStack spacing + 28pt anchor == 44pt`, matching the previous
                        // `16pt spacing + 12pt anchor + 16pt outer padding` visual clearance while ensuring
                        // `scrollTo(bottomAnchorId, anchor: .bottom)` lands at `distanceFromBottom == 0`
                        // instead of stopping 16pt short (beyond `followReArmThreshold == 14pt`).
                        Color.clear
                            .frame(height: 28)
                            .accessibilityHidden(true)
                            .id(SwiftUIChatViewportAdapter.bottomAnchorId)
                    }
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, 10)
                    .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
                    .frame(maxWidth: .infinity)
                    .coordinateSpace(.named(Self.contentSpace))
                }
                .hcSoftScrollEdge()
                .hcTopScrollEdgeBlur(isContentUnderBar: isContentUnderTopBar)
                .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 1 } action: { _, under in
                    isContentUnderTopBar = under
                }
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
                    scroll.handle(.scrollPhaseChanged(old: .init(oldPhase), new: .init(newPhase)))
                }
                .onScrollGeometryChange(for: VisibleBand.self) { geo in
                    let band = HCChatScrollPolicy.visibleVerticalBand(
                        contentOffsetY: geo.contentOffset.y,
                        containerHeight: geo.containerSize.height,
                        topInset: geo.contentInsets.top
                    )
                    return VisibleBand(
                        top: HCChatScrollPolicy.quantizedBandValue(band.top),
                        bottom: HCChatScrollPolicy.quantizedBandValue(band.bottom),
                        contentHeight: HCChatScrollPolicy.quantizedBandValue(geo.contentSize.height)
                    )
                } action: { _, band in
                    viewport.tracker.setViewport(
                        top: CGFloat(band.top),
                        bottom: CGFloat(band.bottom),
                        contentHeight: CGFloat(band.contentHeight)
                    )
                }
                .onScrollGeometryChange(for: ScrollBottomBucket?.self) { geo in
                    // Return `nil` before container layout so we skip emitting a synthetic bucket;
                    // `HCChatScrollPolicy.bottomBucket` keeps the same `containerHeight > 0` guard
                    // defensively for direct/non-view callers.
                    guard geo.containerSize.height > 0 else { return nil }
                    return HCChatScrollPolicy.bottomBucket(
                        contentOffsetY: geo.contentOffset.y,
                        contentHeight: geo.contentSize.height,
                        containerHeight: geo.containerSize.height,
                        topInset: geo.contentInsets.top
                    )
                } action: { _, bucket in
                    guard let bucket else { return }
                    scroll.handle(.bucketChanged(bucket))
                }
                .overlay(alignment: .bottom) {
                    // Only float RunStatusBar when the user scrolled away from the live turn at the bottom,
                    // preventing overlap with `StreamingTurnRow`'s own inline status indicator.
                    let showFloatingStatus = scene.activeReducer.shouldDisplayLiveTurn && !scroll.isNearBottom
                    let showsJumpButton = scroll.showsJumpToBottom
                    if showFloatingStatus || showsJumpButton {
                        HCGlassEffectGroup(spacing: 8) {
                            HStack(alignment: .center, spacing: 8) {
                                if showFloatingStatus {
                                    Button {
                                        scroll.perform(.followBottom)
                                    } label: {
                                        RunStatusBar(reducer: scene.activeReducer, isStopping: scene.isActiveSessionStopping)
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.capsule))
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                                }

                                Spacer(minLength: 4)

                                if showsJumpButton {
                                    Button {
                                        scroll.perform(.followBottom)
                                    } label: {
                                        ZStack(alignment: .topTrailing) {
                                            Image(systemName: "arrow.down")
                                                .hcScaledFont(size: 14, weight: .bold)
                                                .foregroundStyle(palette.textPrimary)
                                                .frame(width: 40, height: 40)
                                                .contentShape(Circle())

                                            if scroll.unseenCount > 0 {
                                                Text(scroll.unseenCount > 99 ? "99+" : "\(scroll.unseenCount)")
                                                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                                                    .contentTransition(.numericText())
                                                    .foregroundStyle(palette.onAccent)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1.5)
                                                    .background(Capsule().fill(palette.accent))
                                                    .offset(x: 4, y: -4)
                                            } else if scroll.hasUnseenBottomContent {
                                                Circle()
                                                    .fill(palette.accent)
                                                    .frame(width: 9, height: 9)
                                                    .offset(x: -4, y: 4)
                                            }
                                        }
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .hcLiquidGlass(in: Circle(), interactive: true, tinted: scroll.hasUnseenBottomContent || scroll.unseenCount > 0)
                                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                                    .accessibilityLabel(scroll.unseenCount > 0 ? "有 \(scroll.unseenCount) 条新消息，点击回到底部" : "快速回到底部最新消息")
                                }
                            }
                            .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
                            .padding(.horizontal, horizontalPadding)
                            .padding(.bottom, 8)
                            .frame(maxWidth: .infinity)
                        }
                        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: showFloatingStatus)
                    }
                }
                    .onAppear {
                        viewport.proxy = proxy
                        bindScrollEnvironment()
                        renderTargetId = rememberedAnchorId()
                        scroll.handle(.mount(sessionKey: scene.activeSessionKey))
                        if scene.activeSessionKey != nil {
                            HCInteractionTiming.endAfterFirstFrame(.sessionOpen, scope: scene.timingScope)
                        }
                    }
                    .onChange(of: renderWindow) { _, _ in
                        let action = afterWindowChange
                        afterWindowChange = nil
                        action?()
                    }
                    .onChange(of: scene.scrollToBottomTrigger) { _, _ in
                        scroll.handle(.userRequestedBottom)
                    }
                    .onChange(of: scene.contentPlacementTrigger) { _, _ in
                        scroll.handle(.placementRequested)
                    }
                    .onChange(of: scene.activeMessages.last?.id) { oldTailId, newTailId in
                        scroll.handle(.messagesArrived(oldTailId: oldTailId, newTailId: newTailId))
                        let tail = scene.activeMessages.last
                        if HCInteractionTimingPolicy.shouldEndMessageSendOnTailChange(
                            oldTailId: oldTailId,
                            newTailId: newTailId,
                            newTailIsFromAssistant: tail?.isFromMe,
                            matchesLocalPendingDraft: scene.isLocalOutgoingTailMessage(tail)
                        ) {
                            HCInteractionTiming.endAfterFirstFrame(.messageSend, scope: scene.timingScope)
                        }
                    }
                    .onChange(of: scene.activeFollowUps.count) { oldCount, newCount in
                        if HCInteractionTimingPolicy.shouldEndMessageSendOnFollowUpCountChange(
                            oldCount: oldCount,
                            newCount: newCount
                        ) {
                            HCInteractionTiming.endAfterFirstFrame(.messageSend, scope: scene.timingScope)
                        }
                    }
                    .onChange(of: scene.activeReducer.isStreaming) { _, streaming in
                        scroll.handle(.streamingChanged(isStreaming: streaming))
                    }
                    .onChange(of: reduceMotion) { _, value in
                        Self.syncReduceMotion(value, viewport: viewport, scroll: scroll)
                    }
                    .onChange(of: isKeyboardActive) { _, active in
                        store.isChatKeyboardActive = active
                        scroll.handle(.keyboardChanged(isActive: active))
                    }
                }
                // One scroll surface per session; the adapter's token remounts it to recover a
                // stranded LazyVStack (#44/#58/#136).
                .id("\(scene.activeSessionKey ?? "no-session")#\(viewport.surfaceToken)")

                // Multi-task delegated background work items strip above composer
                if !scene.activeSessionDelegations.isEmpty || scene.workspaceWorkItemsError != nil {
                    DelegatedTasksStripView()
                        .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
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
                .frame(maxWidth: HCReadingColumnPolicy.composerMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
                .padding(.horizontal, composerHorizontalPadding)
                .padding(.top, 4)
                .padding(.bottom, isKeyboardActive ? 4 : 0)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
                .padding(.bottom, centeredComposerLift)
                .frame(maxWidth: .infinity)
                .background(palette.canvas.ignoresSafeArea(edges: .bottom))
                .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: centersComposer)
                .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: scene.activeFollowUps.count)
            }
            .background(palette.canvas.ignoresSafeArea())
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatColumnHeight = $0 }
            .onChange(of: scroll.scrollActionCount) { _, _ in
                HCHaptics.light()
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                switch phase {
                case .background:
                    // Capture the reading position before iOS may reclaim rows or the process.
                    scroll.handle(.sceneEnteredBackground)
                case .inactive:
                    scroll.handle(.sceneBecameInactive)
                case .active:
                    scroll.handle(.sceneBecameActive)
                }
            }
            .onChange(of: appLock.isLocked, initial: true) { _, locked in
                scroll.handle(.lockChanged(isLocked: locked))
            }
            .onChange(of: scene.activeSessionKey) { oldKey, _ in
                // Save the outgoing session's reading row (unless the mount already did), then
                // clear search/pagination chrome for the new session.
                scroll.handle(.sessionWillChange(oldKey: oldKey))
                lastAutoPaginatedOldestId = nil
                afterWindowChange = nil
                renderTargetId = rememberedAnchorId()
                isSearchBarVisible = false
                inChatSearchQuery = ""
                cachedSearchMatchIds = []
            }
            .onChange(of: scene.activeReducer.partialText.count) { _, _ in
                // Native `.defaultScrollAnchor(.bottom, for: .sizeChanges)` keeps the bottom pinned;
                // a token delta only marks unread content while scrolled up.
                scroll.handle(.streamDeltaArrived)
            }
            .onChange(of: scene.activeReducer.steps.count) { _, _ in
                scroll.handle(.streamDeltaArrived)
            }
            .onChange(of: store.focusComposerTrigger) { _, _ in
                isComposerFocused = true
            }
            .task(id: scene.selectedWorkspaceJid) {
                if let wsJid = scene.selectedWorkspaceJid {
                    await scene.accountSession?.loadWorkspaceWorkItems(workspaceJid: wsJid)
                }
            }
            .onChange(of: WorkItemsMessageRefreshTrigger(sessionKey: scene.activeSessionKey, messageCount: scene.activeMessages.count)) { old, new in
                if new.shouldRefresh(after: old), let wsJid = scene.selectedWorkspaceJid, scene.selectedWorkspace?.workMode == "multi" {
                    Task { [account = scene.accountSession] in await account?.loadWorkspaceWorkItems(workspaceJid: wsJid) }
                }
            }
            .onDisappear {
                // Leaving the conversation (back to the list, switching tabs) keeps the spot.
                scroll.handle(.disappeared)
                store.isChatKeyboardActive = false
            }
    }

    var body: some View {
        chatContentVStack
            .overlay(alignment: .top) { ChatReconnectBanner() }
            .navigationTitle(scene.selectedSession?.name ?? "HappyClaw")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(horizontalSizeClass == .compact ? .hidden : .automatic, for: .tabBar)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            isHardwareOrSoftwareKeyboardShown = HCKeyboardFramePolicy.coversComposer(note)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isHardwareOrSoftwareKeyboardShown = false
        }
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    scene.showQuickSwitcher = true
                } label: {
                    VStack(spacing: 1) {
                        HStack(spacing: 4) {
                            Text(scene.selectedSession?.name ?? "新对话")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.textMuted)
                        }
                        HStack(spacing: 4) {
                            Text(scene.selectedWorkspace?.name ?? "HappyClaw")
                                .font(.caption2)
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(1)
                            if !store.wsConnected {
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
                if scene.selectedWorkspace != nil {
                    Button {
                        HCHaptics.light()
                        scene.showWorkspaceFilesSheet = true
                    } label: {
                        Image(systemName: "folder")
                            .foregroundStyle(palette.textPrimary)
                    }
                    .accessibilityLabel("工作区文件与 Git 变更").accessibilityIdentifier("chat-files-button")
                }

                // 检查器的一键入口：原来只能从「更多」菜单里点，菜单收起动画结束后才开始呈现，
                // 体感就是「点了没反应」。菜单里的入口保留。
                if scene.activeSessionKey != nil {
                    inspectorToolbarButton()
                }

                Menu {
                    if let wsJid = scene.selectedWorkspaceJid, let session = scene.selectedSession {
                        Button {
                            HCHaptics.selection()
                            Task { await store.togglePinSession(workspaceJid: wsJid, session: session) }
                        } label: {
                            Label(
                                session.isPinned ? "取消置顶当前会话" : "置顶当前会话",
                                systemImage: session.isPinned ? "pin.slash" : "pin"
                            )
                        }

                        if scene.selectedWorkspace?.readOnly != true, session.isImBindable {
                            Button {
                                HCHaptics.light()
                                scene.imBindingTarget = .session(
                                    workspaceJid: wsJid,
                                    sessionId: session.id,
                                    sessionName: session.name
                                )
                            } label: {
                                let count = (session.linkedImGroups ?? []).count
                                Label(
                                    count > 0 ? "飞书 / IM 绑定（已绑 \(count)）" : "飞书 / IM 会话绑定",
                                    systemImage: "paperplane"
                                )
                            }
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
                        openInspectorFromMenu()
                    } label: {
                        if let usage = scene.activeContextUsage, let pct = usage.percentage {
                            Label("会话详情（上下文 \(Int(pct.rounded()))%）", systemImage: "info.circle")
                        } else {
                            Label("会话详情与导出", systemImage: "info.circle")
                        }
                    }

                    Button(role: .destructive) {
                        HCHaptics.medium()
                        guard let key = scene.activeSessionKey else { return }
                        Task { @MainActor in
                            await HCMenuPresentation.waitForDismissal()
                            guard scene.activeSessionKey == key, !AppLockCoordinator.shared.isLocked else { return }
                            scene.contextResetTarget = key
                        }
                    } label: {
                        Label("清空会话上下文", systemImage: "arrow.counterclockwise")
                    }

                    if let ws = scene.selectedWorkspace, ws.executionMode != "container", ws.readOnly != true {
                        Button {
                            HCHaptics.light()
                            Task {
                                await store.openWorkspaceDirectoryOnHost(
                                    workspaceJid: ws.jid,
                                    sessionId: scene.selectedSessionId
                                )
                            }
                        } label: {
                            Label("在宿主机打开工作目录", systemImage: "arrow.up.forward.app")
                        }
                    }

                    if let wsJid = scene.selectedWorkspaceJid {
                        Divider()
                        Button {
                            HCHaptics.light()
                            scene.newSessionWorkspaceJid = wsJid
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
            get: { scene.showWorkspaceFilesSheet ? scene.selectedWorkspace : nil },
            set: {
                if $0 == nil {
                    scene.showWorkspaceFilesSheet = false
                    scene.pendingFilesBrowserSubpath = ""
                }
            }
        )) { ws in
            WorkspaceFilesBrowserSheet(
                workspace: ws,
                sessionId: scene.selectedSessionId,
                initialSubpath: scene.pendingFilesBrowserSubpath
            )
        }
        .sheet(isPresented: Binding(
            get: { scene.showQuickSwitcher },
            set: { scene.showQuickSwitcher = $0 }
        ), onDismiss: {
            if let jid = store.deferredSessionCreationWorkspaceJid {
                store.deferredSessionCreationWorkspaceJid = nil
                scene.newSessionWorkspaceJid = jid
            }
        }) {
            QuickWorkspaceSwitcherSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 440, idealHeight: 560)
        }
    }

    /// Keeps both `SwiftUIChatViewportAdapter` and `ChatScrollController` synchronized when the
    /// user toggles Accessibility Reduce Motion mid-session without remounting the scroll surface.
    static func syncReduceMotion(
        _ value: Bool,
        viewport: SwiftUIChatViewportAdapter,
        scroll: ChatScrollController
    ) {
        viewport.reduceMotion = { value }
        scroll.environment.reduceMotion = { value }
    }

    /// Wires the controller to this view's live state; closures read it when the controller asks.
    private func bindScrollEnvironment() {
        let scene = scene
        let store = store
        viewport.tailMessageId = { scene.activeMessages.last?.id }
        scroll.attach(viewport)
        scroll.environment = ChatScrollEnvironment(
            messages: { scene.activeMessages },
            activeSessionKey: { scene.activeSessionKey },
            hasTrailingNonMessageContent: { scene.activeReducer.shouldDisplayLiveTurn || store.chatError != nil },
            isStreaming: { scene.activeReducer.isStreaming },
            initialPlacement: { store.initialScrollPlacement(for: $0) },
            rememberAnchor: { store.rememberReadAnchor($0, for: $1) },
            messagesForSession: { store.messagesBySessionKey[$0] ?? [] },
            reduceMotion: { [reduceMotion] in reduceMotion }
        )
        Self.syncReduceMotion(reduceMotion, viewport: viewport, scroll: scroll)
        #if os(macOS)
        scroll.environment.allowsIdleDeceleration = true
        #endif
    }

    private func rememberedAnchorId() -> String? {
        guard let key = scene.activeSessionKey,
              case let .anchor(id) = store.initialScrollPlacement(for: key) else { return nil }
        return id
    }

    /// 改窗口；窗口真的变了就等新行进入视图树（`onChange(of: renderWindow)`）再执行 `then`。
    private func updateRenderWindow(_ mutate: (inout ChatRenderWindow) -> Void, then: @escaping () -> Void) {
        var next = renderWindow
        mutate(&next)
        guard next != renderWindow else { return then() }
        afterWindowChange = then
        renderWindow = next
    }

    /// Loads an older page and keeps the row the reader was looking at in place.
    private func loadOlderMessagesKeepingPosition() {
        let anchorId = viewport.topVisibleId(in: scene.activeMessages)
        let ticket = scroll.beginPagination()
        let key = scene.activeSessionKey
        // 本地还有未渲染的更早消息时先放出它们，不走网络。
        let keepPosition = { if let anchorId { scroll.finishPagination(ticket, anchorId: anchorId) } }
        if renderWindow.hiddenCount(scene.activeMessages, sessionKey: key, including: renderTargetId) > 0 {
            updateRenderWindow({ $0.revealOlder(scene.activeMessages, sessionKey: key, including: renderTargetId) }, then: keepPosition)
            return
        }
        Task {
            await scene.loadOlderMessages()
            guard scene.activeSessionKey == key else { return }
            updateRenderWindow({ $0.revealAll(scene.activeMessages, sessionKey: key) }, then: keepPosition)
        }
    }

}
