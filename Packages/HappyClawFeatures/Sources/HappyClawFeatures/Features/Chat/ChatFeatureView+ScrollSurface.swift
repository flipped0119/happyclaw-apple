import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// The scroll surface of the conversation: the SwiftUI `LazyVStack` list, or on the Mac the
/// AppKit table (`HCChatListEnginePolicy`). Both feed the same `ChatScrollController`.
extension ChatFeatureView {
    var listEngine: HCChatListEngine { HCChatListEnginePolicy.current }

    /// The engine drawing this surface. The table needs rows to show: the loading placeholder
    /// and the empty-conversation hero stay on the SwiftUI list.
    var surfaceEngine: HCChatListEngine {
        guard listEngine == .table, openingPhase == .content,
              !scene.activeMessages.isEmpty || showsLiveTurn else { return .swiftUI }
        return .table
    }

    @ViewBuilder
    var messageScrollSurface: some View {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        if surfaceEngine == .table {
            forwardingScrollEvents(tableScrollSurface)
        } else {
            forwardingScrollEvents(swiftUIScrollSurface)
        }
        #else
        forwardingScrollEvents(swiftUIScrollSurface)
        #endif
    }

    /// Scope `ScrollViewReader` to the scroll surface so a session switch hands the adapter a
    /// proxy bound to the live `ScrollView`. Recovery remounts the surface through the adapter's
    /// `surfaceToken`; the controller keeps its rebuild budget across that `.mount` (same session key).
    var swiftUIScrollSurface: some View {
        ScrollViewReader { proxy in
            // Read once: each `activeMessages` read re-checks the memo inputs.
            let timeline = scene.activeMessages
            ScrollView {
                swiftUIListContent(timeline: timeline)
            }
            // iOS / iPadOS: the `UICollectionView` list takes the ScrollView's place; the modifiers
            // below apply to whichever is drawn.
            .chatListEngine(self, timeline: timeline)
            .hcSoftScrollEdge()
            .hcTopScrollEdgeBlur(isContentUnderBar: isContentUnderTopBar)
            .overlay(alignment: .bottom) { HCFooterFog(color: palette.canvas) }
            .accessibilityIdentifier("chat-message-scroll")
            // Row expand/collapse flags and row sheets live at list scope so a recycled row
            // comes back with its state on its first frame (no height jump on re-entry).
            .environment(\.chatRowUIState, rowUIState)
            .modifier(ChatRowActionPresenter(action: $rowAction))
            // Persona ChatPanel / Apple iOS 18+ fine-grained scroll anchors:
            // - `.top` for alignment so short threads sit naturally at the top
            // - `.bottom` for initialOffset so opening a session lands at the newest message
            // - `.bottom` for sizeChanges so live streaming stays pinned at 120Hz natively
            //   WITHOUT manual `proxy.scrollTo` loops fighting ScrollView's contentOffset!
            .defaultScrollAnchor(.top, for: .alignment)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(followsBottomOnSizeChange ? .bottom : nil, for: .sizeChanges)
            .environment(\.chatRowPin, rowPin)
            .scrollDismissesKeyboard(.interactively)
            .onScrollPhaseChange { oldPhase, newPhase in
                scroll.handle(.scrollPhaseChanged(old: .init(oldPhase), new: .init(newPhase)))
            }
            // One observer instead of three: SwiftUI runs every transform on every scrolled
            // frame, so the top-bar flag, the reading band and the bottom bucket are sampled
            // together and each consumer is told only when its own part changed.
            .onScrollGeometryChange(for: ScrollSample.self) { geo in
                ScrollSample(
                    isContentUnderTopBar: geo.contentOffset.y + geo.contentInsets.top > 1,
                    band: VisibleBand(geo),
                    // `nil` before container layout so no synthetic bucket is emitted.
                    bucket: geo.containerSize.height > 0 ? HCChatScrollPolicy.bottomBucket(
                        contentOffsetY: geo.contentOffset.y,
                        contentHeight: geo.contentSize.height,
                        containerHeight: geo.containerSize.height,
                        topInset: geo.contentInsets.top
                    ) : nil
                )
            } action: { old, new in
                handleScrollSample(from: old, to: new, tracker: viewport.tracker)
            }
            .overlay(alignment: .bottom) {
                // Leaf view: scroll-state changes re-render only the overlay, not the whole list.
                ChatScrollOverlay(scroll: scroll, showsLiveTurn: showsLiveTurn, horizontalPadding: horizontalPadding)
            }
            .onAppear {
                viewport.proxy = proxy
                mountScrollSurface(activeListViewport)
            }
        }
    }

    /// Keep the end of the content in view while it grows: only while following the bottom, and
    /// not while a tapped row's disclosure settles (`ChatRowPin`).
    var followsBottomOnSizeChange: Bool {
        scroll.followLatch.isFollowing && !rowPin.isSettling
    }

    /// A surface appeared: point the controller at its adapter and land.
    func mountScrollSurface(_ adapter: any ChatListViewportAdapter) {
        bindScrollEnvironment(adapter: adapter)
        renderTargetId = rememberedAnchorId()
        liveTurn = ChatLiveTurnState(reducer: scene.activeReducer)
        scroll.handle(.mount(sessionKey: scene.activeSessionKey))
        if scene.activeSessionKey != nil {
            HCInteractionTiming.endAfterFirstFrame(.sessionOpen, scope: scene.timingScope)
        }
    }

    /// Applies one scroll-geometry sample: the top-bar flag, the reading band (SwiftUI list only:
    /// the table reads its geometry on demand) and the bottom bucket.
    func handleScrollSample(from old: ScrollSample, to new: ScrollSample, tracker: ChatVisibleRowTracker?) {
        for change in ScrollSample.changes(from: old, to: new) {
            switch change {
            case .underTopBar(let under):
                isContentUnderTopBar = under
            case .band(let band):
                tracker?.setViewport(
                    top: CGFloat(band.top),
                    bottom: CGFloat(band.bottom),
                    contentHeight: CGFloat(band.contentHeight)
                )
            case .bucket(let bucket):
                scroll.handle(.bucketChanged(bucket))
                collapseRenderWindowIfIdle()
            }
        }
    }

    /// Conversation changes every engine forwards to the controller.
    func forwardingScrollEvents<Surface: View>(_ surface: Surface) -> some View {
        surface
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
            .onChange(of: timelineShape) { old, new in
                if ChatTimelineShape.isReshaped(from: old, to: new) {
                    scroll.handle(.timelineReshaped)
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
            .onChange(of: liveTurn.isStreaming) { _, streaming in
                scroll.handle(.streamingChanged(isStreaming: streaming))
                if !streaming { collapseRenderWindowIfIdle() }
            }
            .onChange(of: reduceMotion) { _, value in
                Self.syncReduceMotion(value, viewport: viewport, scroll: scroll, tableViewport: tableViewport)
            }
            .onChange(of: isKeyboardActive) { _, active in
                store.isChatKeyboardActive = active
                scroll.handle(.keyboardChanged(isActive: active))
            }
    }

    /// "Load older messages": tapping loads a page; scrolling it into view loads one only after
    /// the reader actually scrolled up, deduplicated by the oldest rendered message.
    func loadOlderButton(renderedStartIndex: Int, oldestId: String?) -> some View {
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
                  scroll.isUserScrolling || (scroll.isFarFromBottom && (renderedStartIndex == 0 || (scroll.hasSettledInitialScroll && !scroll.isRestoringAnchor))),
                  let oldestId,
                  oldestId != lastAutoPaginatedOldestId else {
                return
            }
            lastAutoPaginatedOldestId = oldestId
            loadOlderMessagesKeepingPosition()
        }
    }
}
