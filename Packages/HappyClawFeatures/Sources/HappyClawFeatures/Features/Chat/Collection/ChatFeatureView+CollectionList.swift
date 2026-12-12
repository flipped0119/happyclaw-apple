import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

extension ChatFeatureView {
    /// The adapter of the engine this process draws the list with (`HCChatListEnginePolicy`).
    var activeListViewport: any ChatListViewportAdapter {
        switch HCChatListEnginePolicy.current {
        case .collectionView: collectionViewport
        // The Mac table mounts its own adapter (`tableScrollSurface`); this surface is the SwiftUI one.
        case .swiftUI, .table: viewport
        }
    }
}

extension View {
    /// Engine-selection seam of the message list: the SwiftUI `ScrollView` it is applied to, or
    /// the platform-native list in its place. Modifiers after it (sheets, overlays, environment)
    /// apply to whichever engine is drawn.
    @ViewBuilder
    func chatListEngine(_ chat: ChatFeatureView, timeline: [ChatMessage]) -> some View {
        #if canImport(UIKit)
        if HCChatListEnginePolicy.current == .collectionView {
            chat.collectionMessageList(timeline: timeline)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if canImport(UIKit)
extension ChatFeatureView {
    /// The `UICollectionView` list. It shows the whole local timeline: cells are reused, so the
    /// render window that bounds the `LazyVStack` is not needed and its row count never grows.
    func collectionMessageList(timeline: [ChatMessage]) -> some View {
        ChatCollectionList(
            model: collectionListModel(timeline: timeline),
            adapter: collectionViewport,
            callbacks: collectionCallbacks
        )
        // Scroll under the navigation bar like the SwiftUI `ScrollView`; UIKit insets the content.
        .ignoresSafeArea(.container, edges: .top)
    }

    func collectionListModel(timeline: [ChatMessage]) -> ChatCollectionListModel {
        let input = ChatCollectionLayoutInput(
            isLoadingPlaceholder: openingPhase == .loading,
            messageIds: timeline.map(\.id),
            showsLiveTurn: showsLiveTurn,
            hasOlderMessages: scene.activeHasMoreMessages,
            showsLiveNotice: !store.wsConnected && liveTurn.isActivelyRunning,
            chatError: store.chatError
        )
        let messagesById = Dictionary(timeline.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rowContext = ChatMessageRowState.Context(store: store, scene: scene)
        let chatError = store.chatError
        let workspaceKey = scene.selectedWorkspace?.jid
        let isLoadingOlder = scene.isLoadingOlderMessages
        let content: (ChatCollectionItemID) -> ChatCollectionRowContent? = { id in
            switch id {
            case .loading: return .loading
            case .emptyState: return .emptyState(ChatEmptySurface.resolve(chatError: chatError), workspaceKey: workspaceKey)
            case .loadOlder: return .loadOlder(isLoading: isLoadingOlder)
            case let .message(messageId):
                guard let message = messagesById[messageId] else { return nil }
                return .message(message, rowContext.state(for: message))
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
            )
        )
    }

    func collectionRowView(_ content: ChatCollectionRowContent) -> AnyView {
        switch content {
        case .loading:
            return AnyView(ChatLoadingPlaceholder().frame(minHeight: 120))
        case let .emptyState(surface, _):
            switch surface {
            case let .loadFailed(message): return AnyView(ChatLoadFailedState(message: message))
            case .hero: return AnyView(emptyConversationHero)
            }
        case let .loadOlder(isLoading):
            return AnyView(ChatCollectionLoadOlderButton(isLoading: isLoading) { loadOlderInCollection() })
        case let .message(message, state):
            return AnyView(
                ChatMessageRow(message: message, state: state).equatable()
                    // One container per message so UI tests can address a row by id.
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("chat-message-\(message.id)")
            )
        case .liveNotice:
            return AnyView(
                Label("实时输出已中断，重连后将同步", systemImage: "wifi.slash")
                    .font(.caption).foregroundStyle(palette.warning)
            )
        case .liveTurn:
            return AnyView(ChatLiveStreamingTurnRow())
        case let .errorBanner(message):
            return AnyView(ChatErrorBanner(message: message))
        }
    }

    var collectionCallbacks: ChatCollectionCallbacks {
        let scroll = scroll
        let rowPin = rowPin
        return ChatCollectionCallbacks(
            scrollPhaseChanged: { old, new in scroll.handle(.scrollPhaseChanged(old: old, new: new)) },
            bucketChanged: { scroll.handle(.bucketChanged($0)) },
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
            }
        )
    }

    /// The pagination row scrolled into view: fetch the next older page once per oldest message,
    /// and only after the reader moved away from the bottom (as the SwiftUI list's `onAppear`).
    func collectionLoadOlderBecameVisible() {
        guard ChatCollectionPagination.shouldAutoLoad(
            isLoading: scene.isLoadingOlderMessages,
            hasOlderMessages: scene.activeHasMoreMessages,
            isUserScrolling: scroll.isUserScrolling,
            isFarFromBottom: scroll.isFarFromBottom,
            oldestId: scene.activeMessages.first?.id,
            lastAutoLoadedOldestId: lastAutoPaginatedOldestId
        ) else { return }
        lastAutoPaginatedOldestId = scene.activeMessages.first?.id
        loadOlderInCollection()
    }

    /// The collection view keeps the reader's row in place when the page lands (content-offset
    /// compensation), so no anchor round trip through the controller is needed.
    func loadOlderInCollection() {
        guard !scene.isLoadingOlderMessages else { return }
        let scene = scene
        Task { await scene.loadOlderMessages() }
    }
}

/// "加载更早消息" row of the collection list.
struct ChatCollectionLoadOlderButton: View {
    let isLoading: Bool
    let action: () -> Void
    @Environment(\.hcPalette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "clock.arrow.circlepath").font(.caption)
                }
                Text(isLoading ? "正在加载更早消息…" : "加载更早消息")
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .hcPaperCard(cornerRadius: 16)
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
    }
}
#endif

/// When the collection list's pagination row fetches the next older page by itself.
enum ChatCollectionPagination {
    static func shouldAutoLoad(
        isLoading: Bool,
        hasOlderMessages: Bool,
        isUserScrolling: Bool,
        isFarFromBottom: Bool,
        oldestId: String?,
        lastAutoLoadedOldestId: String?
    ) -> Bool {
        guard !isLoading, hasOlderMessages, isUserScrolling || isFarFromBottom,
              let oldestId, oldestId != lastAutoLoadedOldestId else { return false }
        return true
    }
}
