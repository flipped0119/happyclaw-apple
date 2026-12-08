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

    private typealias ScrollBottomBucket = HCChatScrollPolicy.BottomBucket

    private struct SearchJumpRequest: Equatable {
        let messageId: String
        let nonce: Int
    }

    /// The visible slice of the viewport in content coordinates, rounded to whole points so the
    /// scroll-geometry action only fires when it actually moves.
    private struct VisibleBand: Equatable {
        let top: Int
        let bottom: Int
        let contentHeight: Int
    }

    @Namespace private var floatingGlassNS
    @State private var todosExpanded = false
    @State private var isNearBottom = true
    /// Scroll phase is only consulted from callbacks, never rendered. Keeping it in a plain
    /// reference box stops every drag start/end from re-evaluating the whole chat body.
    @State private var scrollActivity = HCScrollActivity()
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
    /// Coordinates `scenePhase` and App Lock so foreground recovery runs once the scene is both
    /// active and unlocked (Face ID can clear `isLocked` while the scene is still `.inactive`).
    @State private var foregroundRecoveryState = HCChatForegroundRecoveryState()
    /// Arbitrates foreground verification vs. stranded-viewport recovery and enforces a shared
    /// consecutive rebuild cap so only one recovery path owns the scroll surface at a time.
    @State private var surfaceRecovery = HCChatSurfaceRecoveryArbitrator()
    /// Verifies that a non-following reader's viewport still has visible rows after returning
    /// from background / App Lock; rebuilds and re-anchors only if the viewport came back blank.
    @State private var foregroundVerificationTask: Task<Void, Never>?
    /// Bumped after a real background→foreground / App Lock recovery so the message `ScrollView`
    /// is rebuilt instead of resuming a stale `contentOffset`.
    @State private var scrollSurfaceGeneration = 0
    /// Set by a foreground rebuild so the rebuilt `ScrollViewReader` settles straight to the
    /// bottom on mount rather than re-reading an anchor.
    @State private var forceBottomOnNextSurfaceMount = false
    /// Set by any foreground / stranded rebuild: the next surface mount belongs to the same
    /// recovery, so it keeps the shared rebuild budget instead of starting a fresh one.
    @State private var isRecoveryRebuildPending = false
    /// Asks the mounted surface (which owns the live `ScrollViewProxy`) to settle at the bottom
    /// without tearing it down; bumped from handlers outside the `ScrollViewReader`.
    @State private var surfaceBottomSettleRequest = 0
    /// Session key currently owned by the mounted scroll surface, used to save the outgoing
    /// session's reading anchor exactly once before `visibleRowTracker` is reset.
    @State private var mountedSurfaceSessionKey: String?
    @State private var pendingSearchJump: SearchJumpRequest?
    @State private var searchJumpNonce = 0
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

    /// 「更多」菜单里的「会话详情」入口。菜单本身也是一次呈现，收起动画结束前
    /// 设置 `inspectorPresented` 时检查器 sheet 会被系统丢弃，状态却停在 true，
    /// 于是检查器不显示、下一次点工具栏按钮反而把它「关掉」。这里只做打开，
    /// 并等菜单收起后再呈现。
    private func openInspectorFromMenu() {
        HCHaptics.light()
        guard !store.inspectorPresented else { return }
        let key = store.activeSessionKey
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(HCMenuPresentation.dismissDelayMilliseconds))
            guard store.activeSessionKey == key, !store.inspectorPresented else { return }
            HCInteractionTiming.begin(.inspectorOpen)
            store.inspectorPresented = true
        }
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

    private func requestSearchJump(to messageId: String) {
        searchJumpNonce &+= 1
        pendingSearchJump = SearchJumpRequest(messageId: messageId, nonce: searchJumpNonce)
    }

    private var shouldShowJumpToBottomButton: Bool {
        let hasContent = !store.activeMessages.isEmpty || store.activeReducer.shouldDisplayLiveTurn
        return HCChatScrollPolicy.shouldShowJumpToBottomButton(
            hasContent: hasContent,
            isWithinReArmOfBottom: isWithinReArmOfBottom,
            isFarFromBottom: isFarFromBottom,
            isFollowingBottom: scrollFollowLatch.isFollowing,
            isSettlingToBottom: placement.isSettlingToBottom
        )
    }

    private var chatContentVStack: some View {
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

                // Scope `ScrollViewReader` to the scroll surface and tag it with `.id(...)` so
                // every session switch or foreground recovery rebuild receives a fresh `proxy`
                // bound to the live `ScrollView`, never an orphaned proxy from a torn-down surface.
                let surfaceGeneration = scrollSurfaceGeneration
                let surfaceContentSpace = "\(Self.contentSpace)#\(surfaceGeneration)"
                ScrollViewReader { proxy in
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
                                ChatMessageRow(message: message, state: ChatMessageRowState(message: message, store: store)).equatable()
                                    // One container per message so UI tests can address a row by id.
                                    .accessibilityElement(children: .contain)
                                    .accessibilityIdentifier("chat-message-\(message.id)")
                                    .id(message.id)
                                    .onScrollVisibilityChange(threshold: 0.01) { visible in
                                        guard surfaceGeneration == scrollSurfaceGeneration else { return }
                                        visibleRowTracker.setVisible(message.id, visible)
                                    }
                                    // Content-space extents only change with layout, not while scrolling.
                                    .onGeometryChange(for: CGRect.self) { geo in
                                        geo.frame(in: .named(surfaceContentSpace))
                                    } action: { frame in
                                        guard surfaceGeneration == scrollSurfaceGeneration else { return }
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

                        // Keep bottom clearance inside the anchor itself instead of outer `.padding(.bottom, 16)`:
                        // `16pt LazyVStack spacing + 28pt anchor == 44pt`, matching the previous
                        // `16pt spacing + 12pt anchor + 16pt outer padding` visual clearance while ensuring
                        // `proxy.scrollTo(bottomAnchorID, anchor: .bottom)` lands at `distanceFromBottom == 0`
                        // instead of stopping 16pt short (beyond `followReArmThreshold == 14pt`).
                        Color.clear
                            .frame(height: 28)
                            .accessibilityHidden(true)
                            .id(bottomAnchorID)
                    }
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, 10)
                    .frame(maxWidth: 860)
                    .frame(maxWidth: .infinity)
                    .coordinateSpace(.named(surfaceContentSpace))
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
                    let band = HCChatScrollPolicy.visibleVerticalBand(
                        contentOffsetY: geo.contentOffset.y,
                        containerHeight: geo.containerSize.height,
                        topInset: geo.contentInsets.top
                    )
                    return VisibleBand(
                        top: Int(band.top.rounded()),
                        bottom: Int(band.bottom.rounded()),
                        contentHeight: Int(geo.contentSize.height.rounded())
                    )
                } action: { _, band in
                    guard surfaceGeneration == scrollSurfaceGeneration else { return }
                    visibleRowTracker.setViewport(top: CGFloat(band.top), bottom: CGFloat(band.bottom), contentHeight: CGFloat(band.contentHeight))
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
                    guard surfaceGeneration == scrollSurfaceGeneration, let bucket else { return }
                    handleScrollBucketChange(bucket)
                    // Sole geometry-driven repin entry point: if following the bottom and late
                    // `LazyVStack` row measurement shifts content height below the viewport,
                    // re-pin within the bounded budget (never during an active bottom settle).
                    if bucket.isWithinReArm {
                        scrollActivity.repinBudget.reset()
                    } else if !placement.isSettlingToBottom,
                              HCChatScrollPolicy.shouldRepinToBottom(
                                  isWithinReArm: bucket.isWithinReArm,
                                  isStranded: bucket.isStranded,
                                  isFollowingBottom: scrollFollowLatch.isFollowing,
                                  isUserScrolling: scrollActivity.isUserScrolling,
                                  hasSettledInitialScroll: hasSettledInitialSessionScroll,
                                  isProgrammaticJump: isProgrammaticJump || isRestoringAnchor
                              ) {
                        let contentHeight = visibleRowTracker.measuredContentHeight ?? 1
                        if scrollActivity.repinBudget.consumeIfAllowed(contentHeight: contentHeight) {
                            repinToBottom(proxy: proxy)
                        }
                    }
                    // Safety net for the blank chat: content exists but the viewport sits entirely
                    // outside it. Re-anchor at the newest message unless a finger is on the list,
                    // an active bottom settle or programmatic jump is in flight, or a remembered-
                    // anchor restore owns its own fallback.
                    if bucket.isStranded,
                       !scrollActivity.isUserScrolling,
                       !store.activeMessages.isEmpty,
                       !isRestoringAnchor,
                       !placement.isSettlingToBottom,
                       !isProgrammaticJump {
                        recoverStrandedViewport(proxy: proxy)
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
                                        jumpToBottomAndSettle(proxy: proxy)
                                    } label: {
                                        RunStatusBar(reducer: store.activeReducer, isStopping: store.isActiveSessionStopping)
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.capsule))
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                                }

                                Spacer(minLength: 4)

                                if shouldShowJumpToBottomButton {
                                    Button {
                                        jumpToBottomAndSettle(proxy: proxy)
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
                    .onAppear {
                        mountScrollSurface(proxy: proxy)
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
                        clearCurrentReadAnchor()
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
                            settleInitialScrollToBottom(proxy: proxy)
                        case .animateToBottom:
                            scrollToBottomWithSettle(proxy: proxy, animated: true)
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
                            applyInitialPlacement(proxy: proxy)
                        case .followBottom:
                            let tailId = store.activeMessages.last?.id
                            if tailId != lastSeenTailMessageId {
                                lastSeenTailMessageId = tailId
                                scrollToBottomWithSettle(proxy: proxy, animated: true)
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
                                settleInitialScrollToBottom(proxy: proxy)
                            case .applyInitialPlacement:
                                applyInitialPlacement(proxy: proxy)
                            }
                        case .animateToBottom:
                            if scrollFollowLatch.isFollowing {
                                scrollToBottomWithSettle(proxy: proxy, animated: true)
                            } else if appended > 0 {
                                hasUnseenBottomContent = true
                                unseenBottomMessageCount += appended
                            }
                        }
                    }
                    .onChange(of: store.activeReducer.isStreaming) { _, streaming in
                        guard scrollFollowLatch.isFollowing, !scrollActivity.isUserScrolling else { return }
                        if !streaming {
                            // Clear any exhausted repin budget at stream completion and land flush at the
                            // bottom so marathon streaming replies cannot finish parked slightly short.
                            scrollActivity.repinBudget.reset()
                        }
                        scrollToBottom(proxy: proxy, animated: false)
                    }
                    .onChange(of: isKeyboardActive) { _, active in
                        store.isChatKeyboardActive = active
                        guard active && isNearBottom else { return }
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(100))
                            scrollToBottom(proxy: proxy, animated: true)
                        }
                    }
                    .onChange(of: pendingSearchJump) { _, request in
                        guard let request else { return }
                        jumpToSearchMatch(request.messageId, proxy: proxy)
                    }
                    .onChange(of: surfaceBottomSettleRequest) { _, _ in
                        settleInitialScrollToBottom(proxy: proxy)
                    }
                }
                // One scroll surface per session and per foreground recovery: a new session or a
                // rebuild after resume mounts a fresh `ScrollViewReader` + `ScrollView` pair.
                .id("\(store.activeSessionKey ?? "no-session")#\(scrollSurfaceGeneration)")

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
            .onChange(of: store.activeSessionKey) { oldKey, _ in
                // Save against the outgoing session if `mountScrollSurface` has not already saved it
                // and reset the tracker, then clear search/pagination chrome for the new session.
                if let oldKey, oldKey == mountedSurfaceSessionKey {
                    rememberReadAnchor(sessionKey: oldKey, messages: store.messagesBySessionKey[oldKey] ?? [])
                    mountedSurfaceSessionKey = nil
                }
                foregroundVerificationTask?.cancel()
                foregroundVerificationTask = nil
                surfaceRecovery.resetForSessionOrBackground()
                lastAutoPaginatedOldestId = nil
                isSearchBarVisible = false
                inChatSearchQuery = ""
                cachedSearchMatchIds = []
            }
            .onChange(of: store.activeReducer.partialText.count) { _, _ in
                guard store.activeReducer.isStreaming else { return }
                // Native `.defaultScrollAnchor(.bottom, for: .sizeChanges)` keeps the bottom pinned at 120Hz;
                // never fire fighting `proxy.scrollTo` calls on every token delta. Only mark unread when scrolled up.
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
                // Leaving the conversation (back to the list, switching tabs) — keep the spot
                // against the session that actually owns this scroll surface.
                if let key = mountedSurfaceSessionKey {
                    rememberReadAnchor(sessionKey: key, messages: store.messagesBySessionKey[key] ?? [])
                    mountedSurfaceSessionKey = nil
                }
                cancelPendingPlacement()
                store.isChatKeyboardActive = false
            }
    }

    var body: some View {
        chatContentVStack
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

                        if store.selectedWorkspace?.readOnly != true, session.isImBindable {
                            Button {
                                HCHaptics.light()
                                store.imBindingTarget = .session(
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
                        if let usage = store.activeContextUsage, let pct = usage.percentage {
                            Label("会话详情（上下文 \(Int(pct.rounded()))%）", systemImage: "info.circle")
                        } else {
                            Label("会话详情与导出", systemImage: "info.circle")
                        }
                    }

                    Button(role: .destructive) {
                        HCHaptics.medium()
                        guard let key = store.activeSessionKey else { return }
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(HCMenuPresentation.dismissDelayMilliseconds))
                            guard store.activeSessionKey == key, !AppLockCoordinator.shared.isLocked else { return }
                            store.contextResetTarget = key
                        }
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
                            requestSearchJump(to: targetId)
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
                    requestSearchJump(to: matches[next])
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
                    requestSearchJump(to: matches[next])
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
        #if os(macOS)
        let allowIdleDeceleration = true
        #else
        let allowIdleDeceleration = false
        #endif
        let isProgrammaticPlacement = placement.isSettlingToBottom
            || isRestoringAnchor
            || isProgrammaticJump
            || scrollActivity.isRepinning
        let result = HCChatScrollPolicy.resolveUserScrollPhase(
            wasUserScrolling: scrollActivity.isUserScrolling,
            oldPhase: Self.scrollPhaseKind(oldPhase),
            newPhase: Self.scrollPhaseKind(newPhase),
            allowIdleDeceleration: allowIdleDeceleration,
            isProgrammaticPlacement: isProgrammaticPlacement
        )
        scrollActivity.isUserScrolling = result.isUserScrolling
        switch result.transition {
        case .none:
            break
        case .began:
            cancelPendingPlacement()
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .userScrollBegin)
        case .ended:
            let isStranded = visibleRowTracker.viewportOverlapsContent == false
            let atBottom = !isStranded && (
                isWithinReArmOfBottom
                    || (visibleRowTracker.distanceFromBottom.map { $0 <= HCChatScrollPolicy.followReArmThreshold } ?? false)
            )
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(
                current: scrollFollowLatch,
                event: .userScrollEnd(isAtBottom: atBottom)
            )
            let near = scrollFollowLatch.isFollowing
            if isNearBottom != near {
                isNearBottom = near
                if near { hasUnseenBottomContent = false }
            }
            // Persist the reading anchor as soon as a user scroll gesture settles so a hard
            // termination (without `.background` or `.onDisappear`) still restores accurately.
            rememberCurrentReadAnchor()
        }
    }

    private static func scrollPhaseKind(_ phase: ScrollPhase) -> HCChatScrollPolicy.ScrollPhaseKind {
        switch phase {
        case .idle:
            return .idle
        case .tracking:
            return .tracking
        case .interacting:
            return .interacting
        case .decelerating:
            return .decelerating
        case .animating:
            return .animating
        @unknown default:
            return .idle
        }
    }

    private func repinToBottom(proxy: ScrollViewProxy) {
        let token = scrollActivity.beginRepin()
        let task = Task { @MainActor in
            defer { scrollActivity.finishRepin(token: token) }
            await Task.yield()
            while !Task.isCancelled,
                  scrollActivity.isCurrentRepin(token),
                  scrollFollowLatch.isFollowing,
                  !scrollActivity.isUserScrolling,
                  !placement.isSettlingToBottom,
                  !isProgrammaticJump,
                  !isRestoringAnchor
            {
                scrollToBottom(proxy: proxy, animated: false)
                try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.repinCheckIntervalMs))
                guard !Task.isCancelled,
                      scrollActivity.isCurrentRepin(token),
                      scrollFollowLatch.isFollowing,
                      !scrollActivity.isUserScrolling,
                      !placement.isSettlingToBottom,
                      !isProgrammaticJump,
                      !isRestoringAnchor else { return }
                if let distance = visibleRowTracker.distanceFromBottom {
                    let isStranded = visibleRowTracker.viewportOverlapsContent == false
                    syncBottomState(distanceFromBottom: distance, isStranded: isStranded)
                    if !isStranded, distance <= HCChatScrollPolicy.followReArmThreshold {
                        scrollActivity.repinBudget.reset()
                        return
                    }
                }
                let contentHeight = visibleRowTracker.measuredContentHeight ?? 1
                guard scrollActivity.repinBudget.consumeIfAllowed(contentHeight: contentHeight) else {
                    return
                }
            }
        }
        scrollActivity.attachRepinTask(task, for: token)
    }

    private func handleScrollBucketChange(_ bucket: ScrollBottomBucket) {
        if !isRecoveryRebuildPending, !bucket.isStranded, visibleRowTracker.hasVisibleRows {
            surfaceRecovery.markViewportVisible()
        }
        if isWithinReArmOfBottom != bucket.isWithinReArm {
            isWithinReArmOfBottom = bucket.isWithinReArm
        }
        if isFarFromBottom != bucket.isFarFromBottom {
            isFarFromBottom = bucket.isFarFromBottom
        }
        let streaming = store.activeReducer.isStreaming
        let representativeDistance: CGFloat = bucket.isWithinReArm
            ? 0
            : (bucket.isFarFromBottom ? HCChatScrollPolicy.streamingBottomDetectionThreshold + 1 : HCChatScrollPolicy.followReArmThreshold + 1)

        let nextLatch: HCChatScrollPolicy.FollowLatch
        if scrollActivity.isUserScrolling {
            nextLatch = HCChatScrollPolicy.resolveFollow(
                current: scrollFollowLatch,
                event: .geometryChanged(
                    distanceFromBottom: representativeDistance,
                    isStreaming: streaming,
                    isUserInteracting: true
                )
            )
        } else if bucket.isWithinReArm, !isRestoringAnchor {
            nextLatch = HCChatScrollPolicy.resolveFollow(
                current: scrollFollowLatch,
                event: .reset
            )
        } else {
            nextLatch = scrollFollowLatch
        }
        if scrollFollowLatch != nextLatch {
            scrollFollowLatch = nextLatch
        }

        let near = scrollFollowLatch.isFollowing
        if isNearBottom != near {
            isNearBottom = near
            if near {
                hasUnseenBottomContent = false
            }
        }
    }

    private func scrollWithoutAnimation(_ proxy: ScrollViewProxy, to id: some Hashable, anchor: UnitPoint) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            proxy.scrollTo(id, anchor: anchor)
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated && !reduceMotion {
            withAnimation(.easeOut(duration: 0.20)) {
                proxy.scrollTo(bottomAnchorID, anchor: .bottom)
            }
        } else {
            scrollWithoutAnimation(proxy, to: bottomAnchorID, anchor: .bottom)
        }
    }

    /// Single clean scroll without a 70ms hard second yank (eliminates double-jump viewport jitter).
    private func scrollToBottomWithSettle(proxy: ScrollViewProxy, animated: Bool) {
        scrollToBottom(proxy: proxy, animated: animated)
    }

    /// Called when a fresh `ScrollViewReader` + `ScrollView` surface mounts (initial appearance,
    /// session switch, or foreground recovery rebuild). Guarantees `proxy` belongs to the live
    /// scroll view before initiating placement.
    private func mountScrollSurface(proxy: ScrollViewProxy) {
        if let previousKey = mountedSurfaceSessionKey,
           previousKey != store.activeSessionKey {
            rememberReadAnchor(
                sessionKey: previousKey,
                messages: store.messagesBySessionKey[previousKey] ?? []
            )
        }
        mountedSurfaceSessionKey = store.activeSessionKey
        let forceBottom = forceBottomOnNextSurfaceMount
        forceBottomOnNextSurfaceMount = false
        if isRecoveryRebuildPending {
            isRecoveryRebuildPending = false
        } else {
            // A fresh mount (first appearance, navigation return, session switch) starts a new
            // recovery budget; a recovery rebuild keeps sharing the current one.
            surfaceRecovery.resetForSessionOrBackground()
        }
        visibleRowTracker.reset()
        resetScrollStateForSessionSwitch()
        guard !store.activeMessages.isEmpty else { return }
        if forceBottom {
            settleInitialScrollToBottom(proxy: proxy)
        } else {
            applyInitialPlacement(proxy: proxy)
        }
    }

    /// After returning to the chat (foreground, or unlocking App Lock):
    /// - Followers rebuild the scroll surface and settle at the newest message, so a stale
    ///   `contentOffset` cannot leave a blank viewport.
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
                rebuildScrollSurface(forceBottom: true)
            } else {
                settleToBottomWithoutRebuild()
            }
        case .verifyVisibleOrRebuild:
            verifyForegroundViewport()
        }
    }

    /// Tears down the `ScrollViewReader` + `ScrollView` pair; the replacement's `onAppear`
    /// (`mountScrollSurface`) runs placement with the fresh proxy, so no settle budget is burned
    /// against a detached proxy before it mounts.
    private func rebuildScrollSurface(forceBottom: Bool) {
        foregroundVerificationTask?.cancel(); foregroundVerificationTask = nil
        cancelPendingPlacement(); visibleRowTracker.reset()
        forceBottomOnNextSurfaceMount = forceBottom
        isRecoveryRebuildPending = true
        scrollSurfaceGeneration &+= 1
    }

    /// Checks a scrolled-up reader's viewport after background / App Lock. Rows visibly on screen
    /// keep the position untouched; a blank viewport is rebuilt and re-anchored (remembered
    /// anchor, falling back to the newest message) within the shared rebuild budget.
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
                        // Not `rebuildScrollSurface`: it would cancel this very task. The
                        // `defer` above clears the handle as this returns.
                        cancelPendingPlacement(keepForegroundVerification: true)
                        forceBottomOnNextSurfaceMount = false
                        isRecoveryRebuildPending = true
                        scrollSurfaceGeneration &+= 1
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
    private func jumpToSearchMatch(_ messageId: String, proxy: ScrollViewProxy) {
        cancelPendingPlacement()
        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .userScrollBegin)
        isNearBottom = false
        isProgrammaticJump = true
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(messageId, anchor: .center)
        }
        programmaticJumpTask?.cancel()
        programmaticJumpTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            // `.onScrollGeometryChange` is edge-triggered: if the animated jump landed in
            // unmaterialized or stranded space, perform one bounded non-animated retry toward
            // the searched message rather than resetting follow-bottom and losing the match.
            switch HCChatScrollPolicy.resolvePostSearchJump(
                viewportOverlapsContent: visibleRowTracker.viewportOverlapsContent,
                hasVisibleRows: visibleRowTracker.hasVisibleRows,
                hasMessages: !store.activeMessages.isEmpty,
                isUserScrolling: scrollActivity.isUserScrolling,
                hasTrailingNonMessageContent: hasTrailingNonMessageContent
            ) {
            case .keepPosition:
                isProgrammaticJump = false
            case .retryTargetCenter:
                scrollWithoutAnimation(proxy, to: messageId, anchor: .center)
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                isProgrammaticJump = false
                if isGeometryStranded, !scrollActivity.isUserScrolling {
                    syncBottomState(distanceFromBottom: visibleRowTracker.distanceFromBottom, isStranded: true)
                }
            }
        }
    }

    /// Stops whatever placement is still landing (an initial settle, remembered-anchor restore,
    /// or deferred repin). Every explicit scroll intent calls it first so retries cannot fight it.
    private func cancelPendingPlacement(keepForegroundVerification: Bool = false) {
        if !keepForegroundVerification {
            foregroundVerificationTask?.cancel()
            foregroundVerificationTask = nil
            surfaceRecovery.endForegroundVerification()
        }
        pendingFollowScrollTask?.cancel()
        pendingFollowScrollTask = nil
        scrollActivity.cancelRepin()
        placement.cancel()
    }

    /// Lands a session on the row the user was last reading, or on the newest message when
    /// there is nothing remembered (or they were already at the bottom).
    private func applyInitialPlacement(proxy: ScrollViewProxy) {
        let placement = store.activeSessionKey.map { store.initialScrollPlacement(for: $0) } ?? .bottom
        switch placement {
        case .bottom:
            settleInitialScrollToBottom(proxy: proxy)
        case let .anchor(messageId):
            settleToRememberedAnchor(messageId, proxy: proxy)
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

    /// Restores a remembered reading position without animation, retrying once after the
    /// `LazyVStack` has had a chance to materialize the surrounding rows (the first
    /// `scrollTo` can land short while rows above the anchor are still unlaid-out).
    private func settleToRememberedAnchor(_ messageId: String, proxy: ScrollViewProxy) {
        hasSettledInitialSessionScroll = true
        let run = placement.begin(.anchor)
        // The user was NOT at the bottom, so do not follow new output here; the counted
        // jump-to-bottom button takes over from this point.
        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .userScrollBegin)
        isNearBottom = false
        scrollWithoutAnimation(proxy, to: messageId, anchor: .top)

        pendingFollowScrollTask?.cancel()
        pendingFollowScrollTask = Task { @MainActor in
            defer {
                if placement.isCurrent(run) { pendingFollowScrollTask = nil }
                placement.finish(run)
            }
            await Task.yield()
            guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling else { return }
            scrollWithoutAnimation(proxy, to: messageId, anchor: .top)
            // Rows above the anchor are measured as they appear and can shift it; land once
            // more after layout, then keep the guard up briefly for the trailing geometry.
            try? await Task.sleep(for: .milliseconds(80 * Self.anchorRestoreDelayScale))
            guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling else { return }
            scrollWithoutAnimation(proxy, to: messageId, anchor: .top)
            // Verify against geometry instead of trusting the jumps: `LazyVStack` estimates
            // the height of rows it has not measured, so rows above the anchor can expand and
            // shove it off-screen after the first jump. Require consecutive stable ticks with the
            // anchor aligned near the top of the viewport at unchanged `contentHeight`, re-aiming
            // across `anchorRestoreMaxTicks` until layout converges; if nothing is visible after
            // retries, fall back to the newest message rather than showing a blank list.
            var tracker = HCChatScrollPolicy.AnchorRestoreTracker(requiredStableTicks: 2)
            let maxTicks = HCChatScrollPolicy.anchorRestoreMaxTicks
            for tick in 0..<maxTicks {
                let baseDelayMs = tick == 0
                    ? HCChatScrollPolicy.anchorRestoreFirstTickDelayMs
                    : HCChatScrollPolicy.anchorRestoreTickIntervalMs
                try? await Task.sleep(for: .milliseconds(baseDelayMs * Self.anchorRestoreDelayScale))
                guard !Task.isCancelled, placement.isCurrent(run) else { return }
                switch tracker.record(
                    isAnchorOnScreen: visibleRowTracker.isOnScreen(messageId),
                    isAnchorAligned: visibleRowTracker.isAnchorAligned(messageId),
                    hasVisibleRows: visibleRowTracker.hasVisibleRows,
                    viewportOverlapsContent: visibleRowTracker.viewportOverlapsContent,
                    contentHeight: visibleRowTracker.measuredContentHeight,
                    canRetry: tick + 1 < maxTicks,
                    isUserScrolling: scrollActivity.isUserScrolling
                ) {
                case .abortedByUser:
                    return
                case .landed, .keepPosition:
                    surfaceRecovery.markViewportVisible()
                    return
                case .waitForStability:
                    continue
                case .retryCenter:
                    scrollWithoutAnimation(proxy, to: messageId, anchor: .center)
                case .retryTop:
                    scrollWithoutAnimation(proxy, to: messageId, anchor: .top)
                case .fallBackToBottom:
                    recoverStrandedViewport(proxy: proxy)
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
        guard let key = HCChatScrollPolicy.anchorPersistenceTarget(
            mountedSurfaceSessionKey: mountedSurfaceSessionKey,
            activeSessionKey: store.activeSessionKey
        ) else { return }
        rememberReadAnchor(sessionKey: key, messages: store.activeMessages)
    }

    /// Clears any persisted history reading anchor for the active session once the user
    /// explicitly returns to the bottom, so leaving or cold-starting afterwards lands on the
    /// newest message rather than the pre-jump history row.
    private func clearCurrentReadAnchor() {
        guard let sessionKey = store.activeSessionKey else { return }
        store.rememberReadAnchor(nil, for: sessionKey)
    }

    private func resetScrollStateForSessionSwitch() {
        foregroundVerificationTask?.cancel()
        foregroundVerificationTask = nil
        surfaceRecovery.endForegroundVerification()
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
        scrollActivity.resetRepin()
        hasUnseenBottomContent = false
        unseenBottomMessageCount = 0
        hasSettledInitialSessionScroll = false
        lastSeenTailMessageId = store.activeMessages.last?.id
    }

    private var hasTrailingNonMessageContent: Bool {
        store.activeReducer.shouldDisplayLiveTurn || store.chatError != nil
    }

    private var isGeometryStranded: Bool {
        visibleRowTracker.viewportOverlapsContent == false
    }

    /// Lands on the newest message of a freshly built list. `LazyVStack` only knows estimated
    /// heights for rows it has not measured, so early jumps can stop short until tail rows are
    /// measured. Uses `BottomSettleTracker` with named bounds (`bottomSettleMaxTicks` ×
    /// `bottomSettleTickIntervalMs`) to require consecutive stable ticks at unchanged content
    /// height while immediately yielding to any manual user scroll.
    private func settleInitialScrollToBottom(proxy: ScrollViewProxy) {
        hasSettledInitialSessionScroll = true
        guard !scrollActivity.isUserScrolling else { return }
        let run = placement.begin(.bottom)
        scrollToBottom(proxy: proxy, animated: false)
        pendingFollowScrollTask?.cancel()
        pendingFollowScrollTask = Task { @MainActor in
            defer {
                if placement.isCurrent(run) { pendingFollowScrollTask = nil }
                placement.finish(run)
            }
            await Task.yield()
            guard !Task.isCancelled, placement.isCurrent(run), !scrollActivity.isUserScrolling, scrollFollowLatch.isFollowing else { return }
            scrollToBottomNudgingTailIfNeeded(proxy: proxy)
            var tracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)
            let maxTicks = HCChatScrollPolicy.bottomSettleMaxTicks
            var issuedScrollOnFinalTick = false
            for tick in 0..<maxTicks {
                try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.bottomSettleTickIntervalMs))
                guard !Task.isCancelled, placement.isCurrent(run), scrollFollowLatch.isFollowing else { return }
                switch recordBottomSettleSample(&tracker) {
                case .abortedByUser:
                    return
                case .settled:
                    applyBottomSettleCompleted()
                    return
                case .waitForStability:
                    if let distance = visibleRowTracker.distanceFromBottom {
                        syncBottomState(distanceFromBottom: distance, isStranded: isGeometryStranded)
                    }
                case .scrollAgain:
                    scrollToBottomNudgingTailIfNeeded(proxy: proxy)
                    if tick == maxTicks - 1 {
                        issuedScrollOnFinalTick = true
                    }
                }
            }
            await finishBottomSettleLoop(
                run: run,
                issuedScrollOnFinalTick: issuedScrollOnFinalTick,
                tracker: tracker
            )
        }
    }

    /// Commits settled bottom state once a settle loop confirms the viewport landed on the visible tail.
    private func applyBottomSettleCompleted() {
        surfaceRecovery.markViewportVisible()
        if let distance = visibleRowTracker.distanceFromBottom {
            syncBottomState(distanceFromBottom: distance, isStranded: isGeometryStranded)
        }
        scrollActivity.repinBudget.reset()
    }

    /// Gives a final `.scrollAgain` hop one extra settle tick to deliver updated geometry, then
    /// delegates the single grace-tick sample to `HCChatScrollPolicy.resolveFinalBottomSettleSample`
    /// so a confirmed tail landing completes cleanly while an unresolved miss enters
    /// `handlePostBottomSettle()`.
    private func finishBottomSettleLoop(
        run: HCChatPlacementRuns.Token,
        issuedScrollOnFinalTick: Bool,
        tracker: HCChatScrollPolicy.BottomSettleTracker
    ) async {
        if issuedScrollOnFinalTick {
            var tracker = tracker
            try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.bottomSettleTickIntervalMs))
            guard !Task.isCancelled, placement.isCurrent(run), scrollFollowLatch.isFollowing else { return }
            switch HCChatScrollPolicy.resolveFinalBottomSettleSample(recordBottomSettleSample(&tracker)) {
            case .abortByUser:
                return
            case .completeSettled:
                applyBottomSettleCompleted()
                return
            case .runPostSettleRecovery:
                break
            }
        }
        handlePostBottomSettle()
    }

    /// Applies the pure `HCChatScrollPolicy.resolvePostBottomSettle` outcome after a bottom-settle
    /// loop exhausts its ticks without settling.
    private func handlePostBottomSettle() {
        switch HCChatScrollPolicy.resolvePostBottomSettle(
            viewportOverlapsContent: visibleRowTracker.viewportOverlapsContent,
            hasVisibleRows: visibleRowTracker.hasVisibleRows,
            hasMessages: !store.activeMessages.isEmpty,
            isUserScrolling: scrollActivity.isUserScrolling,
            hasTrailingNonMessageContent: hasTrailingNonMessageContent,
            arbitrator: &surfaceRecovery
        ) {
        case .rebuildAtBottom:
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
            isNearBottom = true
            isFarFromBottom = false
            rebuildScrollSurface(forceBottom: true)
        case let .giveUp(isStranded), let .syncOnly(isStranded):
            if isStranded || visibleRowTracker.distanceFromBottom != nil {
                syncBottomState(distanceFromBottom: visibleRowTracker.distanceFromBottom, isStranded: isStranded)
            }
        }
    }

    /// Brings the bottom-related state in line with measured geometry after a programmatic
    /// landing, in case the bucket callback did not fire for the final position.
    ///
    /// Delegates to `HCChatScrollPolicy.resolveBottomSync` so a stranded viewport reporting
    /// `distance == 0` never re-arms following or hides the jump-to-bottom button.
    private func syncBottomState(distanceFromBottom distance: CGFloat?, isStranded: Bool) {
        let next = HCChatScrollPolicy.resolveBottomSync(
            distanceFromBottom: distance,
            isStranded: isStranded,
            currentFollowLatch: scrollFollowLatch,
            currentIsNearBottom: isNearBottom,
            isRestoringAnchor: isRestoringAnchor,
            isUserScrolling: scrollActivity.isUserScrolling
        )
        if isWithinReArmOfBottom != next.isWithinReArmOfBottom {
            isWithinReArmOfBottom = next.isWithinReArmOfBottom
        }
        if isFarFromBottom != next.isFarFromBottom {
            isFarFromBottom = next.isFarFromBottom
        }
        if scrollFollowLatch != next.followLatch {
            scrollFollowLatch = next.followLatch
        }
        if isNearBottom != next.isNearBottom {
            isNearBottom = next.isNearBottom
        }
        if next.clearsUnseenBottomContent {
            hasUnseenBottomContent = false
        }
    }

    /// One bottom-settle sample. A stranded viewport reports `distanceFromBottom == 0`, so the
    /// landing only counts once rows are visibly on screen and overlap the content
    /// (`HCChatScrollPolicy.isBottomSettleComplete`). A live turn or inline error below the last
    /// message may legitimately push that message above the viewport.
    private func recordBottomSettleSample(
        _ tracker: inout HCChatScrollPolicy.BottomSettleTracker
    ) -> HCChatScrollPolicy.BottomSettleAction {
        let distance = visibleRowTracker.distanceFromBottom
        let isLastMessageOnScreen = store.activeMessages.last.map { visibleRowTracker.isOnScreen($0.id) } ?? true
        let landedOnVisibleTail = HCChatScrollPolicy.isBottomSettleComplete(
            distanceFromBottom: distance,
            hasVisibleRows: visibleRowTracker.hasVisibleRows,
            viewportOverlapsContent: visibleRowTracker.viewportOverlapsContent,
            hasTrailingNonMessageContent: hasTrailingNonMessageContent,
            isLastMessageOnScreen: isLastMessageOnScreen
        )
        return tracker.record(
            distanceFromBottom: distance,
            contentHeight: visibleRowTracker.measuredContentHeight,
            tailOnScreen: landedOnVisibleTail,
            isUserScrolling: scrollActivity.isUserScrolling
        )
    }

    /// When the viewport is stranded/blank, or a jump undershot the newest message row (and no
    /// live turn or error banner sits below it), target the last message row first so SwiftUI
    /// materializes real content before snapping to the bottom edge.
    private func scrollToBottomNudgingTailIfNeeded(proxy: ScrollViewProxy) {
        let needsTailNudge = isGeometryStranded
            || (!hasTrailingNonMessageContent
                && (!visibleRowTracker.hasVisibleRows
                    || store.activeMessages.last.map { !visibleRowTracker.isOnScreen($0.id) } == true))
        if needsTailNudge, let tailId = store.activeMessages.last?.id {
            scrollWithoutAnimation(proxy, to: tailId, anchor: .bottom)
        }
        scrollToBottom(proxy: proxy, animated: false)
    }

    /// User-initiated jump to the newest message (jump button or floating live-turn bar). Clears
    /// the remembered anchor, animates to the bottom, then runs a bounded settle pass so jumping
    /// across an unmeasured `LazyVStack` cannot undershoot and leave the newest message below the
    /// viewport (or the jump button stuck on screen).
    private func jumpToBottomAndSettle(proxy: ScrollViewProxy) {
        HCHaptics.soft()
        cancelPendingPlacement()
        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
        isNearBottom = true
        isFarFromBottom = false
        hasUnseenBottomContent = false
        unseenBottomMessageCount = 0
        clearCurrentReadAnchor()
        scrollActionCount += 1
        hasSettledInitialSessionScroll = true
        let run = placement.begin(.bottom)
        scrollToBottom(proxy: proxy, animated: true)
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
            var tracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)
            let maxAttempts = HCChatScrollPolicy.jumpToBottomSettleMaxAttempts
            var issuedScrollOnFinalAttempt = false
            for attempt in 0..<maxAttempts {
                guard !Task.isCancelled, placement.isCurrent(run), scrollFollowLatch.isFollowing else { return }
                switch recordBottomSettleSample(&tracker) {
                case .abortedByUser:
                    return
                case .settled:
                    applyBottomSettleCompleted()
                    return
                case .waitForStability:
                    if let distance = visibleRowTracker.distanceFromBottom {
                        syncBottomState(distanceFromBottom: distance, isStranded: isGeometryStranded)
                    }
                case .scrollAgain:
                    scrollToBottomNudgingTailIfNeeded(proxy: proxy)
                    if attempt == maxAttempts - 1 {
                        issuedScrollOnFinalAttempt = true
                    }
                }
                if attempt < maxAttempts - 1 {
                    try? await Task.sleep(for: .milliseconds(HCChatScrollPolicy.bottomSettleTickIntervalMs))
                }
            }
            await finishBottomSettleLoop(
                run: run,
                issuedScrollOnFinalTick: issuedScrollOnFinalAttempt,
                tracker: tracker
            )
        }
    }

    /// Lightweight fallback that re-settles at the newest message without tearing down the
    /// `ScrollView` (normal-session stranding, or once the foreground rebuild cap is hit).
    /// Callers outside the `ScrollViewReader` have no proxy; the mounted surface picks the request
    /// up through `surfaceBottomSettleRequest`.
    private func settleToBottomWithoutRebuild(proxy: ScrollViewProxy? = nil) {
        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
        isNearBottom = true
        isFarFromBottom = false
        if let proxy {
            settleInitialScrollToBottom(proxy: proxy)
        } else {
            surfaceBottomSettleRequest &+= 1
        }
    }

    /// The viewport shows none of the content (see `HCChatScrollPolicy.isViewportStranded`):
    /// - While foreground verification is running, defer so it stays the single owner and restores
    ///   the reader's remembered anchor instead of racing into a bottom jump or double rebuild.
    /// - Inside a recent foreground recovery window (with budget remaining), rebuild the scroll
    ///   surface because UIKit can leave a resumed `UIScrollView` stuck on a stale offset.
    /// - In normal session scrolling (or once the rebuild budget is spent), settle lightly at the
    ///   newest message without tearing down `LazyVStack`.
    private func recoverStrandedViewport(proxy: ScrollViewProxy) {
        switch surfaceRecovery.resolveStrandedViewport() {
        case .deferToForegroundVerification:
            return
        case .rebuildAtBottom:
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
            isNearBottom = true
            isFarFromBottom = false
            rebuildScrollSurface(forceBottom: true)
        case .settleAtBottomWithoutRebuild:
            settleToBottomWithoutRebuild(proxy: proxy)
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
            .overlay {
                if !trimmedQuery.isEmpty && filteredWorkspaces.isEmpty {
                    ContentUnavailableView(
                        "没有匹配「\(searchText.trimmingCharacters(in: .whitespacesAndNewlines))」的工作区或会话",
                        systemImage: "magnifyingglass",
                        description: Text("换个关键字试试，或检查工作区名称与会话标题。")
                    )
                }
            }
            // 半屏（.medium）时系统把搜索框放在底部工具栏，会盖住列表最后一行；固定放在导航栏下方。
            #if os(iOS)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索工作区或会话")
            #else
            .searchable(text: $searchText, prompt: "搜索工作区或会话")
            #endif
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
                        Text(InlineMarkdown.plainPreview(preview))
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

/// Non-observed holder for scroll interaction and repin state read only by event handlers.
@MainActor
final class HCScrollActivity {
    var isUserScrolling = false
    var repinBudget = HCChatScrollPolicy.BottomRepinBudget()
    private(set) var repinToken: UInt64 = 0
    private(set) var repinTask: Task<Void, Never>?

    var isRepinning: Bool { repinTask != nil }

    func beginRepin() -> UInt64 {
        repinTask?.cancel()
        repinTask = nil
        repinToken &+= 1
        return repinToken
    }

    func attachRepinTask(_ task: Task<Void, Never>, for token: UInt64) {
        guard repinToken == token else {
            task.cancel()
            return
        }
        repinTask = task
    }

    func isCurrentRepin(_ token: UInt64) -> Bool {
        repinToken == token
    }

    func finishRepin(token: UInt64) {
        guard repinToken == token else { return }
        repinTask = nil
    }

    func cancelRepin() {
        repinToken &+= 1
        repinTask?.cancel()
        repinTask = nil
    }

    func resetRepin() {
        cancelRepin()
        repinBudget.reset()
    }
}

/// 从菜单动作里呈现 sheet 前需要等待的菜单收起时长。
enum HCMenuPresentation {
    static let dismissDelayMilliseconds = 350
}
