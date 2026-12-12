import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

extension ChatFeatureView {
    /// Placeholder until the first messages of the open session are known (see `ChatOpeningPhase`).
    var openingPhase: ChatOpeningPhase {
        let loading = scene.activeSessionKey.map { store.loadingMessageKeys.contains($0) } ?? false
        return ChatOpeningPhase.resolve(isLoading: loading, hasMessages: !scene.activeMessages.isEmpty)
    }

    var chatContentVStack: some View {
        VStack(spacing: 0) {
                if let key = scene.activeSessionKey, let wait = store.usageLimitWaits[key], let at = wait.resumeAt {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Label(HCUsageWaitText.message(resumeAt: at, now: context.date), systemImage: "hourglass")
                            .font(.caption).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.warning.opacity(0.12))
                    }
                }
                if let key = scene.activeSessionKey, store.runnerStates[key] == "running", !showsLiveTurn {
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

                // One scroll surface per session, opening phase and engine; the SwiftUI adapter's
                // token remounts it to recover a stranded LazyVStack (#44/#58/#136).
                messageScrollSurface
                    .id(ChatOpeningPhase.surfaceIdentity(
                        sessionKey: scene.activeSessionKey,
                        surfaceToken: viewport.surfaceToken,
                        phase: openingPhase,
                        engine: surfaceEngine
                    ))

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
                // Only the macOS centred composer reads these heights; on iOS they changed every
                // keyboard frame and re-rendered the page for nothing, so iOS reports a constant.
                .onGeometryChange(for: CGFloat.self) { Self.macOnlyHeight($0) } action: { composerHeight = $0 }
                .padding(.bottom, centeredComposerLift)
                .frame(maxWidth: .infinity)
                .background(palette.canvas.ignoresSafeArea(edges: .bottom))
                .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: centersComposer)
                .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: scene.activeFollowUps.count)
            }
            .background(palette.canvas.ignoresSafeArea())
            .onGeometryChange(for: CGFloat.self) { Self.macOnlyHeight($0) } action: { chatColumnHeight = $0 }
            .background { ChatLiveTurnObserver(state: $liveTurn) { scroll.handle(.streamDeltaArrived) } }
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
            .onChange(of: FreshRowsKey(sessionKey: scene.activeSessionKey, ids: scene.activeMessages.suffix(4).map(\.id)), initial: true) { _, key in
                freshRows.observe(scene.activeMessages.suffix(ChatRenderWindow.pageSize).map(\.id), sessionKey: key.sessionKey)
            }
            .onChange(of: scene.activeMessages.isEmpty, initial: true) { _, _ in
                renderWindow.anchor(scene.activeMessages, sessionKey: scene.activeSessionKey)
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
}

extension ChatFeatureView {
    /// The `LazyVStack` the SwiftUI engine scrolls.
    func swiftUIListContent(timeline: [ChatMessage]) -> some View {
        LazyVStack(spacing: 16) {
            if openingPhase == .loading, !showsLiveTurn {
                ChatLoadingPlaceholder()
                    .frame(minHeight: 120)
            } else if timeline.isEmpty && !showsLiveTurn {
                switch ChatEmptySurface.resolve(chatError: store.chatError) {
                case .loadFailed(let message): ChatLoadFailedState(message: message)
                case .hero: emptyConversationHero
                }
            } else {
                let rendered = renderWindow.visible(timeline, sessionKey: scene.activeSessionKey, including: renderTargetId)
                if scene.activeHasMoreMessages || rendered.startIndex > 0 {
                    loadOlderButton(renderedStartIndex: rendered.startIndex, oldestId: rendered.first?.id)
                }
                let freshIds = reduceMotion ? [] : freshRows.freshIds(
                    in: rendered, sessionKey: scene.activeSessionKey,
                    isPending: { store.pendingOutgoing[$0] != nil }
                )
                let rowContext = ChatMessageRowState.Context(store: store, scene: scene)
                ForEach(rendered) { message in
                    ChatMessageRow(message: message, state: rowContext.state(for: message)).equatable()
                        // New tail rows ease in; history, pagination and session switches do not.
                        .transition(freshIds.contains(message.id)
                            ? HCMotion.freshRowTransition(isUserRow: !message.isFromMe, reduceMotion: reduceMotion)
                            : .identity)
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
                if showsLiveTurn {
                    if !store.wsConnected && liveTurn.isActivelyRunning {
                        Label("实时输出已中断，重连后将同步", systemImage: "wifi.slash")
                            .font(.caption).foregroundStyle(palette.warning)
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
        .padding(.horizontal, horizontalPadding)
        .padding(.top, 10)
        .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
        .frame(maxWidth: .infinity)
        .coordinateSpace(.named(Self.contentSpace))
        .hcResignsComposerOnConversationTap {
            guard HCComposerFocusPolicy.resignsOnConversationTap(composerFocused: isComposerFocused, keyboardShown: isHardwareOrSoftwareKeyboardShown, hardwareKeyboard: HCComposerFocusPolicy.hardwareKeyboardAttached) else { return false }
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

/// Floating run status and jump-to-bottom button. Reads the scroll controller's observable state so
/// `ChatFeatureView.body` does not depend on it.
struct ChatScrollOverlay: View {
    let scroll: ChatScrollController
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Only float RunStatusBar when the user scrolled away from the live turn at the bottom,
        // preventing overlap with `StreamingTurnRow`'s own inline status indicator.
        let showFloatingStatus = showsLiveTurn && !scroll.isNearBottom
        let showsJumpButton = scroll.showsJumpToBottom
        if showFloatingStatus || showsJumpButton {
            HCGlassEffectGroup(spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    if showFloatingStatus {
                        Button {
                            scroll.perform(.followBottom)
                        } label: {
                            ChatLiveRunStatusBar()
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
}
