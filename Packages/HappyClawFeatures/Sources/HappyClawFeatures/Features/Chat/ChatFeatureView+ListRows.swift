import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

/// What one row of the chat list shows, apart from the load-older row (each engine wires its own
/// pagination trigger to `ChatLoadOlderButton`) and the native engines' spacers.
enum ChatListRowContent: Equatable {
    case loading
    case emptyState(ChatEmptySurface)
    case message(ChatMessage, ChatMessageRowState, rowKey: String? = nil)
    /// One row of a long answer cut into parts (iOS collection list).
    case messagePart(ChatMessage, ChatMessageRowState, ChatMessageTextPart, rowKey: String? = nil)
    /// The live turn is running but the socket dropped ("实时输出已中断").
    case liveNotice
    case liveTurn
    case error(String)
}

extension ChatFeatureView {
    /// One row as the native engines (Mac table, iOS collection view) host it. The SwiftUI list
    /// lays the same pieces out inline (`messageRowView`, `liveConnectionNotice`, …) so its rows
    /// keep their concrete types.
    func listRowView(_ content: ChatListRowContent) -> AnyView {
        switch content {
        case .loading:
            AnyView(ChatLoadingPlaceholder().frame(minHeight: 120))
        case let .emptyState(surface):
            AnyView(emptySurfaceView(surface))
        case let .message(message, state, rowKey):
            AnyView(messageRowView(message, state: state, rowKey: rowKey))
        case let .messagePart(message, state, part, rowKey):
            AnyView(messageRowView(message, state: state, part: part, rowKey: rowKey))
        case .liveNotice:
            AnyView(liveConnectionNotice)
        case .liveTurn:
            AnyView(ChatLiveStreamingTurnRow())
        case let .error(message):
            AnyView(ChatErrorBanner(message: message))
        }
    }

    /// A message row, one accessibility container per message so UI tests can address it by id.
    func messageRowView(_ message: ChatMessage, state: ChatMessageRowState, part: ChatMessageTextPart? = nil, rowKey: String? = nil) -> some View {
        ChatMessageRow(message: message, state: state, part: part, rowKey: rowKey).equatable()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(part.map { $0.index == 0 ? "chat-message-\(message.id)" : "chat-message-\(message.id)-part-\($0.index)" }
                ?? "chat-message-\(message.id)")
    }

    var liveConnectionNotice: some View {
        Label("实时输出已中断，重连后将同步", systemImage: "wifi.slash")
            .font(.caption).foregroundStyle(palette.warning)
    }

    @ViewBuilder
    func emptySurfaceView(_ surface: ChatEmptySurface) -> some View {
        switch surface {
        case let .loadFailed(message): ChatLoadFailedState(message: message)
        case .hero: emptyConversationHero
        }
    }
}

extension ChatTableRow {
    /// The shared row content; `nil` for the spacers and the load-older row.
    var listContent: ChatListRowContent? {
        switch kind {
        case .topSpacer, .bottomSpacer, .loadOlder: nil
        case let .message(message, state): .message(message, state, rowKey: id == message.sendKey ? nil : id)
        case let .messagePart(message, state, part, rowKey, _): .messagePart(message, state, part, rowKey: rowKey)
        case .connectionWarning: .liveNotice
        case .liveTurn: .liveTurn
        case let .error(message): .error(message)
        }
    }
}

extension ChatCollectionRowContent {
    /// The shared row content; `nil` for the load-older row.
    var listContent: ChatListRowContent? {
        switch self {
        case .loadOlder: nil
        case .loading: .loading
        case let .emptyState(surface, _): .emptyState(surface)
        case let .message(message, state, rowKey): .message(message, state, rowKey: rowKey)
        case let .messagePart(message, state, part, rowKey): .messagePart(message, state, part, rowKey: rowKey)
        case .liveNotice: .liveNotice
        case .liveTurn: .liveTurn
        case let .errorBanner(message): .error(message)
        }
    }
}
