import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

#if canImport(UIKit)
extension ChatFeatureView {
    /// The iOS / iPadOS engine's surface: the same overlays and controller wiring as the SwiftUI
    /// list, drawn by `ChatCollectionList`. The collection view sets its own accessibility
    /// identifier (`chat-message-scroll`), edge effects and keyboard dismissal.
    var collectionScrollSurface: some View {
        collectionMessageList(timeline: scene.activeMessages)
            .hcSoftScrollEdge()
            .hcTopScrollEdgeBlur(isContentUnderBar: isContentUnderTopBar)
            .overlay(alignment: .bottom) { HCFooterFog(color: palette.canvas) }
            // Row expand/collapse flags and row sheets live at list scope so a recycled row
            // comes back with its state on its first frame.
            .environment(\.chatRowUIState, rowUIState)
            .modifier(ChatRowActionPresenter(action: $rowAction))
            .environment(\.chatRowPin, rowPin)
            .overlay(alignment: .bottom) {
                ChatScrollOverlay(scroll: scroll, showsLiveTurn: showsLiveTurn, horizontalPadding: horizontalPadding)
            }
            .onAppear {
                mountScrollSurface(collectionViewport)
                #if DEBUG
                ChatStressAutopilot.shared.rowUI = rowUIState
                ChatStressAutopilot.shared.rowPin = rowPin
                ChatStressAutopilot.shared.startIfRequested(scene: scene)
                #endif
            }
    }

    /// The `UICollectionView` list. Like the `LazyVStack` it lays out the render window's tail
    /// (`ChatCollectionTimelineWindow`), released a page at a time towards older messages.
    func collectionMessageList(timeline: [ChatMessage]) -> some View {
        ChatCollectionList(
            model: collectionListModel(window: collectionTimelineWindow(timeline), fullTimeline: timeline),
            adapter: collectionViewport,
            callbacks: collectionCallbacks
        )
        // Scroll under the navigation bar like the SwiftUI `ScrollView`; UIKit insets the content.
        .ignoresSafeArea(.container, edges: .top)
    }

    func collectionTimelineWindow(_ timeline: [ChatMessage]) -> ChatCollectionTimelineWindow<ChatMessage> {
        ChatCollectionTimelineWindow(
            timeline: timeline, window: renderWindow, sessionKey: scene.activeSessionKey, including: renderTargetId
        )
    }

    func collectionListModel(
        window: ChatCollectionTimelineWindow<ChatMessage>,
        fullTimeline: [ChatMessage]? = nil
    ) -> ChatCollectionListModel {
        let perf = HCPerf.begin(.listModel)
        defer { HCPerf.end(perf) }
        let keyed = fullTimeline.map { ChatRowKeys.keyedSlice(of: $0, startIndex: window.hiddenCount) }
            ?? ChatRowKeys.keyed(window.rendered)
        var rowKeyByMessageId: [String: String] = Dictionary(minimumCapacity: keyed.count)
        var messageIdByRowKey: [String: String] = Dictionary(minimumCapacity: keyed.count)
        var messagesByRowKey: [String: ChatMessage] = Dictionary(minimumCapacity: keyed.count)
        var partsByRowKey: [String: [HCAnswerPart]] = [:]
        for row in keyed {
            let msg = row.message
            if rowKeyByMessageId[msg.id] == nil { rowKeyByMessageId[msg.id] = row.id }
            messageIdByRowKey[row.id] = msg.id
            messagesByRowKey[row.id] = msg
            if ChatCollectionLayoutInput.splitsIntoParts(msg) {
                let texts = HCAnswerParts.cached(id: msg.id, content: msg.content)
                if texts.count > 1 { partsByRowKey[row.id] = texts }
            }
        }
        // Reading the fold flags here makes a fold re-render the list with the chunk rows added
        // or removed; each flag is observed on its own.
        let rowUI = rowUIState
        let visible = Dictionary(partsByRowKey.map { rowKey, messageParts in
            (rowKey, ChatCollectionCodeFold.visibleParts(messageParts) {
                rowUI.isCodeExpanded(ChatRowUIStateStore.key(scope: rowKey, part: $0), fingerprint: $1)
            })
        }, uniquingKeysWith: { _, latest in latest })
        let input = ChatCollectionLayoutInput(
            isLoadingPlaceholder: openingPhase == .loading,
            messageIds: keyed.map(\.id),
            partIndices: visible,
            showsLiveTurn: showsLiveTurn,
            hasOlderMessages: window.hasOlderRows(serverHasMore: scene.activeHasMoreMessages),
            showsLiveNotice: !store.wsConnected && liveTurn.isActivelyRunning,
            chatError: store.chatError
        )
        let rowContext = ChatMessageRowState.Context(store: store, scene: scene)
        let chatError = store.chatError
        let workspaceKey = scene.selectedWorkspace?.jid
        let isLoadingOlder = scene.isLoadingOlderMessages
        let content: (ChatCollectionItemID) -> ChatCollectionRowContent? = { id in
            switch id {
            case .loading: return .loading
            case .emptyState: return .emptyState(ChatEmptySurface.resolve(chatError: chatError), workspaceKey: workspaceKey)
            case .loadOlder: return .loadOlder(isLoading: isLoadingOlder)
            case let .message(rowKey):
                guard let message = messagesByRowKey[rowKey] else { return nil }
                let explicitKey = rowKey == message.sendKey ? nil : rowKey
                if let messageParts = partsByRowKey[rowKey] {
                    let part = ChatMessageTextPart(index: 0, parts: messageParts, lastVisible: visible[rowKey]?.last)
                    return .messagePart(message, rowContext.state(for: message), part, rowKey: explicitKey)
                }
                return .message(message, rowContext.state(for: message), rowKey: explicitKey)
            case let .messagePart(rowKey, index):
                guard let message = messagesByRowKey[rowKey], let messageParts = partsByRowKey[rowKey],
                      messageParts.indices.contains(index) else { return nil }
                let explicitKey = rowKey == message.sendKey ? nil : rowKey
                let part = ChatMessageTextPart(index: index, parts: messageParts, lastVisible: visible[rowKey]?.last)
                return .messagePart(message, rowContext.state(for: message), part, rowKey: explicitKey)
            case .liveNotice: return .liveNotice
            case .liveTurn: return .liveTurn
            case .errorBanner: return chatError.map { .errorBanner($0) }
            }
        }
        return ChatCollectionListModel(
            itemIDs: input.itemIDs(),
            content: content,
            view: { collectionRowView($0) },
            column: ChatCollectionColumn(
                horizontalPadding: horizontalPadding,
                contentMaxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform)
            ),
            foldRequest: ChatCollectionCodeFold.request(for: rowUI.lastFold, parts: partsByRowKey),
            rowKeyByMessageId: rowKeyByMessageId,
            messageIdByRowKey: messageIdByRowKey
        )
    }

    func collectionRowView(_ content: ChatCollectionRowContent) -> AnyView {
        if case let .loadOlder(isLoading) = content {
            return AnyView(ChatLoadOlderButton(isLoading: isLoading) { loadOlderInCollection() })
        }
        return content.listContent.map(listRowView) ?? AnyView(EmptyView())
    }

    var collectionCallbacks: ChatCollectionCallbacks {
        let scroll = scroll
        let rowPin = rowPin
        return ChatCollectionCallbacks(
            scrollPhaseChanged: { old, new in scroll.handle(.scrollPhaseChanged(old: old, new: new)) },
            bucketChanged: { bucket in
                scroll.handle(.bucketChanged(bucket))
                // Back at the bottom after reading far up: drop the released rows again.
                collapseRenderWindowIfIdle()
            },
            contentUnderTopBarChanged: { isContentUnderTopBar = $0 },
            loadOlderBecameVisible: { collectionLoadOlderBecameVisible() },
            isFollowingBottom: { scroll.followLatch.isFollowing && !scroll.isUserScrolling && !rowPin.isSettling },
            resignComposerOnTap: {
                guard HCComposerFocusPolicy.resignsOnConversationTap(
                    composerFocused: isComposerFocused,
                    keyboardShown: isHardwareOrSoftwareKeyboardShown,
                    hardwareKeyboard: HCComposerFocusPolicy.hardwareKeyboardAttached
                ) else { return false }
                isComposerFocused = false
                return true
            },
            collectionViewDidAttach: { collectionView in
                #if DEBUG
                ChatStressAutopilot.shared.collectionView = collectionView
                #endif
            }
        )
    }

    /// The pagination row scrolled into view: fetch the next older page once per oldest message,
    /// and only after the reader moved away from the bottom (as the SwiftUI list's `onAppear`).
    func collectionLoadOlderBecameVisible() {
        let window = collectionTimelineWindow(scene.activeMessages)
        let oldestId = window.rendered.first?.id
        guard ChatCollectionPagination.shouldAutoLoad(
            isLoading: scene.isLoadingOlderMessages,
            hasOlderMessages: window.hasOlderRows(serverHasMore: scene.activeHasMoreMessages),
            isUserScrolling: scroll.isUserScrolling,
            isFarFromBottom: scroll.isFarFromBottom,
            oldestId: oldestId,
            lastAutoLoadedOldestId: lastAutoPaginatedOldestId
        ) else { return }
        lastAutoPaginatedOldestId = oldestId
        loadOlderInCollection()
    }

    /// Releases the next local page above the window, or fetches one from the server and then
    /// releases it. The collection view keeps the reader's row in place when rows are prepended
    /// (content-offset compensation), so no anchor round trip through the controller is needed.
    func loadOlderInCollection() {
        guard !scene.isLoadingOlderMessages else { return }
        let scene = scene
        let key = scene.activeSessionKey
        if collectionTimelineWindow(scene.activeMessages).hiddenCount > 0 {
            updateRenderWindow({ $0.revealOlder(scene.activeMessages, sessionKey: key, including: renderTargetId) }) {}
            return
        }
        Task {
            await scene.loadOlderMessages()
            guard scene.activeSessionKey == key else { return }
            updateRenderWindow({ $0.revealAll(scene.activeMessages, sessionKey: key) }) {}
        }
    }
}

#endif
