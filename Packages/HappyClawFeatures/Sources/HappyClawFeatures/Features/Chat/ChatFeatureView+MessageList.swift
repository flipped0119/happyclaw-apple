import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawKit

extension ChatFeatureView {
    /// Active-session loading state projected via `ChatSessionLoadingObserver`, falling back
    /// synchronously only before the projection matches `scene.activeSessionKey`.
    var isActiveSessionLoading: Bool {
        ChatSessionLoadingProjection.resolve(
            projected: loadingProjection,
            activeSessionKey: scene.activeSessionKey
        ) { key in
            store.loadingMessageKeys.contains(key)
        }
    }

    /// Placeholder until the first messages of the open session are known (see `ChatOpeningPhase`).
    var openingPhase: ChatOpeningPhase {
        ChatOpeningPhase.resolve(isLoading: isActiveSessionLoading, hasMessages: !scene.activeMessages.isEmpty)
    }

    private func updateTabletopGeometry(windowSize: CGSize? = nil, containerSize: CGSize? = nil) {
        if let containerSize, containerSize.width > 0, containerSize.height > 0 {
            lastMeasuredContainerSize = containerSize
        }
        #if canImport(UIKit)
        let resolvedWindowSize = windowSize ?? (windowBox.window ?? (scene.hostWindow as? UIWindow))?.bounds.size
        #else
        let resolvedWindowSize = windowSize
        #endif
        let next = ChatTabletopGeometrySnapshot.resolve(
            windowSize: resolvedWindowSize,
            fallbackContainerSize: lastMeasuredContainerSize,
            previous: tabletopGeometry
        )
        if tabletopGeometry != next {
            tabletopGeometry = next
        }
    }

    private var standardChatContentVStack: some View {
        VStack(spacing: 0) {
            // One scroll surface per session, opening phase and engine; the SwiftUI adapter's
            // token remounts it to recover a stranded LazyVStack (#44/#58/#136).
            // Inject `hcWorkspaceLinkRoot` once at list scope so individual `ChatMessageRow`
            // bodies never read `selectedWorkspace` (which transitively observes `workspaces`).
            messageScrollSurface
                .environment(\.hcWorkspaceLinkRoot, scene.selectedWorkspace?.customCwd)
                .id(ChatOpeningPhase.surfaceIdentity(
                    sessionKey: scene.activeSessionKey,
                    surfaceToken: viewport.surfaceToken,
                    phase: openingPhase,
                    engine: surfaceEngine
                ))
                .onAppear { restorePendingTabletopScrollIfNeeded() }
                // Mount compact top floating chrome in `.hcSafeAreaBar(edge: .top)` so native
                // `.glass` buttons live in UIKit's top safe-area bar above `UICollectionView`
                // (guaranteed hit-testing even while scrolled messages pass behind them).
                #if canImport(UIKit)
                .hcSafeAreaBar(edge: .top, spacing: 0) {
                    ChatTopFloatingChromeBar(
                        isVisible: isCompactTopFloatingEligible,
                        onToggleSearch: { toggleChatSearchBar() },
                        onToggleInspector: { toggleInspector() },
                        onOpenInspectorFromMenu: { openInspectorFromMenu() }
                    )
                }
                // True floating Liquid Glass bottom (FLP-498 / FLP-533 / Alma): the scroll list extends
                // full-bleed behind the Home Indicator while `.hcSafeAreaBar(edge: .bottom)` tracks real
                // keyboard dismissal and Split View focus changes without stranding the composer mid-screen.
                .hcSafeAreaBar(edge: .bottom, spacing: 0) {
                    ChatBottomInsetDockView(
                        scene: scene,
                        scroll: scroll,
                        compactFloating: compactFloating,
                        showsLiveTurn: showsLiveTurn,
                        horizontalPadding: horizontalPadding,
                        composerHorizontalPadding: composerHorizontalPadding,
                        composerPaddingInsets: composerPaddingInsets,
                        isKeyboardActive: isKeyboardActive,
                        isSoftwareKeyboardCoveringComposer: isSoftwareKeyboardCoveringComposer,
                        isCompactFloatingCollapsed: isCompactFloatingCollapsed,
                        centersComposer: centersComposer,
                        centeredComposerLift: centeredComposerLift,
                        reduceMotion: reduceMotion,
                        dockInsetBridge: dockInsetBridge,
                        isComposerFocused: $isComposerFocused,
                        composerHeight: $composerHeight
                    )
                }
                .coordinateSpace(.named(Self.surfaceChromeSpace))
                #else
                // macOS keeps `.safeAreaInset(edge: .bottom)` for `MacChatTableView` and centered composer.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    ChatBottomInsetDockView(
                        scene: scene,
                        scroll: scroll,
                        compactFloating: compactFloating,
                        showsLiveTurn: showsLiveTurn,
                        horizontalPadding: horizontalPadding,
                        composerHorizontalPadding: composerHorizontalPadding,
                        composerPaddingInsets: composerPaddingInsets,
                        isKeyboardActive: isKeyboardActive,
                        isSoftwareKeyboardCoveringComposer: isSoftwareKeyboardCoveringComposer,
                        isCompactFloatingCollapsed: isCompactFloatingCollapsed,
                        centersComposer: centersComposer,
                        centeredComposerLift: centeredComposerLift,
                        reduceMotion: reduceMotion,
                        isComposerFocused: $isComposerFocused,
                        composerHeight: $composerHeight
                    )
                }
                #endif
        }
    }

    private var tabletopPrimaryPane: some View {
        VStack(spacing: 0) {
            messageScrollSurface
                .environment(\.hcWorkspaceLinkRoot, scene.selectedWorkspace?.customCwd)
                .id(ChatOpeningPhase.surfaceIdentity(
                    sessionKey: scene.activeSessionKey,
                    surfaceToken: viewport.surfaceToken,
                    phase: openingPhase,
                    engine: surfaceEngine
                ))
                .onAppear { restorePendingTabletopScrollIfNeeded() }
                .overlay(alignment: .bottom) {
                    ChatScrollBottomOverlays(
                        scroll: scroll,
                        showsLiveTurn: showsLiveTurn,
                        horizontalPadding: horizontalPadding,
                        hideJumpButton: false
                    )
                }
                .coordinateSpace(.named(Self.surfaceChromeSpace))
        }
        .background(palette.canvas.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-tabletop-primary-pane")
    }

    private var tabletopSecondaryDeck: some View {
        #if canImport(UIKit)
        ChatTabletopDeckView(
            scene: scene,
            scroll: scroll,
            compactFloating: compactFloating,
            showsLiveTurn: showsLiveTurn,
            horizontalPadding: horizontalPadding,
            composerHorizontalPadding: composerHorizontalPadding,
            isKeyboardActive: isKeyboardActive,
            isSoftwareKeyboardCoveringComposer: isSoftwareKeyboardCoveringComposer,
            reduceMotion: reduceMotion,
            dockInsetBridge: dockInsetBridge,
            isComposerFocused: $isComposerFocused,
            composerHeight: $composerHeight
        )
        #else
        ChatTabletopDeckView(
            scene: scene,
            scroll: scroll,
            compactFloating: compactFloating,
            showsLiveTurn: showsLiveTurn,
            horizontalPadding: horizontalPadding,
            composerHorizontalPadding: composerHorizontalPadding,
            isKeyboardActive: isKeyboardActive,
            isSoftwareKeyboardCoveringComposer: isSoftwareKeyboardCoveringComposer,
            reduceMotion: reduceMotion,
            isComposerFocused: $isComposerFocused,
            composerHeight: $composerHeight
        )
        #endif
    }

    var chatContentVStack: some View {
        ChatTabletopAdaptiveSurface(
            isTabletopActive: isTabletopPostureActive,
            creaseInsets: tabletopGeometry.creaseInsets,
            outerTopSafeAreaInset: tabletopOuterTopSafeArea,
            outerBottomSafeAreaInset: tabletopOuterBottomSafeArea,
            store: store,
            scene: scene,
            primaryTopPane: { AnyView(tabletopPrimaryPane) },
            secondaryBottomDeck: { AnyView(tabletopSecondaryDeck) },
            standardContent: { AnyView(standardChatContentVStack) }
        )
        .background(palette.canvas.ignoresSafeArea())
        .onGeometryChange(for: ChatTabletopOuterGeometryMetrics.self) { proxy in
            ChatTabletopOuterGeometryMetrics(
                macHeight: Self.macOnlyHeight(proxy),
                containerSize: proxy.size,
                safeTop: proxy.safeAreaInsets.top,
                safeBottom: proxy.safeAreaInsets.bottom
            )
        } action: { metrics in
            if chatColumnHeight != metrics.macHeight {
                chatColumnHeight = metrics.macHeight
            }
            updateTabletopGeometry(containerSize: metrics.containerSize)
            if abs(tabletopOuterTopSafeArea - metrics.safeTop) > 0.5 {
                tabletopOuterTopSafeArea = metrics.safeTop
            }
            if !isSoftwareKeyboardCoveringComposer,
               abs(tabletopOuterBottomSafeArea - metrics.safeBottom) > 0.5 {
                tabletopOuterBottomSafeArea = metrics.safeBottom
            }
        }
        // Hoist top banners (`ChatActiveTodosStrip`, `inChatSearchBar`, runner/wait banners) above
        // `ChatTabletopAdaptiveSurface` so switching into/out of Duo Tabletop Posture never unmounts
        // collapsed task plan state or replays search `.onAppear` focus/jump side effects (FLP-514).
        .safeAreaInset(edge: .top, spacing: 0) {
            ChatHoistedTopBannersStrip {
                AnyView(hoistedTopBannersContent)
            }
        }
        .background { chatPageObserversHost }
        .background { chatTabletopPostureObserver }
        #if canImport(UIKit)
        .background { ChatHorizontalSafeAreaObserver(metrics: $horizontalSafeAreaMetrics) }
        #endif
    }

    @ViewBuilder
    private var hoistedTopBannersContent: some View {
        // Leaf banners isolate global `usageLimitWaits` and `runnerStates` dictionaries so
        // background session start/finish never invalidates the active chat list or composer.
        ChatUsageLimitWaitBanner()
        ChatActiveRunnerBanner(showsLiveTurn: showsLiveTurn)
        // Reads the live reducer (todos); a leaf of its own keeps that per-token dependency
        // out of this page's body, and `.id` isolates manual collapse state per session.
        ChatActiveTodosStrip(isKeyboardActive: isKeyboardActive)
            .id(scene.activeSessionKey)
        if isSearchBarVisible {
            inChatSearchBar()
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var chatTabletopPostureObserver: some View {
        #if canImport(UIKit)
        ChatTabletopPostureObserver(
            scene: scene,
            compactFloating: compactFloating,
            isRegularWidth: isRegularWidth,
            hingeState: duoHingeState,
            hasRowAction: rowAction != nil,
            hasSidebarModal: shellTransientState?.hasActiveModal == true,
            isComposerFocused: isComposerFocused,
            isKeyboardActive: isKeyboardActive,
            windowBox: windowBox,
            dockInsetBridge: dockInsetBridge,
            onWindowBoundsChanged: { size in
                updateTabletopGeometry(windowSize: size)
            },
            isScrollTransitionInFlight: {
                ChatTabletopScrollPreserver.isScrollTransitionInFlight(
                    scroll: scroll,
                    searchJumpInFlightUntil: searchJumpInFlightUntil
                )
            },
            onWillCommitPostureChange: {
                searchJumpInFlightUntil = nil
                pendingTabletopScrollRestore = ChatTabletopScrollPreserver.prepareForPostureSwap(
                    scroll: scroll,
                    adapter: activeListViewport,
                    activeSessionKey: scene.activeSessionKey,
                    isSearchBarVisible: isSearchBarVisible,
                    searchQuery: inChatSearchQuery,
                    activeSearchMatchMessageId: activeSearchMatchMessageId,
                    messages: scene.activeMessages,
                    fallbackAnchorId: activeSearchMatchMessageId ?? renderTargetId
                )
            },
            geometrySnapshot: $tabletopGeometry,
            committedTabletopPosture: $isTabletopPostureActive
        )
        #else
        ChatTabletopPostureObserver(
            scene: scene,
            compactFloating: compactFloating,
            isRegularWidth: isRegularWidth,
            hingeState: duoHingeState,
            hasRowAction: rowAction != nil,
            hasSidebarModal: shellTransientState?.hasActiveModal == true,
            isComposerFocused: isComposerFocused,
            isKeyboardActive: isKeyboardActive,
            isScrollTransitionInFlight: {
                ChatTabletopScrollPreserver.isScrollTransitionInFlight(
                    scroll: scroll,
                    searchJumpInFlightUntil: searchJumpInFlightUntil
                )
            },
            onWillCommitPostureChange: {
                searchJumpInFlightUntil = nil
                pendingTabletopScrollRestore = ChatTabletopScrollPreserver.prepareForPostureSwap(
                    scroll: scroll,
                    adapter: activeListViewport,
                    activeSessionKey: scene.activeSessionKey,
                    isSearchBarVisible: isSearchBarVisible,
                    searchQuery: inChatSearchQuery,
                    activeSearchMatchMessageId: activeSearchMatchMessageId,
                    messages: scene.activeMessages,
                    fallbackAnchorId: activeSearchMatchMessageId ?? renderTargetId
                )
            },
            geometrySnapshot: $tabletopGeometry,
            committedTabletopPosture: $isTabletopPostureActive
        )
        #endif
    }

    private var chatPageObserversHost: some View {
        #if canImport(UIKit)
        ChatPageObserversHost(
            store: store,
            scene: scene,
            scroll: scroll,
            compactFloating: compactFloating,
            reduceMotion: reduceMotion,
            isKeyboardActive: isKeyboardActive,
            compactFloatingInputs: { compactFloatingInputs },
            windowBox: windowBox,
            isSoftwareKeyboardCoveringComposer: $isSoftwareKeyboardCoveringComposer,
            liveTurn: $liveTurn,
            loadingProjection: $loadingProjection,
            isComposerFocused: $isComposerFocused,
            freshRows: $freshRows,
            renderWindow: $renderWindow,
            onOlderPagingDragRetry: { retryOlderPagingOnDragStart() },
            onSessionKeyChanged: { handleActiveSessionKeyChanged(oldKey: $0) }
        )
        #else
        ChatPageObserversHost(
            store: store,
            scene: scene,
            scroll: scroll,
            compactFloating: compactFloating,
            reduceMotion: reduceMotion,
            isKeyboardActive: isKeyboardActive,
            compactFloatingInputs: { compactFloatingInputs },
            liveTurn: $liveTurn,
            loadingProjection: $loadingProjection,
            isComposerFocused: $isComposerFocused,
            freshRows: $freshRows,
            renderWindow: $renderWindow,
            onOlderPagingDragRetry: { retryOlderPagingOnDragStart() },
            onSessionKeyChanged: { handleActiveSessionKeyChanged(oldKey: $0) }
        )
        #endif
    }

    private func handleActiveSessionKeyChanged(oldKey: String?) {
        // Save the outgoing session's reading row (unless the mount already did), then
        // clear search/pagination chrome for the new session.
        scroll.handle(.sessionWillChange(oldKey: oldKey))
        compactFloating.resetForConversationSwitch(incoming: currentCompactFloatingBlockerSnapshot())
        lastAutoPaginatedOldestId = nil
        afterWindowChange = nil
        // Every session opens on the newest page; a window pinned while reading this
        // session earlier would otherwise mount all of its history again on return.
        renderWindow = ChatRenderWindow()
        renderWindow.anchor(scene.activeMessages, sessionKey: scene.activeSessionKey)
        // Read the new session's live turn & loading state now, not a frame later via observers.
        liveTurn = ChatLiveTurnState(reducer: scene.activeReducer)
        loadingProjection = ChatSessionLoadingProjection(
            sessionKey: scene.activeSessionKey,
            isLoading: ChatSessionLoadingObserver.isActiveSessionLoading(
                activeSessionKey: scene.activeSessionKey,
                loadingMessageKeys: store.loadingMessageKeys
            )
        )
        renderTargetId = rememberedAnchorId()
        isSearchBarVisible = false
        inChatSearchQuery = ""
        cachedSearchMatchIds = []
        activeSearchMatchMessageId = nil
        activeSearchMatchIndex = 0
        pendingTabletopScrollRestore = nil
        searchJumpInFlightUntil = nil
    }

    private func restorePendingTabletopScrollIfNeeded() {
        guard let pending = pendingTabletopScrollRestore else { return }
        pendingTabletopScrollRestore = nil
        guard pending.sessionKey == scene.activeSessionKey else { return }
        switch pending.target {
        case let .searchMatchPart(messageId, part):
            guard isSearchBarVisible else { return }
            scroll.cancelAll()
            collectionViewport.focusPart(part, ofMessage: messageId)
            tableViewport.focusPart(part, ofMessage: messageId)
            searchJumpInFlightUntil = ContinuousClock.now + .milliseconds(
                ChatScrollController.jumpSettleDelayMs + ChatScrollController.jumpRetrySettleDelayMs
            )
            scroll.perform(.searchJump(messageId: messageId))
        case let .savedGap(gap, fallbackAnchorId):
            scroll.cancelAll()
            scroll.landAfterRebuild(
                reanchor: true,
                plan: .directOffset(gap: gap, fallbackAnchorID: fallbackAnchorId)
            )
        }
    }

    private func currentCompactFloatingBlockerSnapshot() -> HCCompactFloatingController.BlockerSnapshot {
        let workItemsStore = scene.accountSession?.workItemsStore
        let workspaceJid = scene.selectedWorkspaceJid
        let workspaceItems = workspaceJid.flatMap { workItemsStore?.itemsByWorkspace[$0] } ?? []
        let hasBlockingApproval = !WorkItemApprovalBannerPolicy.candidates(
            needsMeItems: workItemsStore?.needsMeItems ?? [],
            workspaceItems: workspaceItems,
            activeWorkspaceJid: workspaceJid,
            activeSessionId: scene.selectedSessionId
        ).isEmpty
        return HCCompactFloatingController.BlockerSnapshot(
            sessionKey: scene.activeSessionKey,
            hasDraft: !scene.composerDraftBoundaries.isEmpty,
            hasAttachments: !scene.composerAttachments.isEmpty || !scene.composerPastedBlocks.isEmpty,
            hasQueuedItems: !scene.activeFollowUps.isEmpty,
            hasReplyQuote: scene.replyingToMessage != nil,
            hasBlockingFooter: hasBlockingApproval,
            isVoiceDictationActive: scene.voiceDictation.isBusyOrActive || scene.voiceDictation.errorMessage != nil
        )
    }
}

extension ChatFeatureView {
    /// The `LazyVStack` the SwiftUI engine scrolls.
    func swiftUIListContent(timeline: [ChatMessage]) -> some View {
        LazyVStack(spacing: 16) {
            if openingPhase == .loading, !showsLiveTurn {
                ChatLoadingPlaceholder()
                    .frame(minHeight: 120)
            } else if timeline.isEmpty && !showsLiveTurn {
                emptySurfaceView(ChatEmptySurface.resolve(chatError: store.chatError))
            } else {
                let rendered = renderWindow.visible(timeline, sessionKey: scene.activeSessionKey, including: renderTargetId)
                if scene.activeHasMoreMessages || rendered.startIndex > 0 {
                    loadOlderButton(
                        isLoading: scene.isLoadingOlderMessages,
                        renderedStartIndex: rendered.startIndex,
                        oldestId: rendered.first?.id
                    )
                }
                let keyed = ChatRowKeys.keyedSlice(of: timeline, startIndex: rendered.startIndex)
                let freshIds = reduceMotion ? [] : freshRows.freshIds(
                    in: keyed, sessionKey: scene.activeSessionKey,
                    isPending: { store.pendingOutgoing[$0] != nil }
                )
                let rowContext = ChatMessageRowState.Context(store: store, scene: scene, messages: Array(rendered))
                ForEach(keyed) { row in
                    let message = row.message
                    messageRowView(message, state: rowContext.state(for: message), rowKey: row.id)
                        // New tail rows ease in; history, pagination and session switches do not.
                        // Keyed by `row.id` (`sendKey`) so optimistic → server swaps keep view identity.
                        .transition(freshIds.contains(row.id)
                            ? HCMotion.freshRowTransition(
                                isUserRow: !message.isFromMe && !message.isWorkItemInputReport,
                                reduceMotion: reduceMotion
                            )
                            : .identity)
                        .id(row.id)
                        .onScrollVisibilityChange(threshold: 0.01) { visible in
                            viewport.tracker.setVisible(row.id, visible)
                        }
                        // Content-space extents only change with layout, not while scrolling.
                        .onGeometryChange(for: CGRect.self) { geo in
                            geo.frame(in: .named(Self.contentSpace))
                        } action: { frame in
                            viewport.tracker.setExtent(row.id, minY: frame.minY, maxY: frame.maxY)
                        }
                }
                if showsLiveTurn {
                    if !store.wsConnected && liveTurn.isActivelyRunning {
                        liveConnectionNotice
                    }
                    ChatLiveStreamingTurnRow()
                        .id(ChatTableRow.liveTurnId)
                }
            }

            if let error = store.chatError, !(scene.activeMessages.isEmpty && !showsLiveTurn) {
                ChatErrorBanner(message: error)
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
        .padding(.top, 10)
        .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
        .padding(.leading, readingColumnPaddingInsets.leading)
        .padding(.trailing, readingColumnPaddingInsets.trailing)
        .frame(maxWidth: .infinity)
        .coordinateSpace(.named(Self.contentSpace))
        .hcResignsComposerOnConversationTap {
            guard HCComposerFocusPolicy.resignsOnConversationTap(composerFocused: isComposerFocused, keyboardShown: isSoftwareKeyboardCoveringComposer, hardwareKeyboard: HCComposerFocusPolicy.hardwareKeyboardAttached) else { return false }
            isComposerFocused = false
            return true
        }
    }
}

/// What `ChatFreshRows` re-observes on: the session and its newest rows.
struct FreshRowsKey: Equatable {
    let sessionKey: String?
    let ids: [String]
}

/// Isolated leaf reading `store.usageLimitWaits` so updates for other sessions never invalidate
/// `ChatFeatureView.body`, the message list, or the composer.
struct ChatUsageLimitWaitBanner: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette

    var body: some View {
        if let key = scene.activeSessionKey, let wait = store.usageLimitWaits[key], let at = wait.resumeAt {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Label(HCUsageWaitText.message(resumeAt: at, now: context.date), systemImage: "hourglass")
                    .font(.caption).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.warning.opacity(0.12))
            }
        }
    }
}

/// Isolated leaf reading `store.runnerStates` so background session state flips never rebuild
/// the active chat page or composer (Alma PM-380 / PM-383). Also reads `scene.activeLiveTurnState`
/// synchronously so `run_started` / terminal `new_message` transitions never flash a 36pt banner
/// for 1–2 frames while `ChatLiveTurnObserver` catches up (GH #316).
struct ChatActiveRunnerBanner: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let showsLiveTurn: Bool

    static func shouldShow(runnerState: String?, showsLiveTurn: Bool, liveTurnVisible: Bool) -> Bool {
        runnerState == "running" && !showsLiveTurn && !liveTurnVisible
    }

    var body: some View {
        if let key = scene.activeSessionKey,
           Self.shouldShow(
               runnerState: store.runnerStates[key],
               showsLiveTurn: showsLiveTurn,
               liveTurnVisible: scene.activeLiveTurnState.isVisible
           ) {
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
    }
}

/// Floating jump-to-bottom control (FLP-498). Never floats a duplicate `RunStatusBar` pill;
/// when scrolled away from a live turn, the single circular `.glass` `↓` button carries a subtle
/// running indicator dot instead of stacking a second status bar over the conversation.
struct ChatScrollOverlay: View {
    let scroll: ChatScrollController
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    var leadingPadding: CGFloat? = nil
    var trailingPadding: CGFloat? = nil
    var hideJumpButton: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let showsJumpButton = ChatFloatingScrollAccessoryPolicy.showsJumpToBottomButton(
            showsJumpToBottom: scroll.showsJumpToBottom,
            showsLiveTurn: showsLiveTurn,
            isNearBottom: scroll.isNearBottom,
            hideJumpButton: hideJumpButton
        )
        HStack(alignment: .center, spacing: 8) {
            Spacer(minLength: 4)
            if showsJumpButton {
                ChatJumpToBottomButton(scroll: scroll, showsLiveTurn: showsLiveTurn)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
        .padding(.leading, leadingPadding ?? horizontalPadding)
        .padding(.trailing, trailingPadding ?? horizontalPadding)
        .padding(.bottom, showsJumpButton ? 8 : 0)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(showsJumpButton)
        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: showsJumpButton)
    }
}

/// Single circular native Liquid Glass `↓` jump-to-bottom button, shared between the floating
/// bottom accessory row (aligned with `BackgroundWorkDockView`) and `ChatScrollOverlay`.
struct ChatJumpToBottomButton: View {
    let scroll: ChatScrollController
    let showsLiveTurn: Bool
    @Environment(\.hcPalette) private var palette

    var body: some View {
        let showsRunningOrUnseenDot = ChatFloatingScrollAccessoryPolicy.showsLiveRunIndicatorDot(
            showsLiveTurn: showsLiveTurn,
            isNearBottom: scroll.isNearBottom,
            unseenCount: scroll.unseenCount,
            hasUnseenBottomContent: scroll.hasUnseenBottomContent
        )
        let hasBadge = scroll.unseenCount > 0 || showsRunningOrUnseenDot
        Button {
            scroll.perform(.followBottom)
        } label: {
            Image(systemName: "arrow.down")
                .hcScaledFont(size: 14, weight: .bold)
                .foregroundStyle(palette.textPrimary)
                .frame(width: 26, height: 26)
        }
        .hcNativeGlassButtonStyle(
            prominent: false,
            tint: hasBadge ? palette.accent : nil,
            shape: .circle
        )
        .controlSize(.small)
        .overlay(alignment: .topTrailing) {
            if scroll.unseenCount > 0 {
                Text(scroll.unseenCount > 99 ? "99+" : "\(scroll.unseenCount)")
                    .font(Font.hc(.micro, weight: .bold).monospacedDigit())
                    .contentTransition(.numericText())
                    .foregroundStyle(palette.onAccent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(palette.accent))
                    .offset(x: 4, y: -4)
                    .allowsHitTesting(false)
            } else if showsRunningOrUnseenDot {
                Circle()
                    .fill(palette.accent)
                    .frame(width: 8, height: 8)
                    .offset(x: -1, y: 1)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel(
            scroll.unseenCount > 0
                ? "有 \(scroll.unseenCount) 条新消息，点击回到底部"
                : (showsLiveTurn && !scroll.isNearBottom ? "智能体正在回复，点击回到底部" : "快速回到底部最新消息")
        )
        .accessibilityIdentifier("chat-jump-to-bottom-button")
    }
}

/// Concrete non-generic wrapper for chat top banners hoisted above `ChatTabletopAdaptiveSurface`.
///
/// Keeping these banners in `.safeAreaInset(edge: .top)` preserves `ChatActiveTodosStrip` local
/// `@State expansion` and prevents `inChatSearchBar` `.onAppear` focus/jump replay across Duo
/// Tabletop Posture switches while keeping `ChatFeatureView.body`'s Debug stack frame shallow.
struct ChatHoistedTopBannersStrip: View {
    @Environment(\.hcPalette) private var palette
    let content: () -> AnyView

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .background(palette.canvas)
    }
}

/// Pending scroll restoration carried across a Tabletop Posture surface remount so both
/// mid-message reading offsets inside long replies (`savedGap`) and multi-part search hits
/// (`searchMatchPart`) survive without snapping back to part 0.
enum ChatTabletopScrollRestoreTarget: Equatable, Sendable {
    case savedGap(gap: CGFloat, fallbackAnchorId: String?)
    case searchMatchPart(messageId: String, part: Int)
}

struct ChatTabletopScrollRestorePlan: Equatable, Sendable {
    let sessionKey: String
    let target: ChatTabletopScrollRestoreTarget
}

/// Preserves live reading position (including mid-message offsets inside long replies and multi-part
/// search jumps) and unseen-message counters across Duo Tabletop container switches while cleaning
/// up stale drag/placement state whenever an urgent Book Posture transition forces an immediate exit (FLP-514).
@MainActor
enum ChatTabletopScrollPreserver {
    static func isScrollTransitionInFlight(
        scroll: ChatScrollController,
        searchJumpInFlightUntil: ContinuousClock.Instant? = nil,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        if let searchJumpInFlightUntil, now < searchJumpInFlightUntil {
            return true
        }
        return scroll.isUserScrolling
            || scroll.hasPendingPlacement
            || scroll.isSettlingToBottom
            || scroll.isRestoringAnchor
            || scroll.isRepinning
            || scroll.isVerifyingForeground
    }

    @discardableResult
    static func prepareForPostureSwap(
        scroll: ChatScrollController,
        adapter: (any ChatListViewportAdapter)? = nil,
        activeSessionKey: String?,
        isSearchBarVisible: Bool = false,
        searchQuery: String = "",
        activeSearchMatchMessageId: String? = nil,
        messages: [ChatMessage] = [],
        fallbackAnchorId: String? = nil
    ) -> ChatTabletopScrollRestorePlan? {
        guard let activeSessionKey else { return nil }
        // Clean up any in-flight drag or placement/jump tasks from the outgoing list so a forced
        // Book Posture exit never leaves `isUserScrolling` stuck true or stray tasks targeting a dead view.
        if scroll.isUserScrolling {
            scroll.handle(.scrollPhaseChanged(old: .interacting, new: .idle))
        }
        adapter?.cancelPendingCommands()
        scroll.cancelAll()

        let wasFollowing = scroll.followLatch.isFollowing
        scroll.rememberCurrentAnchor()
        if !wasFollowing,
           case .bottom = scroll.environment.initialPlacement(activeSessionKey),
           let fallbackAnchorId {
            scroll.environment.rememberAnchor(fallbackAnchorId, activeSessionKey)
        }
        if scroll.pendingRecoveryRemount == nil {
            scroll.pendingRecoveryRemount = wasFollowing ? .bottom : .anchor
        }
        guard !wasFollowing else { return nil }

        let rememberedId: String? = {
            if case let .anchor(id) = scroll.environment.initialPlacement(activeSessionKey) {
                return id
            }
            return nil
        }()

        // 1. Multi-part search hit: re-center the exact matched part in the new viewport.
        if isSearchBarVisible,
           let targetId = activeSearchMatchMessageId,
           rememberedId == targetId {
            let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty,
               let message = messages.first(where: { $0.id == targetId }) {
                let hitPart = ChatCollectionLayoutInput.searchHitPart(in: message, query: trimmed)
                if hitPart > 0 {
                    return ChatTabletopScrollRestorePlan(
                        sessionKey: activeSessionKey,
                        target: .searchMatchPart(messageId: targetId, part: hitPart)
                    )
                }
            }
        }

        // 2. General mid-message reading offset: preserve exact distance-from-bottom gap across remount
        //    so readers scrolled midway inside a long multi-part reply never snap back to part 0.
        if let adapter,
           adapter.viewportOverlapsContent != false,
           let savedGap = adapter.distanceFromBottom,
           savedGap.isFinite,
           savedGap > HCChatScrollRecoveryPolicy.rebuildSnapTolerance {
            return ChatTabletopScrollRestorePlan(
                sessionKey: activeSessionKey,
                target: .savedGap(gap: savedGap, fallbackAnchorId: rememberedId)
            )
        }
        return nil
    }
}
