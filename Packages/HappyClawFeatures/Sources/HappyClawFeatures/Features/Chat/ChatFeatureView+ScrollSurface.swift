import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawFeatureSupport

/// The scroll surface of the conversation, drawn by the engine `HCChatListEnginePolicy` picks:
/// the SwiftUI `LazyVStack` list, the Mac's AppKit table or the iOS `UICollectionView`. All
/// three feed the same `ChatScrollController`.
extension ChatFeatureView {
    var listEngine: HCChatListEngine { HCChatListEnginePolicy.current }

    /// The engine drawing this surface. The table needs rows to show: the loading placeholder
    /// and the empty-conversation hero stay on the SwiftUI list. The collection view draws those
    /// itself.
    var surfaceEngine: HCChatListEngine {
        switch listEngine {
        case .swiftUI, .collectionView:
            return listEngine
        case .table:
            guard openingPhase == .content, !scene.activeMessages.isEmpty || showsLiveTurn else { return .swiftUI }
            return .table
        }
    }

    /// The adapter of the surface on screen.
    var activeListViewport: any ChatListViewportAdapter {
        switch surfaceEngine {
        case .swiftUI: viewport
        case .table: tableViewport
        case .collectionView: collectionViewport
        }
    }

    /// Only the engine on screen is built: the other surfaces' content (render window, fresh
    /// rows, pending sends) is never evaluated.
    @ViewBuilder
    var messageScrollSurface: some View {
        Group {
            switch surfaceEngine {
            case .swiftUI:
                swiftUIScrollSurface
            case .table:
                #if canImport(AppKit) && !targetEnvironment(macCatalyst)
                tableScrollSurface
                #else
                // Unreachable: the policy never picks the table where AppKit cannot host it.
                swiftUIScrollSurface
                #endif
            case .collectionView:
                #if canImport(UIKit)
                collectionScrollSurface
                #else
                // Unreachable: the policy never picks the collection view without UIKit.
                swiftUIScrollSurface
                #endif
            }
        }
        .environment(\.chatScrollSelectionGate, scroll.selectionGate)
        .background {
            ChatScrollEventForwarder(
                store: store,
                scene: scene,
                scroll: scroll,
                viewport: viewport,
                tableViewport: tableViewport,
                collectionViewport: collectionViewport,
                renderWindow: renderWindow,
                renderTargetId: renderTargetId,
                showsLiveTurn: showsLiveTurn,
                isStreaming: liveTurn.isStreaming,
                reduceMotion: reduceMotion,
                isKeyboardActive: isKeyboardActive,
                onRenderWindowChanged: {
                    let action = afterWindowChange
                    afterWindowChange = nil
                    action?()
                },
                onStreamingStopped: { collapseRenderWindowIfIdle() }
            )
        }
    }

    /// Scope `ScrollViewReader` to the scroll surface so a session switch hands the adapter a
    /// proxy bound to the live `ScrollView`. Recovery remounts the surface through the adapter's
    /// `surfaceToken`; the controller keeps its rebuild budget across that `.mount` (same session key).
    var swiftUIScrollSurface: some View {
        let timeline = scene.activeMessages
        #if canImport(UIKit)
        return ChatSwiftUISurfaceView(
            viewport: viewport,
            scroll: scroll,
            rowUIState: rowUIState,
            rowPin: rowPin,
            rowAction: $rowAction,
            isContentUnderTopBar: isContentUnderTopBar,
            followsBottomOnSizeChange: followsBottomOnSizeChange,
            showsLiveTurn: showsLiveTurn,
            horizontalPadding: horizontalPadding,
            hideJumpButton: isCompactFloatingCollapsed,
            dockInsetBridge: dockInsetBridge,
            content: { AnyView(swiftUIListContent(timeline: timeline)) },
            onScrollSample: { old, new in
                handleScrollSample(from: old, to: new, tracker: viewport.tracker)
            },
            onAppearWithProxy: { proxy in
                viewport.proxy = proxy
                mountScrollSurface(viewport)
            }
        )
        #else
        return ChatSwiftUISurfaceView(
            viewport: viewport,
            scroll: scroll,
            rowUIState: rowUIState,
            rowPin: rowPin,
            rowAction: $rowAction,
            isContentUnderTopBar: isContentUnderTopBar,
            followsBottomOnSizeChange: followsBottomOnSizeChange,
            showsLiveTurn: showsLiveTurn,
            horizontalPadding: horizontalPadding,
            hideJumpButton: isCompactFloatingCollapsed,
            content: { AnyView(swiftUIListContent(timeline: timeline)) },
            onScrollSample: { old, new in
                handleScrollSample(from: old, to: new, tracker: viewport.tracker)
            },
            onAppearWithProxy: { proxy in
                viewport.proxy = proxy
                mountScrollSurface(viewport)
            }
        )
        #endif
    }

    /// Keep the end of the content in view while it grows: only while following the bottom, and
    /// not while a tapped row's disclosure settles (`ChatRowPin`).
    var followsBottomOnSizeChange: Bool {
        scroll.followLatch.isFollowing && !rowPin.isSettling && !scroll.suppressesBottomPinForGlance
    }

    /// A surface appeared: point the controller at its adapter and land.
    func mountScrollSurface(_ adapter: any ChatListViewportAdapter) {
        bindScrollEnvironment(adapter: adapter)
        rowPin.stopFollowingBottom = { [weak scroll] in scroll?.perform(.reading) }
        renderTargetId = rememberedAnchorId()
        liveTurn = ChatLiveTurnState(reducer: scene.activeReducer)
        loadingProjection = ChatSessionLoadingProjection(
            sessionKey: scene.activeSessionKey,
            isLoading: ChatSessionLoadingObserver.isActiveSessionLoading(
                activeSessionKey: scene.activeSessionKey,
                loadingMessageKeys: store.loadingMessageKeys
            )
        )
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

    /// "Load older messages" of the SwiftUI list and the Mac table: tapping loads a page;
    /// scrolling it into view loads one by itself (`ChatLoadOlderAutoPagination`).
    func loadOlderButton(isLoading: Bool, renderedStartIndex: Int, oldestId: String?) -> some View {
        ChatLoadOlderButton(isLoading: isLoading) {
            loadOlderMessagesKeepingPosition()
        }
        .onAppear {
            guard ChatLoadOlderAutoPagination.shouldAutoLoad(
                isLoading: scene.isLoadingOlderMessages,
                isUserScrolling: scroll.isUserScrolling,
                isFarFromBottom: scroll.isFarFromBottom,
                renderedStartIndex: renderedStartIndex,
                hasSettledInitialScroll: scroll.hasSettledInitialScroll,
                isRestoringAnchor: scroll.isRestoringAnchor,
                oldestId: oldestId,
                lastAutoLoadedOldestId: lastAutoPaginatedOldestId
            ), scroll.olderPagingBudget.begin(hasMore: scene.activeHasMoreMessages || renderedStartIndex > 0, isLoading: scene.isLoadingOlderMessages) else { return }
            lastAutoPaginatedOldestId = oldestId
            loadOlderMessagesKeepingPosition(usingClaimedBudget: true)
        }
        .onDisappear {
            scroll.olderPagingBudget.oldestEdgeCleared()
        }
    }
}
