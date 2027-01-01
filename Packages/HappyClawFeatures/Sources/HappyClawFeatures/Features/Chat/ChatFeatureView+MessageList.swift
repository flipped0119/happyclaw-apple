import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawKit

extension ChatFeatureView {
    /// Placeholder until the first messages of the open session are known (see `ChatOpeningPhase`).
    var openingPhase: ChatOpeningPhase {
        let loading = scene.activeSessionKey.map { store.loadingMessageKeys.contains($0) } ?? false
        return ChatOpeningPhase.resolve(isLoading: loading, hasMessages: !scene.activeMessages.isEmpty)
    }

    var chatContentVStack: some View {
        VStack(spacing: 0) {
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
                    // Mount compact top floating chrome in `.hcSafeAreaBar(edge: .top)` so native
                    // `.glass` buttons live in UIKit's top safe-area bar above `UICollectionView`
                    // (guaranteed hit-testing even while scrolled messages pass behind them).
                    #if canImport(UIKit)
                    .hcSafeAreaBar(edge: .top, spacing: 0) {
                        if isCompactFloatingEligible {
                            HStack(spacing: 0) {
                                ChatCompactTopCapsule(
                                    onToggleSearch: { toggleChatSearchBar() },
                                    onToggleInspector: { toggleInspector() },
                                    onOpenInspectorFromMenu: { openInspectorFromMenu() }
                                )
                                Spacer(minLength: 0)
                            }
                            .padding(.leading, 12)
                            .padding(.top, 4)
                            .padding(.bottom, 4)
                            .transition(.opacity)
                        }
                    }
                    #endif
                    // Mount composer & bottom docks in `.safeAreaInset(edge: .bottom)` outside `.id`
                    // so session switches preserve composer focus while `ScrollView` extends beneath
                    // the translucent Liquid Glass capsule without occluding the tail message.
                    // Keep `BackgroundWorkDockView` and approval banner outside the compact collapse
                    // branch so collapsing the composer never destroys inline worker follow-up drafts.
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        chatBottomInsetContainer
                    }
            }
            .background(palette.canvas.ignoresSafeArea())
            .onGeometryChange(for: CGFloat.self) { Self.macOnlyHeight($0) } action: { chatColumnHeight = $0 }
            .background { ChatLiveTurnObserver(state: $liveTurn) { scroll.handle(.streamDeltaArrived) } }
            #if canImport(UIKit)
            .background {
                ChatCompactFloatingObservers(controller: compactFloating) {
                    _ = compactFloating.handleFocusOrDraftSettled(inputs: compactFloatingInputs)
                }
            }
            .onChange(of: isKeyboardActive) { wasActive, nowActive in
                if wasActive && !nowActive {
                    withAnimation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion)) {
                        _ = compactFloating.handleFocusOrDraftSettled(inputs: compactFloatingInputs)
                    }
                }
            }
            #endif
            .modifier(ChatPageSideEffectsModifier(
                scroll: scroll,
                isComposerFocused: $isComposerFocused,
                onOlderPagingDragRetry: { retryOlderPagingOnDragStart() }
            ))
            .onChange(of: scene.activeSessionKey) { oldKey, _ in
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
                // Read the new session's live turn now, not a frame later via the observer.
                liveTurn = ChatLiveTurnState(reducer: scene.activeReducer)
                renderTargetId = rememberedAnchorId()
                isSearchBarVisible = false
                inChatSearchQuery = ""
                cachedSearchMatchIds = []
            }
            .onChange(of: FreshRowsKey(sessionKey: scene.activeSessionKey, ids: ChatRowKeys.keyedSlice(of: scene.activeMessages, startIndex: max(0, scene.activeMessages.count - 4)).map(\.id)), initial: true) { _, key in
                let messages = scene.activeMessages
                let start = max(0, messages.count - ChatRenderWindow.pageSize)
                freshRows.observe(ChatRowKeys.keyedSlice(of: messages, startIndex: start).map(\.id), sessionKey: key.sessionKey)
            }
            .onChange(of: scene.activeMessages.isEmpty, initial: true) { _, _ in
                renderWindow.anchor(scene.activeMessages, sessionKey: scene.activeSessionKey)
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

    private var chatBottomInsetContainer: some View {
        VStack(spacing: 0) {
            // Unified background work dock (delegated Workers + SDK background tasks) above composer.
            // Self-hiding and observation-isolated, and kept mounted across compact composer collapse
            // so inline worker follow-up drafts and expansion state are never destroyed.
            BackgroundWorkDockView(isKeyboardActive: isKeyboardActive)
                .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
                .padding(.horizontal, horizontalPadding)
                .frame(maxWidth: .infinity)

            // Leaf view reading `workItemsStore` directly so `ChatFeatureView.body` stays
            // unsubscribed from full `workItems` updates while keeping approvals pinned above composer.
            WorkItemApprovalComposerBanner(horizontalPadding: composerHorizontalPadding)

            if isCompactFloatingCollapsed {
                #if canImport(UIKit)
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    ChatCompactBottomCluster(
                        scroll: scroll,
                        onStop: { Task { await scene.stopActiveSession() } },
                        onAttachAction: { action in
                            withAnimation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion)) {
                                compactFloating.expandAndAttach(action)
                            }
                        },
                        onExpand: {
                            withAnimation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion)) {
                                compactFloating.expandAndFocus()
                            }
                            isComposerFocused = true
                        }
                    )
                }
                .padding(.trailing, 14)
                .padding(.top, 6)
                .padding(.bottom, 10)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
                #else
                Color.clear
                    .frame(height: 60)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                #endif
            } else {
                composerBottomDock
            }
        }
    }

    private var composerBottomDock: some View {
        @Bindable var bindableCompactFloating = compactFloating
        return VStack(spacing: 0) {
            GlassChatComposer(
                isComposerFocused: $isComposerFocused,
                isKeyboardActive: isKeyboardActive,
                isSoftwareKeyboardVisible: isSoftwareKeyboardCoveringComposer,
                pendingCompactAttachAction: $bindableCompactFloating.pendingAttachAction,
                isComposerModalPresented: $bindableCompactFloating.isComposerModalPresented
            )
            .frame(maxWidth: HCReadingColumnPolicy.composerMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
            .padding(.horizontal, composerHorizontalPadding)
            .padding(.top, 4)
            .padding(.bottom, isKeyboardActive ? 4 : 0)
            // Only the macOS centred composer reads these heights; on iOS they changed every
            // keyboard frame and re-rendered the page for nothing, so iOS reports a constant.
            .onGeometryChange(for: CGFloat.self) { Self.macOnlyHeight($0) } action: { composerHeight = $0 }
            .padding(.bottom, centeredComposerLift)
            .frame(maxWidth: .infinity)
            .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: centersComposer)
            .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: scene.activeFollowUps.count)
        }
        .background { ChatComposerDockBackground() }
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

/// Keeps the bottom composer dock clear for Liquid Glass refraction under normal transparency,
/// while restoring a crisp canvas backing when Reduce Transparency or reduced glass is enabled.
private struct ChatComposerDockBackground: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        palette.canvas
            .opacity((reduceTransparency || palette.reduceGlassEffects) ? 1 : 0)
            .ignoresSafeArea(edges: .bottom)
    }
}

/// Isolates pure side-effect `.onChange(of:)` subscriptions (`hcScenePhase`, `AppLockCoordinator`,
/// `scrollActionCount`, `focusComposerTrigger`) so none of them invalidate `ChatFeatureView.body`.
private struct ChatPageSideEffectsModifier: ViewModifier {
    @Environment(\.hcScenePhase) private var scenePhase
    @Environment(AppStore.self) private var store
    let scroll: ChatScrollController
    @Binding var isComposerFocused: Bool
    let onOlderPagingDragRetry: () -> Void

    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }

    func body(content: Content) -> some View {
        content
            .onChange(of: scroll.scrollActionCount) { _, _ in
                HCHaptics.light()
            }
            .onChange(of: scroll.olderPagingDragRetryCount) { _, _ in
                onOlderPagingDragRetry()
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
            .onChange(of: store.focusComposerTrigger) { _, _ in
                isComposerFocused = true
            }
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
        .padding(.horizontal, horizontalPadding)
        .frame(maxWidth: .infinity)
        .coordinateSpace(.named(Self.contentSpace))
        .hcResignsComposerOnConversationTap {
            guard HCComposerFocusPolicy.resignsOnConversationTap(composerFocused: isComposerFocused, keyboardShown: isSoftwareKeyboardCoveringComposer, hardwareKeyboard: HCComposerFocusPolicy.hardwareKeyboardAttached) else { return false }
            isComposerFocused = false
            return true
        }
    }
}

extension ChatFeatureView {
    /// The rendered tail the list lays out, for `ChatTimelineShape.isReshaped`.
    var timelineShape: ChatTimelineShape {
        ChatTimelineShape(
            sessionKey: scene.activeSessionKey,
            rendered: renderWindow.visible(scene.activeMessages, sessionKey: scene.activeSessionKey, including: renderTargetId),
            showsLiveTurn: showsLiveTurn
        )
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

/// Floating run status and jump-to-bottom button. Reads the scroll controller's observable state so
/// `ChatFeatureView.body` does not depend on it.
struct ChatScrollOverlay: View {
    let scroll: ChatScrollController
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    var hideJumpButton: Bool = false
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var overlayGlassNS

    var body: some View {
        // Only float RunStatusBar when the user scrolled away from the live turn at the bottom,
        // preventing overlap with `StreamingTurnRow`'s own inline status indicator.
        let showFloatingStatus = showsLiveTurn && !scroll.isNearBottom
        let showsJumpButton = !hideJumpButton && scroll.showsJumpToBottom
        let isAnyControlVisible = showFloatingStatus || showsJumpButton
        // Keep `HCGlassEffectGroup` permanently mounted so Liquid Glass morphs cleanly between
        // states instead of tearing down and recreating the `GlassEffectContainer`.
        HCGlassEffectGroup(spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                if showFloatingStatus {
                    Button {
                        scroll.perform(.followBottom)
                    } label: {
                        ChatLiveRunStatusBar()
                    }
                    .buttonStyle(HCTactileButtonStyle(.capsule))
                    .hcGlassMorphID("run-status", in: overlayGlassNS)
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
                                .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
                                .contentShape(Circle())

                            if scroll.unseenCount > 0 {
                                Text(scroll.unseenCount > 99 ? "99+" : "\(scroll.unseenCount)")
                                    .font(Font.hc(.micro, weight: .bold).monospacedDigit())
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
                    .buttonStyle(.plain)
                    .hcLiquidGlass(in: Circle(), interactive: true, tinted: scroll.hasUnseenBottomContent || scroll.unseenCount > 0)
                    .hcGlassMorphID("jump-bottom", in: overlayGlassNS)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                    .accessibilityLabel(scroll.unseenCount > 0 ? "有 \(scroll.unseenCount) 条新消息，点击回到底部" : "快速回到底部最新消息")
                }
            }
            .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
            .padding(.horizontal, horizontalPadding)
            .padding(.bottom, isAnyControlVisible ? 8 : 0)
            .frame(maxWidth: .infinity)
        }
        .allowsHitTesting(isAnyControlVisible)
        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: showFloatingStatus)
        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: showsJumpButton)
    }
}
